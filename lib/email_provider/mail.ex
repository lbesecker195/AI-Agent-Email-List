defmodule EmailProvider.Mail do
  @moduledoc """
  The send and receive pipeline.

  Outbound, in order:

    1. parse and validate the request
    2. refuse unless the domain is DNS-verified
    3. expand a template, if one was named
    4. screen the content (a flagged message is recorded and refused, never sent)
    5. drop recipients on the suppression list
    6. reserve warmup capacity for the recipients that remain
    7. persist, and let the queue pick it up

  Screening comes before reservation on purpose: a message we are going to
  refuse should not spend any of the domain's daily allowance.

  "Screen the content" is two independent checks, run in sequence and then
  combined: `Moderation` (harmful content) and `SpamFilter` (unsolicited bulk,
  phishing, scams — the thing most people mean by "spam", which is not the
  same axis as harmful). Either one flagging a message is enough to act on it,
  and their categories and scores are unioned rather than one replacing the
  other, so the record shows every reason a message was caught.

  Inbound is the same screening with a gentler consequence — a flagged message
  is filed in spam rather than refused, because a false positive on incoming
  mail loses somebody a real message.
  """

  import Ecto.Query, warn: false

  alias EmailProvider.{
    Domains,
    Moderation,
    Profiles,
    RateLimit,
    Repo,
    Routes,
    SpamFilter,
    Suppressions,
    Templates,
    Warmup,
    Webhooks
  }

  alias EmailProvider.Accounts.User
  alias EmailProvider.Delivery.{Automated, Dkim, Mime, Sender}
  alias EmailProvider.Domains.Domain
  alias EmailProvider.Domains.Mailbox
  alias EmailProvider.Mail.{Attachment, Event, Message, Params}

  @max_attempts 5

  # -- sending -------------------------------------------------------------

  @doc """
  Accept a send request.

  Returns `{:ok, [message]}` on acceptance, or `{:error, reason, details}`.
  Acceptance means queued, not delivered — delivery outcome arrives as events.
  """
  @spec send_message(User.t(), Domain.t(), map()) ::
          {:ok, [Message.t()]} | {:error, atom(), term()}
  def send_message(%User{} = user, %Domain{} = domain, raw_params) do
    with {:ok, params} <- parse(raw_params),
         :ok <- check_sendable(domain),
         :ok <- check_from_domain(params, domain),
         :ok <- check_reputation(user),
         {:ok, params} <- apply_template(domain, params),
         {:ok, params, verdict} <- screen_outbound(user, domain, params),
         {:ok, params, suppressed} <- drop_suppressed(domain, params),
         {:ok, reservation} <- reserve_capacity(domain, params) do
      messages = persist(user, domain, params, verdict)

      Enum.each(messages, fn message ->
        record_event(message, "accepted", %{
          recipients: message.recipients,
          suppressed:
            Enum.map(suppressed, fn {address, s} -> %{address: address, reason: s.type} end),
          warmup: reservation
        })
      end)

      # Rewrite the account holder's description. Off the request path: this can
      # call an enrichment provider and a model, and neither belongs in the
      # latency of a send.
      Enum.each(messages, &Profiles.note_message/1)

      {:ok, messages}
    end
  end

  defp parse(raw_params) do
    case Params.parse(raw_params) do
      {:ok, params} -> {:ok, params}
      {:error, reason} -> {:error, :bad_request, reason}
    end
  end

  defp check_sendable(%Domain{} = domain) do
    if Domains.sendable?(domain) do
      :ok
    else
      {:error, :domain_not_verified,
       %{
         domain: domain.name,
         state: domain.state,
         message: "domain is not verified; publish its DNS records and call verify",
         required_records: Domains.dns_records(domain) |> Enum.filter(& &1.required)
       }}
    end
  end

  # The envelope sender must belong to the domain the key is sending for.
  # Without this check any authenticated customer could send as any other.
  defp check_from_domain(%Params{from: from}, %Domain{name: name}) do
    address = Suppressions.extract_address(from)

    case String.split(address, "@") do
      [_local, host] ->
        host = String.downcase(host)

        if host == name or String.ends_with?(host, "." <> name) do
          :ok
        else
          {:error, :forbidden_sender,
           %{message: "'from' must be an address at #{name}", got: address}}
        end

      _ ->
        {:error, :bad_request, "'from' is not a valid address"}
    end
  end

  defp apply_template(_domain, %Params{template: nil} = params), do: {:ok, params}
  defp apply_template(_domain, %Params{template: ""} = params), do: {:ok, params}

  defp apply_template(domain, %Params{template: name} = params) do
    with %Templates.Template{} = template <- Templates.get(domain, name),
         %{} = version <- Templates.version(template, params.template_version) do
      vars = Map.merge(params.variables, params.template_variables)

      {:ok,
       %{
         params
         | html: Templates.render(version.body, vars),
           subject: params.subject || Templates.render(version.subject, vars)
       }}
    else
      nil -> {:error, :not_found, %{message: "template '#{name}' not found for this domain"}}
    end
  end

  # An account that keeps being refused is narrowed and eventually suspended.
  # Separate from the warmup ladder, which caps a domain rather than a sender.
  defp check_reputation(user) do
    case EmailProvider.Reputation.check_sending(user) do
      :ok -> :ok
      {:error, message} -> {:error, :sender_throttled, %{message: message}}
    end
  end

  defp screen_outbound(user, domain, %Params{} = params) do
    parts = [params.subject, params.text, strip_html(params.html)]

    {content_action, content_verdict} =
      parts |> Moderation.check() |> Moderation.decide(:outbound)

    {spam_action, spam_verdict} = parts |> SpamFilter.check() |> SpamFilter.decide(:outbound)

    verdict = merge_verdict(content_verdict, spam_verdict)

    case {content_action, spam_action} do
      {:allow, :allow} ->
        {:ok, params, verdict}

      _ ->
        record_refusal(user, domain, params, verdict)

        {:error, :content_rejected,
         %{
           message: "message content was refused by content screening",
           categories: verdict.categories,
           screened: verdict.screened,
           verdict: verdict
         }}
    end
  end

  # Either screener flagging something is enough to act on it. Categories and
  # scores are unioned rather than one replacing the other, so a message both
  # screeners caught still shows why, and a dashboard reading `categories`
  # sees moderation's and the spam filter's vocabulary side by side rather
  # than one silently overwriting the other.
  defp merge_verdict(a, b) do
    %{
      flagged: a.flagged or b.flagged,
      categories: Enum.uniq(a.categories ++ b.categories) |> Enum.sort(),
      scores: Map.merge(a.scores, b.scores),
      checked_at: later(a.checked_at, b.checked_at),
      screened: a.screened or b.screened
    }
  end

  defp later(nil, nil), do: nil
  defp later(nil, t), do: t
  defp later(t, nil), do: t
  defp later(t1, t2), do: if(DateTime.compare(t1, t2) == :lt, do: t2, else: t1)

  # A refused message is still recorded, with status "rejected" and never
  # queued. Two things depend on it: the operator dashboard could not previously
  # count refusals at all, and repeated refusals are the cheapest abuse signal
  # this service has, because screening is already being paid for.
  defp record_refusal(user, domain, %Params{} = params, verdict) do
    %Message{}
    |> Message.changeset(%{
      user_id: user.id,
      domain_id: domain.id,
      direction: "outbound",
      storage_key: storage_key(),
      sender: params.from,
      recipients: params.to,
      cc: params.cc,
      bcc: params.bcc,
      subject: params.subject,
      body_text: params.text,
      body_html: params.html,
      tags: params.tags,
      status: "rejected",
      moderation_checked_at: verdict.checked_at,
      moderation_flagged: verdict.flagged,
      moderation_categories: verdict.categories,
      moderation_scores: verdict.scores,
      moderation_action: "blocked"
    })
    |> Repo.insert()
    |> case do
      {:ok, message} ->
        record_event(message, "rejected", %{
          categories: verdict.categories,
          reason: "content screening"
        })

      {:error, _changeset} ->
        :ok
    end
  end

  defp drop_suppressed(domain, %Params{} = params) do
    {allowed, suppressed} = Suppressions.partition(domain, params.to, params.tags)

    if allowed == [] do
      {:error, :all_recipients_suppressed,
       %{
         message: "every recipient is on this domain's suppression list",
         suppressed:
           Enum.map(suppressed, fn {address, s} ->
             %{address: address, type: s.type, reason: s.reason}
           end)
       }}
    else
      {:ok, %{params | to: allowed}, suppressed}
    end
  end

  # Test-mode messages never reach the wire, so they cannot affect reputation
  # and do not consume warmup allowance.
  defp reserve_capacity(_domain, %Params{test_mode: true}), do: {:ok, %{test_mode: true}}

  defp reserve_capacity(domain, %Params{} = params) do
    count = length(params.to) + length(params.cc) + length(params.bcc)

    case Warmup.reserve(domain, count) do
      {:ok, reservation} ->
        {:ok, reservation}

      {:error, {:rate_limited, details}} ->
        {:error, :rate_limited, details}
    end
  end

  defp persist(user, domain, %Params{} = params, verdict) do
    status = status_for(params)

    if map_size(params.recipient_variables) > 0 do
      # Per-recipient variables mean per-recipient messages: each one gets its
      # own body, its own Message-ID and its own event stream.
      Enum.map(params.to, fn recipient ->
        address = Suppressions.extract_address(recipient)
        vars = Map.get(params.recipient_variables, address, %{})

        insert_message(user, domain, params, verdict, status,
          recipients: [recipient],
          subject: substitute(params.subject, vars),
          text: substitute(params.text, vars),
          html: substitute(params.html, vars),
          variables: Map.merge(params.variables, %{"recipient" => vars})
        )
      end)
    else
      [
        insert_message(user, domain, params, verdict, status,
          recipients: params.to,
          subject: params.subject,
          text: params.text,
          html: params.html,
          variables: params.variables
        )
      ]
    end
  end

  defp status_for(%Params{test_mode: true}), do: "sent"
  defp status_for(%Params{delivery_time: nil}), do: "queued"
  defp status_for(%Params{}), do: "scheduled"

  defp insert_message(user, domain, params, verdict, status, fields) do
    recipients = Keyword.fetch!(fields, :recipients)

    %Message{}
    |> Message.changeset(%{
      user_id: user.id,
      domain_id: domain.id,
      direction: "outbound",
      storage_key: storage_key(),
      rfc_message_id: Mime.generate_message_id(%{sender: params.from}),
      sender: params.from,
      recipients: recipients,
      cc: params.cc,
      bcc: params.bcc,
      subject: Keyword.get(fields, :subject),
      body_text: Keyword.get(fields, :text),
      body_html: Keyword.get(fields, :html),
      # Kept so Delivery.Mime.render/2 can send the sender's own bytes
      # rather than a reconstruction of them. The parsed bodies above are
      # still stored, because the console and the stored-message endpoint
      # read those.
      mime_raw: params.mime_raw,
      headers: params.headers,
      variables: Keyword.get(fields, :variables, %{}),
      tags: params.tags,
      template_name: params.template,
      template_version: params.template_version,
      status: status,
      test_mode: params.test_mode,
      scheduled_at: params.delivery_time,
      sent_at: if(params.test_mode, do: DateTime.utc_now()),
      moderation_checked_at: verdict.checked_at,
      moderation_flagged: verdict.flagged,
      moderation_categories: verdict.categories,
      moderation_scores: verdict.scores,
      moderation_action: if(verdict.screened, do: "allowed", else: "not_screened"),
      tracking_opens: resolve_tracking(params.tracking_opens, domain.tracking_opens),
      tracking_clicks: resolve_tracking(params.tracking_clicks, domain.tracking_clicks)
    })
    |> Repo.insert!()
    |> attach(params.attachments)
  end

  # Per-recipient sends make one message each, and each gets its own copy of
  # the files: a message is the unit that goes on the wire, and sharing rows
  # between them would mean one recipient's delete reaching another's mail.
  defp attach(%Message{} = message, []), do: %{message | attachments: []}

  defp attach(%Message{} = message, attachments) do
    rows =
      Enum.map(attachments, fn attachment ->
        %Attachment{}
        |> Attachment.changeset(Map.put(attachment, :message_id, message.id))
        |> Repo.insert!()
      end)

    %{message | attachments: rows}
  end

  defp resolve_tracking(nil, domain_default), do: domain_default
  defp resolve_tracking(explicit, _domain_default), do: explicit

  defp substitute(nil, _vars), do: nil

  # `%recipient.name%` is Mailgun's per-recipient placeholder syntax.
  defp substitute(body, vars) do
    Regex.replace(~r/%recipient\.([a-zA-Z0-9_-]+)%/, body, fn whole, key ->
      case Map.fetch(vars, key) do
        {:ok, value} -> to_string(value)
        :error -> whole
      end
    end)
  end

  defp storage_key do
    24 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  # -- delivery ------------------------------------------------------------

  @doc """
  Deliver a message the queue has already claimed.

  Only the queue should call this: it assumes the row's status has already been
  moved to `sent` under a guard, which is what stops two nodes sending the same
  message twice.
  """
  def deliver_claimed(%Message{} = message) do
    # Re-read rather than trusting the struct the caller holds. It was loaded
    # before the claim, so its in-memory status is still "queued"; writing
    # "queued" back onto it through a changeset would diff to no change at all
    # and silently leave the row claimed forever.
    # Attachments are preloaded here and nowhere else: they are whole files,
    # and this is the one moment they are needed.
    message = Message |> Repo.get!(message.id) |> Repo.preload([:domain, :attachments])
    envelope_to = Enum.uniq(message.recipients ++ message.cc ++ message.bcc)
    from = Suppressions.extract_address(message.sender)

    raw =
      message
      |> Mime.render()
      |> Dkim.sign(message.domain)

    case Sender.deliver(raw, from, Enum.map(envelope_to, &Suppressions.extract_address/1)) do
      {:ok, info} ->
        message
        |> Message.changeset(%{status: "sent", delivered_at: DateTime.utc_now()})
        |> Repo.update!()

        record_event(message, "delivered", %{
          recipients: envelope_to,
          receipt: Map.get(info, :receipt)
        })

        {:ok, message}

      {:error, reason} ->
        handle_failure(message, reason)
    end
  end

  defp handle_failure(%Message{} = message, reason) do
    description = inspect(reason)
    permanent? = permanent_failure?(description) or message.attempts >= @max_attempts

    if permanent? do
      message
      |> Message.changeset(%{status: "failed", failure_reason: description})
      |> Repo.update!()

      # A message that never went out should not have spent warmup allowance.
      Warmup.release(
        message.domain,
        length(message.recipients) + length(message.cc) + length(message.bcc)
      )

      record_event(message, "failed", %{
        severity: "permanent",
        reason: description,
        attempts: message.attempts
      })

      # A hard bounce suppresses the address; that is the whole point of
      # keeping the list.
      if bounce?(description) do
        Enum.each(message.recipients, fn recipient ->
          Suppressions.add(message.domain, "bounce", Suppressions.extract_address(recipient), %{
            reason: description
          })
        end)
      end

      {:error, reason}
    else
      message
      |> Message.changeset(%{status: "queued", failure_reason: description})
      |> Repo.update!()

      record_event(message, "failed", %{
        severity: "temporary",
        reason: description,
        attempts: message.attempts
      })

      {:error, reason}
    end
  end

  # A 5xx is the server telling us not to try again. A 4xx is worth a retry.
  defp permanent_failure?(description), do: Regex.match?(~r/\b5\d\d\b/, description)

  defp bounce?(description) do
    Regex.match?(
      ~r/\b(550|551|553|554)\b|no such user|user unknown|mailbox unavailable/i,
      description
    )
  end

  # -- receiving -----------------------------------------------------------

  @doc """
  Accept an inbound message for a domain.

  Flagged content is filed in spam rather than refused. Routes run after
  filing, and only for messages that landed in the inbox — forwarding spam to a
  customer's webhook helps nobody.
  """
  def receive_message(%Domain{} = domain, attrs) do
    parts = [attrs[:subject], attrs[:text], strip_html(attrs[:html])]

    {content_decision, content_verdict} =
      parts |> Moderation.check() |> Moderation.decide(:inbound)

    {spam_decision, spam_verdict} = parts |> SpamFilter.check() |> SpamFilter.decide(:inbound)

    decision = if :spam in [content_decision, spam_decision], do: :spam, else: :allow
    verdict = merge_verdict(content_verdict, spam_verdict)
    folder = if decision == :spam, do: "spam", else: "inbox"

    message =
      %Message{}
      |> Message.changeset(%{
        user_id: domain.user_id,
        domain_id: domain.id,
        direction: "inbound",
        storage_key: storage_key(),
        rfc_message_id: attrs[:message_id],
        sender: attrs[:sender] || attrs[:from],
        recipients: List.wrap(attrs[:recipients] || attrs[:to]),
        cc: List.wrap(attrs[:cc]),
        subject: attrs[:subject],
        body_text: attrs[:text],
        body_html: attrs[:html],
        mime_raw: attrs[:raw],
        headers: attrs[:headers] || %{},
        status: "received",
        folder: folder,
        moderation_checked_at: verdict.checked_at,
        moderation_flagged: verdict.flagged,
        moderation_categories: verdict.categories,
        moderation_scores: verdict.scores,
        moderation_action: inbound_action(decision, verdict)
      })
      |> Repo.insert!()

    record_event(message, "received", %{folder: folder, flagged: verdict.flagged})

    if folder == "inbox" do
      Routes.run(domain, message)
    end

    Profiles.note_message(message)

    {:ok, message}
  end

  # "Allowed" must mean screened and found clean. A message we could not screen
  # is a third state, not a pass.
  defp inbound_action(:spam, _verdict), do: "filed_spam"
  defp inbound_action(_decision, %{screened: true}), do: "allowed"
  defp inbound_action(_decision, _verdict), do: "not_screened"

  # -- events and queries --------------------------------------------------

  @doc "Append an event and fire the matching webhook."
  def record_event(%Message{} = message, type, payload \\ %{}) do
    event =
      %Event{}
      |> Event.changeset(%{
        message_id: message.id,
        domain_id: message.domain_id,
        type: type,
        recipient: List.first(message.recipients),
        tags: message.tags,
        payload: payload,
        occurred_at: DateTime.utc_now()
      })
      |> Repo.insert!()

    Webhooks.notify(event, %{
      message: %{
        headers: %{
          "message-id": message.rfc_message_id,
          to: message.recipients,
          from: message.sender,
          subject: message.subject
        },
        storage: %{key: message.storage_key}
      },
      tags: message.tags,
      "user-variables": message.variables,
      timestamp: DateTime.to_unix(event.occurred_at)
    })

    event
  end

  @doc """
  The message a tracking token points at, or `:error`.

  Unscoped on purpose. Every other lookup here is narrowed to an account or a
  domain because a caller presented a key; this one is reached by a recipient's
  mail client, which has no account and no key, and the token is the whole of
  the authority. It decrypts to a message id or it does not decrypt at all.
  """
  def tracked_message(id) when is_binary(id) do
    case Repo.get(Message, id) do
      nil -> :error
      %Message{} = message -> {:ok, message}
    end
  end

  def tracked_message(_id), do: :error

  @doc """
  Record that a tracked message was opened, at most once per message.

  Returns `:recorded` for the first open and `:repeat` for every later fetch of
  the same pixel.

  Once, rather than per fetch, for three reasons. The dashboard counts distinct
  messages, so repeats could never move a rate. A webhook receiver gets one
  `opened` it can act on instead of a stream whose length is really a fact
  about how often the reader's client re-renders a window. And one MIME body
  goes to the whole envelope in a single send, so a token identifies a message
  and not a person — a second hit cannot honestly be labelled as the same
  reader returning or a different reader arriving, and an event that cannot be
  labelled is better not written.

  Two simultaneous first fetches can both pass the check and insert. Harmless:
  the rate counts distinct messages either way, and paying for a lock or a
  unique index to tidy up a row nobody counts twice is not worth it.
  """
  def record_open(%Message{} = message, payload \\ %{}) do
    if opened?(message, payload["automated"]) do
      :repeat
    else
      record_event(message, "opened", payload)
      :recorded
    end
  end

  # Once per message per class, rather than once per message.
  #
  # Business mail is usually fetched twice: the security gateway in front of
  # the mailbox loads everything to vet it, and later the recipient may open
  # it. Recording only the first hit gave the slot to whichever came first,
  # which is almost always the gateway - so the reader's own open was never
  # written down, and no amount of filtering afterwards could find it. The
  # rate counts distinct messages, so a second row of the other kind cannot
  # push anything over 100%, and a webhook receiver still gets one `opened`
  # it can act on rather than a stream.
  #
  # A hit from before classification existed has no verdict and matches
  # neither class: it is its own, so a later classified open is still
  # recorded. Duplicates there are harmless for the same reason.
  defp opened?(%Message{id: id}, automated) do
    verdict = if is_boolean(automated), do: to_string(automated), else: nil

    Repo.exists?(
      from e in Event,
        where:
          e.message_id == ^id and e.type == "opened" and
            fragment("?->>'automated'", e.payload) == ^verdict
    )
  end

  # One message cannot be turned into unbounded webhook traffic. Nothing
  # authenticates at the click endpoint, so a token in the wrong hands is a
  # request we will answer as often as it is made, and every answer would
  # otherwise be a row and a POST to a customer's endpoint. Per message rather
  # than per link, so a message with fifty links does not get fifty budgets,
  # and generous enough that a real recipient working through one email will
  # never meet it.
  @clicks_per_message_per_hour 120

  @doc """
  Record a click on a tracked link.

  Every click, unlike opens: a click is a deliberate act on one named URL, so
  the second one is a fact about the reader rather than about their mail
  client, and which link was followed is the part a sender actually wanted.

  Returns `:recorded`, or `:throttled` past the hourly ceiling for one message.
  The caller redirects either way — a reader must always arrive where they were
  going, and it is only the bookkeeping that stops.
  """
  def record_click(%Message{} = message, url, payload \\ %{}) do
    case RateLimit.hit({:tracking_click, message.id}, @clicks_per_message_per_hour, 3_600) do
      :ok ->
        record_event(message, "clicked", Map.put(payload, "url", url))
        :recorded

      {:error, _retry_after} ->
        :throttled
    end
  end

  def get_message(%Domain{id: id}, storage_key) do
    Repo.one(from m in Message, where: m.domain_id == ^id and m.storage_key == ^storage_key)
  end

  @doc """
  One message by id, scoped to the account that owns it, with its domain and
  delivery events preloaded.

  For the console detail page rather than the REST API: the API is scoped to a
  domain already (the URL carries it), but a person clicking a row in their
  unified inbox has not chosen a domain, so this checks ownership on the
  message itself instead. Returns nil for a message that does not exist or
  belongs to somebody else — the two cases are indistinguishable on purpose.
  """
  def get_user_message(%EmailProvider.Accounts.User{id: user_id}, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Repo.one(
          from m in Message,
            where: m.id == ^id and m.user_id == ^user_id,
            preload: [
              :domain,
              # One message, so its files are worth loading; the inbox list
              # deliberately does not preload these.
              :attachments,
              events: ^from(e in EmailProvider.Mail.Event, order_by: e.occurred_at)
            ]
        )

      :error ->
        nil
    end
  end

  # -- replies -------------------------------------------------------------

  @doc """
  What a reply to `message` starts out as, before the person edits it.

  An inbound message is answered from the address it was sent to, and goes to
  its `Reply-To` if it had one, else to its sender. An outbound message is
  followed up from the same sender to the same recipients. The body is the
  original, quoted, below room to write.

  `"from"` is nil when an inbound message reached the domain without naming
  one of its addresses (a Bcc, a forward); the person has to choose one.
  """
  @spec reply_draft(Message.t()) :: map()
  def reply_draft(%Message{domain: %Domain{} = domain} = message) do
    %{
      "from" => reply_from(message, domain),
      "to" => reply_to(message),
      "subject" => reply_subject(message.subject),
      "text" => "\n\n" <> quote_original(message)
    }
  end

  @doc """
  Send a reply to `message` through the ordinary send pipeline.

  The only thing a reply adds to a send is threading: `In-Reply-To` and
  `References`, so the recipient's client files it under the original rather
  than starting a new conversation. Screening, suppressions and warmup apply
  exactly as they would to any other message.

  The message must belong to `user`; the pattern refuses anything else rather
  than trusting the caller to have checked.
  """
  @spec send_reply(User.t(), Message.t(), map()) ::
          {:ok, [Message.t()]} | {:error, atom(), term()}
  def send_reply(
        %User{id: user_id} = user,
        %Message{user_id: user_id, domain: %Domain{} = domain} = message,
        params
      ) do
    send_message(user, domain, Map.merge(params, threading_headers(message)))
  end

  defp reply_from(%Message{direction: "outbound", sender: sender}, _domain), do: sender

  defp reply_from(%Message{} = message, %Domain{name: name}) do
    (message.recipients ++ message.cc)
    |> Enum.map(&Suppressions.extract_address/1)
    |> Enum.find(fn address ->
      host = address |> String.split("@") |> List.last() |> String.downcase()
      host == name or String.ends_with?(host, "." <> name)
    end)
  end

  defp reply_to(%Message{direction: "outbound", recipients: recipients}),
    do: Enum.join(recipients, ", ")

  defp reply_to(%Message{} = message) do
    case header(message, "reply-to") do
      value when is_binary(value) and value != "" -> value
      _ -> message.sender
    end
  end

  defp reply_subject(subject) do
    subject = String.trim(subject || "")

    cond do
      subject =~ ~r/^re:/i -> subject
      subject == "" -> "Re:"
      true -> "Re: " <> subject
    end
  end

  defp quote_original(%Message{} = message) do
    body = message.body_text || strip_html(message.body_html) || ""
    date = Calendar.strftime(message.inserted_at, "%a, %d %b %Y at %H:%M UTC")

    quoted =
      body
      |> String.replace("\r\n", "\n")
      |> String.trim_trailing()
      |> String.split("\n")
      |> Enum.map_join("\n", fn
        "" -> ">"
        line -> "> " <> line
      end)

    "On #{date}, #{message.sender} wrote:\n#{quoted}"
  end

  # An inbound message's headers came from a stranger. The parser has already
  # unfolded them onto one line, but a reply puts them back on the wire, so any
  # stray line break is removed here rather than trusted to be absent.
  defp threading_headers(%Message{rfc_message_id: id} = message)
       when is_binary(id) and id != "" do
    id = id |> one_line() |> bracketed()

    references =
      case header(message, "references") do
        value when is_binary(value) and value != "" -> one_line(value) <> " " <> id
        _ -> id
      end

    %{"h:In-Reply-To" => id, "h:References" => references}
  end

  defp threading_headers(_message), do: %{}

  defp bracketed("<" <> _ = id), do: id
  defp bracketed(id), do: "<#{id}>"

  defp one_line(value), do: value |> String.replace(~r/\s+/, " ") |> String.trim()

  # Inbound headers are stored lowercased; outbound ones as the caller spelled
  # them. Look up by name either way.
  defp header(%Message{headers: headers}, name) when is_map(headers) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  defp header(_message, _name), do: nil

  @doc "Events for a domain, newest first, with the filters the events API exposes."
  def list_events(%Domain{id: id}, filters \\ %{}) do
    limit = filters |> Map.get("limit", "100") |> to_string() |> String.to_integer() |> min(300)

    from(e in Event, where: e.domain_id == ^id, order_by: [desc: e.occurred_at], limit: ^limit)
    |> filter_by(:type, filters["event"])
    |> filter_by(:recipient, filters["recipient"])
    |> filter_by_tag(filters["tag"])
    |> filter_since(filters["begin"])
    |> filter_until(filters["end"])
    |> Repo.all()
  end

  defp filter_by(query, _field, nil), do: query
  defp filter_by(query, :type, value), do: from(e in query, where: e.type == ^value)
  defp filter_by(query, :recipient, value), do: from(e in query, where: e.recipient == ^value)

  defp filter_by_tag(query, nil), do: query
  defp filter_by_tag(query, tag), do: from(e in query, where: ^tag in e.tags)

  defp filter_since(query, nil), do: query

  defp filter_since(query, value) do
    case Params.parse_datetime(value) do
      {:ok, datetime} -> from(e in query, where: e.occurred_at >= ^datetime)
      :error -> query
    end
  end

  defp filter_until(query, nil), do: query

  # `begin` alone cannot walk a history: results come back newest-first and
  # capped, so asking for "everything since January" returns the newest 300
  # and there is no way to ask for the 300 before those. An upper bound is
  # what makes the window closed, and a closed window can be stepped
  # backwards until it runs dry.
  defp filter_until(query, value) do
    case Params.parse_datetime(value) do
      {:ok, datetime} -> from(e in query, where: e.occurred_at <= ^datetime)
      :error -> query
    end
  end

  @doc "Aggregate counts per event type for a domain."
  def stats(%Domain{id: id}) do
    from(e in Event, where: e.domain_id == ^id, group_by: e.type, select: {e.type, count(e.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  How much of a domain's delivered mail was opened and clicked.

  Counted the same way the operator dashboard counts it, and for the same
  reasons:

    * against **delivered** mail, not accepted mail, because a message that
      bounced was never anybody's to open;
    * against delivered mail **that carried the instrument**, which is the
      denominator these rates actually divide by. A pixel goes only into a
      message sent with `tracking_opens`, and links are only rewritten under
      `tracking_clicks`. Mail sent without them can never record an open, so
      counting it is dividing by a number that includes an impossibility:
      until 10 December tracking was off unless a domain asked for it, and
      every message from before then was dragging the rate towards nought.
      `delivered` is still reported, because the gap between it and
      `opens_measured` is the first thing to look at when a rate surprises
      somebody;
    * **distinct messages**, so a recipient who opens the same mail four times
      cannot push a rate over 100%;
    * **test-mode mail excluded** on both sides of the fraction, since it never
      left the building.

  `nil` rather than `0.0` when nothing measurable has been delivered: a domain
  that has sent nothing has no open rate, which is not the same as an open
  rate of nought, and showing 0% to somebody who has just set up a domain
  reads as a fault in the service rather than an absence of mail. The same
  goes for a domain whose mail all went out untracked.

  Two pairs of numbers come back. `opened` and `clicked` count every hit,
  which is what the figure has always been and what other providers report.
  `read_opened` and `read_clicked` count only the hits
  `EmailProvider.Delivery.Automated` attributed to a person, which on cold
  mail to corporate mailboxes is the far smaller and far more useful number.

  A hit recorded before classification existed is counted in the first pair
  and not the second, since there is nothing on it to say which it was.
  `EmailProvider.Release.reclassify_tracking/0` settles those from the evidence they still
  carry; until it runs, the read figures understate.
  """
  @spec engagement(Domain.t()) :: %{
          delivered: non_neg_integer(),
          opens_measured: non_neg_integer(),
          clicks_measured: non_neg_integer(),
          opened: non_neg_integer(),
          clicked: non_neg_integer(),
          open_rate: float() | nil,
          click_rate: float() | nil,
          read_opened: non_neg_integer(),
          read_clicked: non_neg_integer(),
          read_open_rate: float() | nil,
          read_click_rate: float() | nil
        }
  def engagement(%Domain{id: id}) do
    totals =
      Repo.one(
        from m in Message,
          where:
            m.domain_id == ^id and m.direction == "outbound" and m.test_mode == false and
              not is_nil(m.delivered_at),
          select: %{
            delivered: count(m.id),
            opens_measured: filter(count(m.id), m.tracking_opens == true),
            clicks_measured: filter(count(m.id), m.tracking_clicks == true)
          }
      ) || %{delivered: 0, opens_measured: 0, clicks_measured: 0}

    counts =
      Repo.one(
        from e in Event,
          join: m in Message,
          on: m.id == e.message_id,
          where:
            e.domain_id == ^id and e.type in ["opened", "clicked"] and
              m.direction == "outbound" and m.test_mode == false,
          select: %{
            opened: filter(count(e.message_id, :distinct), e.type == "opened"),
            clicked: filter(count(e.message_id, :distinct), e.type == "clicked"),
            read_opened:
              filter(
                count(e.message_id, :distinct),
                e.type == "opened" and fragment("?->>'automated'", e.payload) == "false"
              ),
            read_clicked:
              filter(
                count(e.message_id, :distinct),
                e.type == "clicked" and fragment("?->>'automated'", e.payload) == "false"
              )
          }
      ) || %{opened: 0, clicked: 0, read_opened: 0, read_clicked: 0}

    %{
      delivered: totals.delivered,
      opens_measured: totals.opens_measured,
      clicks_measured: totals.clicks_measured,
      opened: counts.opened,
      clicked: counts.clicked,
      open_rate: rate(counts.opened, totals.opens_measured),
      click_rate: rate(counts.clicked, totals.clicks_measured),
      read_opened: counts.read_opened,
      read_clicked: counts.read_clicked,
      read_open_rate: rate(counts.read_opened, totals.opens_measured),
      read_click_rate: rate(counts.read_clicked, totals.clicks_measured)
    }
  end

  defp rate(_count, 0), do: nil
  defp rate(count, delivered), do: Float.round(count * 100 / delivered, 1)

  @engagement_window 30
  @engagement_subjects 20

  @doc """
  The same figures as `engagement/1`, a row for each day mail went out.

  Every row is a cohort: the mail delivered on that day, and whatever has
  happened to it since. An open is counted on the day the message was
  delivered, not the day it was opened, because the other way round divides
  today's opens by today's sends and reports a rate for a ratio that has no
  meaning — mail delivered on Tuesday is often opened on Thursday.

  Which means the newest rows are still filling in. Mail delivered an hour ago
  has not had time to be read, so the top of the table always understates, and
  a day's figures settle over the two or three days after it.

  A day with nothing delivered is left out rather than shown as a row of
  noughts. Days are UTC.

  `days:` bounds the window and defaults to #{@engagement_window}; `:all` asks
  for every day the domain has sent on.
  """
  @spec engagement_by_day(Domain.t(), keyword()) :: [map()]
  def engagement_by_day(%Domain{id: id}, opts \\ []) do
    id
    |> engagement_base(Keyword.get(opts, :days, @engagement_window))
    |> select_merge([m], %{day: fragment("date(?)", m.delivered_at)})
    |> group_by([m], fragment("date(?)", m.delivered_at))
    |> order_by([m], desc: fragment("date(?)", m.delivered_at))
    |> Repo.all()
    |> Enum.map(&with_rates/1)
  end

  @doc """
  The same figures again, a row for each subject line.

  Grouped on the subject as sent, so a campaign that went out under one line
  is one row however many recipients it reached, and two campaigns that share
  a subject are one row as well. Ordered by volume, since the question this
  answers is which of the lines you have used earns its opens.

  Messages sent with no subject group together, under a `nil` subject.

  `days:` bounds the window as it does for `engagement_by_day/2`, and
  `limit:` caps the rows at #{@engagement_subjects} by default.
  """
  @spec engagement_by_subject(Domain.t(), keyword()) :: [map()]
  def engagement_by_subject(%Domain{id: id}, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @engagement_subjects) |> max(1)

    id
    |> engagement_base(Keyword.get(opts, :days, @engagement_window))
    |> select_merge([m], %{subject: m.subject})
    |> group_by([m], m.subject)
    |> order_by([m], desc: count(m.id, :distinct), asc: m.subject)
    |> limit(^limit)
    |> Repo.all()
    |> Enum.map(&with_rates/1)
  end

  @sends_rows 50

  @doc """
  Every send broken out by the day it went and the subject it went under.

  One row for each unique pair, which is as near as this service gets to a
  campaign: a thousand messages sent on Tuesday under one line is one row, and
  the same line sent again on Wednesday is a second.

  Where `engagement_by_day/2` and `engagement_by_subject/2` count mail that
  arrived, this counts mail that left, and two consequences follow.

    * **Failures are here and nowhere else.** A message that bounced has no
      delivery date, so a table grouped on one cannot show it. Sent,
      delivered, failed and refused sit on the same row as the opens, which is
      what makes this the table to read when a campaign disappointed: a poor
      delivery rate and a poor open rate are different problems with different
      fixes, and the other tables cannot tell them apart.
    * **The day is the day it was sent** - `sent_at` where there is one, and
      the day the message was accepted otherwise, the same reckoning
      `EmailProvider.Retention` uses. Mail sent late on Tuesday and delivered
      after midnight is Tuesday here and Wednesday in `engagement_by_day/2`,
      so the two tables will not add up to each other and are not meant to.

  Refused mail never reached a queue: content screening stopped it, and it is
  counted apart from mail that was sent and failed. What is left over once
  delivered, failed and refused are taken off the send count is still in
  flight.

  Rates divide as they do everywhere else: delivery against everything sent,
  opens and clicks against delivered mail that carried the instrument.

  Newest first, at most `limit:` rows (#{@sends_rows} by default), and `days:`
  bounds the window as it does for `engagement_by_day/2`.
  """
  @spec sends_by_day_and_subject(Domain.t(), keyword()) :: [map()]
  def sends_by_day_and_subject(%Domain{id: id}, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @sends_rows) |> max(1)

    query =
      from m in Message,
        left_join: e in Event,
        on: e.message_id == m.id and e.type in ["opened", "clicked"],
        where: m.domain_id == ^id and m.direction == "outbound" and m.test_mode == false,
        group_by: [fragment("date(coalesce(?, ?))", m.sent_at, m.inserted_at), m.subject],
        order_by: [
          desc: fragment("date(coalesce(?, ?))", m.sent_at, m.inserted_at),
          desc: count(m.id, :distinct),
          asc: m.subject
        ],
        limit: ^limit,
        select: %{
          day: fragment("date(coalesce(?, ?))", m.sent_at, m.inserted_at),
          subject: m.subject,
          sent: count(m.id, :distinct),
          delivered: filter(count(m.id, :distinct), not is_nil(m.delivered_at)),
          failed: filter(count(m.id, :distinct), m.status == "failed"),
          rejected: filter(count(m.id, :distinct), m.status == "rejected"),
          opens_measured:
            filter(
              count(m.id, :distinct),
              not is_nil(m.delivered_at) and m.tracking_opens == true
            ),
          clicks_measured:
            filter(
              count(m.id, :distinct),
              not is_nil(m.delivered_at) and m.tracking_clicks == true
            ),
          opened: filter(count(m.id, :distinct), e.type == "opened"),
          clicked: filter(count(m.id, :distinct), e.type == "clicked"),
          read_opened:
            filter(
              count(m.id, :distinct),
              e.type == "opened" and fragment("?->>'automated'", e.payload) == "false"
            ),
          read_clicked:
            filter(
              count(m.id, :distinct),
              e.type == "clicked" and fragment("?->>'automated'", e.payload) == "false"
            )
        }

    query
    |> sends_window(Keyword.get(opts, :days, @engagement_window))
    |> Repo.all()
    |> Enum.map(&with_send_rates/1)
  end

  # Bounded on the same clock the rows are grouped by, so a window never
  # shows a day in part.
  defp sends_window(query, days) do
    case window_start(days) do
      nil ->
        query

      since ->
        from [m] in query,
          where: fragment("coalesce(?, ?)", m.sent_at, m.inserted_at) >= ^since
    end
  end

  defp with_send_rates(row) do
    row
    |> with_rates()
    |> Map.merge(%{
      in_flight: row.sent - row.delivered - row.failed - row.rejected,
      delivery_rate: rate(row.delivered, row.sent)
    })
  end

  # One query, not two: the left join lets a message with no hits still count
  # towards delivered, and `count(distinct m.id) filter (...)` counts the
  # messages that were opened rather than the opens, so reopening a message
  # twenty times still moves the rate by one message.
  defp engagement_base(domain_id, days) do
    query =
      from m in Message,
        left_join: e in Event,
        on: e.message_id == m.id and e.type in ["opened", "clicked"],
        where:
          m.domain_id == ^domain_id and m.direction == "outbound" and m.test_mode == false and
            not is_nil(m.delivered_at),
        select: %{
          delivered: count(m.id, :distinct),
          opens_measured: filter(count(m.id, :distinct), m.tracking_opens == true),
          clicks_measured: filter(count(m.id, :distinct), m.tracking_clicks == true),
          opened: filter(count(m.id, :distinct), e.type == "opened"),
          clicked: filter(count(m.id, :distinct), e.type == "clicked"),
          read_opened:
            filter(
              count(m.id, :distinct),
              e.type == "opened" and fragment("?->>'automated'", e.payload) == "false"
            ),
          read_clicked:
            filter(
              count(m.id, :distinct),
              e.type == "clicked" and fragment("?->>'automated'", e.payload) == "false"
            )
        }

    case window_start(days) do
      nil -> query
      since -> from [m] in query, where: m.delivered_at >= ^since
    end
  end

  defp window_start(:all), do: nil

  defp window_start(days) when is_integer(days) and days > 0 do
    Date.utc_today() |> Date.add(-(days - 1)) |> DateTime.new!(~T[00:00:00])
  end

  defp with_rates(row) do
    Map.merge(row, %{
      open_rate: rate(row.opened, row.opens_measured),
      click_rate: rate(row.clicked, row.clicks_measured),
      read_open_rate: rate(row.read_opened, row.opens_measured),
      read_click_rate: rate(row.read_clicked, row.clicks_measured)
    })
  end

  @doc """
  Re-decide every recorded tracking hit against the current classifier.

  Called through `EmailProvider.Release.reclassify_tracking/0`. Reads the two
  signals the hit still carries - its user agent, and how long after delivery
  it arrived - and rewrites the verdict only where it changed, so running this
  twice costs one pass and no writes.

  Returns what it examined and what it rewrote.
  """
  @spec reclassify_tracking_events() :: %{
          examined: non_neg_integer(),
          changed: non_neg_integer(),
          readers: non_neg_integer(),
          automated: non_neg_integer()
        }
  def reclassify_tracking_events do
    query =
      from e in Event,
        left_join: m in Message,
        on: m.id == e.message_id,
        where: e.type in ["opened", "clicked"],
        select: {e, m.delivered_at}

    {:ok, totals} =
      Repo.transaction(
        fn ->
          query
          |> Repo.stream(max_rows: 500)
          |> Enum.reduce(%{examined: 0, changed: 0, readers: 0, automated: 0}, &reclassify_hit/2)
        end,
        timeout: :infinity
      )

    totals
  end

  defp reclassify_hit({event, delivered_at}, totals) do
    verdict =
      Automated.payload(
        event.payload["user-agent"],
        hit_latency(event.occurred_at, delivered_at),
        if(event.type == "clicked", do: :click, else: :open)
      )

    payload = Map.merge(event.payload, verdict) |> drop_stale_reason(verdict)
    changed? = payload != event.payload

    if changed? do
      Repo.update_all(from(e in Event, where: e.id == ^event.id),
        set: [payload: payload, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )
    end

    totals
    |> Map.update!(:examined, &(&1 + 1))
    |> Map.update!(:changed, &if(changed?, do: &1 + 1, else: &1))
    |> Map.update!(if(verdict["automated"], do: :automated, else: :readers), &(&1 + 1))
  end

  # A hit reclassified from machine to person must not keep the reason it was
  # called a machine for.
  defp drop_stale_reason(payload, %{"automated" => false}),
    do: Map.delete(payload, "automated-reason")

  defp drop_stale_reason(payload, _verdict), do: payload

  defp hit_latency(%DateTime{} = occurred_at, %DateTime{} = delivered_at) do
    DateTime.diff(occurred_at, delivered_at)
  end

  defp hit_latency(_occurred_at, _delivered_at), do: nil

  @doc "Distinct tags in use on a domain, with how many messages carry each."
  def tags(%Domain{id: id}) do
    from(m in Message,
      where: m.domain_id == ^id,
      select: {fragment("unnest(?)", m.tags), count(m.id)},
      group_by: fragment("unnest(?)", m.tags)
    )
    |> Repo.all()
    |> Enum.map(fn {tag, count} -> %{tag: tag, messages: count} end)
    |> Enum.sort_by(& &1.tag)
  end

  def list_messages(%Domain{id: id}, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    folder = Keyword.get(opts, :folder)
    direction = Keyword.get(opts, :direction)

    from(m in Message, where: m.domain_id == ^id, order_by: [desc: m.inserted_at], limit: ^limit)
    |> then(fn q -> if folder, do: from(m in q, where: m.folder == ^folder), else: q end)
    |> then(fn q -> if direction, do: from(m in q, where: m.direction == ^direction), else: q end)
    |> Repo.all()
  end

  @doc """
  How much mail each declared mailbox on a domain holds, and how much none of
  them accounts for.

  One small query per mailbox rather than one clever one: a domain has a
  handful of mailboxes, and a reader can see at a glance what each number
  means. Revisit it if a domain ever has hundreds.
  """
  def mailbox_totals(%User{} = user, %Domain{} = domain, mailboxes) do
    addresses = Enum.map(mailboxes, &Mailbox.address(&1, domain))

    counted =
      Map.new(Enum.zip(mailboxes, addresses), fn {mailbox, address} ->
        {mailbox.id, search_messages(user, scope: {:address, address}, per_page: 1).total}
      end)

    %{
      per_mailbox: counted,
      unclaimed:
        search_messages(user, scope: {:unclaimed, domain.id, addresses}, per_page: 1).total,
      domain: search_messages(user, scope: {:domain, domain.id}, per_page: 1).total
    }
  end

  @default_per_page 25

  @doc """
  A page of this account's mail, filtered and searched.

  One query across every domain the account owns rather than a query per
  domain: the old inbox read 25 rows from each domain, sorted them in Elixir
  and kept 50, which meant a busy domain could hide a quiet one's mail
  entirely and no amount of scrolling would reach it.

  Options:

    * `:direction` — `"inbound"`, `"outbound"`, or `nil` for both
    * `:scope` — a mailbox to look in; see `within/2`
    * `:query` — matched against the addresses, the subject and the body
    * `:page` — 1-based; a page past the end lands on the last one
    * `:per_page` — defaults to #{@default_per_page}

  Returns the rows with the figures a pager needs, because the page cannot
  work out `pages` from a list it has already been given.
  """
  @spec search_messages(User.t(), keyword()) :: %{
          messages: [Message.t()],
          total: non_neg_integer(),
          page: pos_integer(),
          pages: pos_integer(),
          per_page: pos_integer()
        }
  def search_messages(%User{id: user_id}, opts \\ []) do
    per_page = opts |> Keyword.get(:per_page, @default_per_page) |> max(1)
    requested = opts |> Keyword.get(:page, 1) |> max(1)

    base =
      from(m in Message, where: m.user_id == ^user_id)
      |> by_direction(Keyword.get(opts, :direction))
      |> within(Keyword.get(opts, :scope))
      |> matching(Keyword.get(opts, :query))

    total = Repo.aggregate(base, :count, :id)
    pages = max(div(total + per_page - 1, per_page), 1)
    page = min(requested, pages)

    messages =
      base
      # inserted_at alone is not a total order: two messages accepted in the
      # same microsecond could swap places between pages and a row would be
      # seen twice or not at all.
      |> order_by([m], desc: m.inserted_at, desc: m.id)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> preload(:domain)
      |> Repo.all()

    %{messages: messages, total: total, page: page, pages: pages, per_page: per_page}
  end

  # Which mailbox is being read.
  #
  #   * `{:domain, id}` — everything on one domain
  #   * `{:address, address}` — one declared address, matched on the
  #     recipients of mail that came in and the sender of mail that went out
  #   * `{:unclaimed, id, addresses}` — mail on a domain that none of its
  #     declared addresses accounts for, so that declaring mailboxes can
  #     never make mail disappear from view
  #
  # Addresses are compared lower case on both sides: the local part is
  # case-insensitive in practice, and mail arrives addressed however the
  # sender felt like typing it.
  defp within(query, {:domain, domain_id}),
    do: from(m in query, where: m.domain_id == ^domain_id)

  defp within(query, {:address, address}) do
    address = String.downcase(address)

    from(m in query,
      where:
        (m.direction == "outbound" and fragment("lower(?)", m.sender) == ^address) or
          (m.direction == "inbound" and
             fragment(
               "EXISTS (SELECT 1 FROM unnest(? || ?) AS a WHERE lower(a) = ?)",
               m.recipients,
               m.cc,
               ^address
             ))
    )
  end

  defp within(query, {:unclaimed, domain_id, addresses}) do
    addresses = Enum.map(addresses, &String.downcase/1)

    from(m in query,
      where:
        m.domain_id == ^domain_id and
          ((m.direction == "outbound" and fragment("lower(?)", m.sender) not in ^addresses) or
             (m.direction == "inbound" and
                not fragment(
                  "EXISTS (SELECT 1 FROM unnest(? || ?) AS a WHERE lower(a) = ANY(?))",
                  m.recipients,
                  m.cc,
                  ^addresses
                )))
    )
  end

  defp within(query, _none), do: query

  defp by_direction(query, direction) when direction in ["inbound", "outbound"],
    do: from(m in query, where: m.direction == ^direction)

  defp by_direction(query, _direction), do: query

  # Searched across what a person would recognise a message by: who it was
  # with, what it was called, what it said. Recipients and cc are arrays, so
  # they are flattened to a string for the comparison rather than unnested,
  # which would multiply the rows being counted.
  defp matching(query, term) when is_binary(term) do
    case String.trim(term) do
      "" ->
        query

      trimmed ->
        pattern = "%" <> escape_like(trimmed) <> "%"

        from(m in query,
          where:
            ilike(m.subject, ^pattern) or
              ilike(m.sender, ^pattern) or
              ilike(m.body_text, ^pattern) or
              ilike(m.body_html, ^pattern) or
              ilike(fragment("array_to_string(?, ' ')", m.recipients), ^pattern) or
              ilike(fragment("array_to_string(?, ' ')", m.cc), ^pattern)
        )
    end
  end

  defp matching(query, _term), do: query

  # % and _ are wildcards to LIKE. Someone searching for a literal underscore
  # in an address means the character, not "any character".
  defp escape_like(term), do: String.replace(term, ~r/[\\%_]/, "\\\\\\0")

  @doc "Crude tag-stripper, used only to give the screener readable text."
  def strip_html(nil), do: nil

  def strip_html(html) when is_binary(html) do
    html
    |> String.replace(~r/<(script|style)\b[^>]*>.*?<\/\1>/is, " ")
    |> String.replace(~r/<[^>]+>/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end
end
