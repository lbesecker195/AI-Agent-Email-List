defmodule EmailProviderWeb.ConsoleController do
  @moduledoc """
  The signed-in pages: domains, sending, messages and API keys.

  Each action calls the same context functions the JSON API does, so there is
  one implementation of adding a domain or sending a message rather than a web
  one and an API one that drift apart.
  """
  use EmailProviderWeb, :controller

  alias EmailProvider.{Accounts, Domains, Mail, Warmup}
  alias EmailProvider.Domains.Mailbox
  alias EmailProvider.Mail.Attachments
  alias EmailProviderWeb.Plugs.BrowserAuth

  plug :put_view, html: EmailProviderWeb.ConsoleHTML
  plug :require_user

  # `plug BrowserAuth, :require_user` would pass :require_user as options to
  # call/2 and never run the check, which is exactly what it did: every page
  # loaded with no user and blew up in the context instead of redirecting.
  defp require_user(conn, opts), do: BrowserAuth.require_user(conn, opts)

  # -- domains -------------------------------------------------------------

  def domains(conn, _params) do
    domains =
      conn.assigns.current_user
      |> Domains.list_domains()
      |> Enum.map(&%{name: &1.name, state: &1.state, warmup: Warmup.status(&1)})

    render(conn, :domains, domains: domains)
  end

  def create_domain(conn, params) do
    case Domains.create_domain(conn.assigns.current_user, %{"name" => params["name"] || ""}) do
      {:ok, domain, smtp_password} ->
        conn
        |> put_flash(
          :info,
          "Added #{domain.name}. SMTP password, shown once: #{smtp_password}"
        )
        |> redirect(to: "/domains/#{domain.name}")

      {:error, :domain_limit, message} ->
        conn |> put_flash(:error, message) |> redirect(to: "/domains")

      {:error, changeset} ->
        conn
        |> put_flash(:error, first_error(changeset, "That domain could not be added."))
        |> redirect(to: "/domains")
    end
  end

  def domain(conn, %{"name" => name} = params) do
    case Domains.get_user_domain(conn.assigns.current_user, name) do
      nil ->
        conn |> put_flash(:error, "No such domain.") |> redirect(to: "/domains")

      domain ->
        mailboxes = Domains.list_mailboxes(domain)
        window = engagement_window(params)

        render(conn, :domain,
          domain: domain,
          records: Domains.dns_records(domain),
          warmup: Warmup.status(domain),
          engagement: Mail.engagement(domain),
          window: window,
          by_send: Mail.sends_by_day_and_subject(domain, days: window),
          by_day: Mail.engagement_by_day(domain, days: window),
          by_subject: Mail.engagement_by_subject(domain, days: window),
          mailboxes: mailboxes,
          totals: Mail.mailbox_totals(conn.assigns.current_user, domain, mailboxes)
        )
    end
  end

  # A fixed set rather than whatever arrives in the query string: the value
  # reaches a date calculation, and an unrecognised one shows the default
  # month rather than erroring, since a mistyped URL is not worth a 400.
  @windows %{"7" => 7, "30" => 30, "90" => 90, "all" => :all}

  defp engagement_window(params) do
    with value when is_binary(value) <- Map.get(params, "days"),
         window when not is_nil(window) <- Map.get(@windows, value) do
      window
    else
      _ -> 30
    end
  end

  @doc """
  POST /domains/:name/tracking

  Turn open and click tracking on or off for a domain.

  Both are on for a new domain, which is a choice made for the owner, so the
  owner needs somewhere to unmake it. Tracking puts a pixel and rewritten
  links into mail sent to other people, and that is not a decision this
  service should take and then hide.
  """
  def update_tracking(conn, %{"name" => name} = params) do
    case Domains.get_user_domain(conn.assigns.current_user, name) do
      nil ->
        conn |> put_flash(:error, "No such domain.") |> redirect(to: "/domains")

      domain ->
        attrs = %{
          "tracking_opens" => params["tracking_opens"] == "yes",
          "tracking_clicks" => params["tracking_clicks"] == "yes"
        }

        case Domains.update_domain(domain, attrs) do
          {:ok, updated} ->
            conn
            |> put_flash(:info, tracking_message(updated))
            |> redirect(to: "/domains/#{name}")

          {:error, _changeset} ->
            conn
            |> put_flash(:error, "That could not be saved.")
            |> redirect(to: "/domains/#{name}")
        end
    end
  end

  @doc """
  POST /domains/:name/mailboxes

  Declares an address on a domain. Nothing is moved and no mail is touched:
  the mailbox is a name for a slice of mail that is matched when it is read,
  so an address declared today also collects what arrived last week.
  """
  def create_mailbox(conn, %{"name" => name} = params) do
    case Domains.get_user_domain(conn.assigns.current_user, name) do
      nil ->
        conn |> put_flash(:error, "No such domain.") |> redirect(to: "/domains")

      domain ->
        case Domains.create_mailbox(domain, %{"local_part" => params["local_part"] || ""}) do
          {:ok, mailbox} ->
            conn
            |> put_flash(:info, "#{Mailbox.address(mailbox, domain)} is now a mailbox.")
            |> redirect(to: "/domains/#{name}")

          {:error, changeset} ->
            conn
            |> put_flash(:error, "That mailbox #{mailbox_error(changeset)}")
            |> redirect(to: "/domains/#{name}")
        end
    end
  end

  @doc """
  POST /domains/:name/mailboxes/:id/remove

  Stops listing an address separately. The mail itself stays exactly where it
  was and reappears under what no mailbox claims.
  """
  def remove_mailbox(conn, %{"name" => name, "id" => id}) do
    case Domains.delete_mailbox(conn.assigns.current_user, id) do
      {:ok, mailbox} ->
        conn
        |> put_flash(
          :info,
          "#{mailbox.local_part}@#{name} is no longer a mailbox. Its mail is untouched."
        )
        |> redirect(to: "/domains/#{name}")

      {:error, _reason} ->
        conn
        |> put_flash(:error, "No such mailbox.")
        |> redirect(to: "/domains/#{name}")
    end
  end

  # The changeset carries the sentence; this only picks the first one so the
  # flash reads as a sentence rather than a dump of a struct.
  defp mailbox_error(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.flat_map(fn {_field, messages} -> messages end)
    |> List.first()
    |> Kernel.||("could not be saved.")
  end

  defp tracking_message(%{tracking_opens: false, tracking_clicks: false}),
    do: "Tracking is off. Mail from this domain carries no pixel and no rewritten links."

  defp tracking_message(%{tracking_opens: true, tracking_clicks: true}),
    do: "Tracking is on for opens and clicks."

  defp tracking_message(%{tracking_opens: true}), do: "Opens are tracked; clicks are not."
  defp tracking_message(_domain), do: "Clicks are tracked; opens are not."

  def verify_domain(conn, %{"name" => name}) do
    case Domains.get_user_domain(conn.assigns.current_user, name) do
      nil ->
        conn |> put_flash(:error, "No such domain.") |> redirect(to: "/domains")

      domain ->
        {:ok, checked} = Domains.verify_domain(domain)

        conn
        |> flash_for_verify(checked)
        |> redirect(to: "/domains/#{checked.name}")
    end
  end

  defp flash_for_verify(conn, %{state: "active"} = domain) do
    put_flash(conn, :info, "#{domain.name} is verified and can send.")
  end

  defp flash_for_verify(conn, domain) do
    missing =
      [
        is_nil(domain.spf_verified_at) && "SPF",
        is_nil(domain.dkim_verified_at) && "DKIM"
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" and ")

    put_flash(conn, :error, "Still waiting on the #{missing} record. DNS can take hours.")
  end

  # -- sending -------------------------------------------------------------

  def send_form(conn, params) do
    render(conn, :send, sendable: sendable(conn), params: params)
  end

  def send_message(conn, params) do
    user = conn.assigns.current_user

    with %{} = domain <- Domains.get_user_domain(user, params["domain"] || ""),
         {:ok, messages} <- Mail.send_message(user, domain, send_params(params)) do
      conn
      |> put_flash(:info, sent_message(params, messages))
      |> redirect(to: "/messages")
    else
      nil ->
        conn
        |> put_flash(:error, "Choose a domain you own.")
        |> render(:send, sendable: sendable(conn), params: params)

      {:error, _reason, details} ->
        conn
        |> put_flash(:error, explain(details))
        |> render(:send, sendable: sendable(conn), params: params)
    end
  end

  defp send_params(params) do
    base = %{
      "from" => params["from"],
      "to" => params["to"],
      "subject" => params["subject"],
      "text" => params["text"]
    }

    base = attachments(base, params["attachment"])

    if params["test_mode"] == "yes", do: Map.put(base, "o:testmode", "yes"), else: base
  end

  # A file input with nothing chosen still posts, as an empty upload. Passing
  # that on would attach a nameless nothing to the message.
  defp attachments(base, uploads) when is_list(uploads) do
    case Enum.filter(uploads, &chosen?/1) do
      [] -> base
      files -> Map.put(base, "attachment", files)
    end
  end

  defp attachments(base, upload) do
    if chosen?(upload), do: Map.put(base, "attachment", [upload]), else: base
  end

  defp chosen?(%Plug.Upload{filename: name}) when is_binary(name) and name != "", do: true
  defp chosen?(_upload), do: false

  defp sent_message(%{"test_mode" => "yes"}, _messages),
    do: "Accepted in test mode. Nothing was sent, and no daily allowance was used."

  defp sent_message(_params, messages),
    do: "Queued #{length(messages)} message(s). Delivery outcome appears below."

  # The API answers with a shape; a person needs a sentence.
  defp explain(reason) when is_binary(reason), do: reason
  defp explain(%{message: message}), do: message

  defp explain(%{daily_limit: limit, remaining_today: left}),
    do: "Daily limit reached: #{limit} a day, #{left} left. It resets at midnight UTC."

  defp explain(other), do: inspect(other)

  defp sendable(conn) do
    conn.assigns.current_user
    |> Domains.list_domains()
    |> Enum.filter(&Domains.sendable?/1)
    |> Enum.map(&%{name: &1.name})
  end

  # -- messages ------------------------------------------------------------

  @doc """
  GET /messages

  The inbox, which is received mail unless asked otherwise. Mail you sent is
  a tab away: showing both at once meant a reply you were looking for sat
  among your own sends, and most of what a person comes here for is something
  somebody else sent them.
  """
  def messages(conn, params) do
    user = conn.assigns.current_user
    box = box(params["box"])
    query = params["q"] || ""
    selected = params["mailbox"] || ""
    {scope, chosen} = mailbox_scope(user, selected)

    page =
      Mail.search_messages(user,
        direction: direction_for(box),
        scope: scope,
        query: query,
        page: page_number(params["page"])
      )

    render(conn, :messages,
      page: page,
      box: box,
      query: query,
      mailbox: selected,
      chosen: chosen,
      choices: Domains.list_mailboxes_by_domain(user)
    )
  end

  # The picker's value says which mailbox is being read:
  #
  #   ""                  everything the account can see
  #   "<uuid>"            one declared address
  #   "domain:<uuid>"     a whole domain
  #   "unclaimed:<uuid>"  a domain's mail that no mailbox of its own claims
  #
  # Each is looked up against this account, so a value typed into the URL by
  # hand reaches nothing that isn't already theirs, and anything unrecognised
  # falls back to everything rather than to an error page.
  defp mailbox_scope(user, "domain:" <> id) do
    case Domains.get_user_domain_by_id(user, id) do
      nil -> {nil, nil}
      domain -> {{:domain, domain.id}, {:domain, domain}}
    end
  end

  defp mailbox_scope(user, "unclaimed:" <> id) do
    case Domains.get_user_domain_by_id(user, id) do
      nil ->
        {nil, nil}

      domain ->
        {{:unclaimed, domain.id, Domains.mailbox_addresses(domain)}, {:unclaimed, domain}}
    end
  end

  defp mailbox_scope(_user, ""), do: {nil, nil}

  defp mailbox_scope(user, id) do
    case Domains.get_user_mailbox(user, id) do
      nil -> {nil, nil}
      mailbox -> {{:address, Mailbox.address(mailbox)}, {:mailbox, mailbox}}
    end
  end

  defp box("sent"), do: "sent"
  defp box("all"), do: "all"
  defp box(_other), do: "inbox"

  defp direction_for("inbox"), do: "inbound"
  defp direction_for("sent"), do: "outbound"
  defp direction_for(_all), do: nil

  # Out of a URL, so it may be anything at all. A page that is not a number is
  # the first page rather than an error: nobody is helped by a 400 here.
  defp page_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 0 -> page
      _ -> 1
    end
  end

  defp page_number(_value), do: 1

  def message(conn, %{"id" => id}) do
    case Mail.get_user_message(conn.assigns.current_user, id) do
      nil ->
        conn |> put_flash(:error, "Message not found.") |> redirect(to: "/messages")

      message ->
        # Test mode starts ticked, as it does on the send page: a first click
        # of Send should not be the one that spends real allowance.
        render_message(conn, message, Map.put(Mail.reply_draft(message), "test_mode", "yes"))
    end
  end

  def reply(conn, %{"id" => id} = params) do
    user = conn.assigns.current_user

    case Mail.get_user_message(user, id) do
      nil ->
        conn |> put_flash(:error, "Message not found.") |> redirect(to: "/messages")

      message ->
        case Mail.send_reply(user, message, send_params(params)) do
          {:ok, [reply | _] = messages} ->
            conn
            |> put_flash(:info, replied_message(params, messages))
            |> redirect(to: "/messages/#{reply.id}")

          {:error, _reason, details} ->
            conn
            |> put_flash(:error, explain(details))
            |> render_message(message, Map.take(params, ~w(from to subject text test_mode)))
        end
    end
  end

  # The reply form is drawn whether or not the domain can send, so the page
  # says why it cannot rather than leaving the person to wonder where it went.
  @doc """
  GET /messages/:id/attachments/:index

  One part of a received message, as a download.

  Always `application/octet-stream`, always `Content-Disposition: attachment`,
  always `nosniff`. The bytes are a stranger's, and the content type they
  declared is a stranger's too: served inline under its own type, an HTML or
  SVG part would run script on this origin with this session's cookies. There
  is nothing to be gained by trusting it — a browser saves the file either
  way, and the pictures a reader actually wants to see are already in the page.
  """
  def attachment(conn, %{"id" => id, "index" => index}) do
    with %Mail.Message{} = message <- Mail.get_user_message(conn.assigns.current_user, id),
         {:ok, position} <- position(index),
         {:ok, attachment} <- Attachments.fetch(message, position) do
      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="#{Attachments.safe_filename(attachment)}")
      )
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_resp(200, attachment.data)
    else
      _ ->
        conn
        |> put_flash(:error, "That attachment is not there.")
        |> redirect(to: "/messages/#{id}")
    end
  end

  @doc """
  GET /messages/:id/original

  The message exactly as it arrived, as an `.eml` file.

  Here because the console can only ever show an interpretation of a message —
  the body it picked, the parts it could read — and when that interpretation
  looks wrong the only way to settle it is the original. An `.eml` opens in
  any mail client, so a reader who thinks something is missing can check
  rather than take our word for it.

  Served under the same rules as an attachment: it is a stranger's bytes, and
  this one is a whole document of them.
  """
  def original(conn, %{"id" => id}) do
    with %Mail.Message{} = message <- Mail.get_user_message(conn.assigns.current_user, id),
         true <- Attachments.original?(message) do
      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="message-#{String.slice(message.id, 0..7)}.eml")
      )
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_resp(200, message.mime_raw)
    else
      _ ->
        conn
        |> put_flash(:error, "The original of that message was not kept.")
        |> redirect(to: "/messages/#{id}")
    end
  end

  # `String.to_integer/1` raises on anything that is not a number, and this one
  # comes out of a URL.
  defp position(value) do
    case Integer.parse(value) do
      {index, ""} when index >= 0 -> {:ok, index}
      _ -> :error
    end
  end

  defp render_message(conn, message, draft) do
    # Read back out of the raw message rather than stored separately; see
    # `EmailProvider.Mail.Attachments`. The body is rewritten here rather than
    # in the template so the template renders a string and nothing else.
    parts = Attachments.state(message)

    attachments =
      case parts do
        {:ok, list} -> list
        _ -> []
      end

    render(conn, :message,
      message: message,
      body_html: Attachments.inline(message.body_html, attachments),
      attachments: attachments,
      parts: parts,
      has_original: Attachments.original?(message),
      draft: draft,
      can_reply: Domains.sendable?(message.domain)
    )
  end

  defp replied_message(%{"test_mode" => "yes"}, _messages),
    do: "Reply accepted in test mode. Nothing was sent, and no daily allowance was used."

  defp replied_message(_params, _messages),
    do: "Reply queued. Delivery outcome appears below."

  # -- account -------------------------------------------------------------

  def account(conn, _params) do
    # Shown once, then taken out of the session so a reload does not repeat it.
    new_key = get_session(conn, :new_api_key)

    conn
    |> put_session(:new_api_key, nil)
    |> render(:account, keys: Accounts.list_api_keys(conn.assigns.current_user), new_key: new_key)
  end

  def create_key(conn, params) do
    label = if params["label"] in [nil, ""], do: nil, else: params["label"]

    {:ok, _key, plaintext} = Accounts.create_api_key(conn.assigns.current_user, label: label)

    conn
    |> put_session(:new_api_key, plaintext)
    |> redirect(to: "/account")
  end

  def revoke_key(conn, %{"id" => id}) do
    conn.assigns.current_user
    |> Accounts.list_api_keys()
    |> Enum.find(&(&1.id == id))
    |> case do
      nil ->
        put_flash(conn, :error, "No such key.")

      key ->
        with {:ok, _} <- Accounts.revoke_api_key(key), do: put_flash(conn, :info, "Key revoked.")
    end
    |> redirect(to: "/account")
  end

  defp first_error(changeset, fallback) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
    |> Enum.flat_map(fn {field, messages} ->
      Enum.map(messages, &"#{field |> to_string() |> String.capitalize()} #{&1}")
    end)
    |> List.first()
    |> Kernel.||(fallback)
  end
end
