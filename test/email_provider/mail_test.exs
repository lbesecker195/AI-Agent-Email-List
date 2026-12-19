defmodule EmailProvider.MailTest do
  use EmailProvider.DataCase, async: false

  import EmailProvider.Fixtures

  alias EmailProvider.{Mail, Repo, Suppressions, Templates, Warmup}
  alias EmailProvider.Mail.Message

  setup do
    user = user_fixture()
    domain = domain_fixture(user)
    %{user: user, domain: domain}
  end

  # Point the moderation client at an in-process plug rather than the network.
  defp stub_moderation(flagged: flagged, categories: categories) do
    previous = Application.get_env(:email_provider, EmailProvider.Moderation, [])

    body = %{
      "results" => [
        %{
          "flagged" => flagged,
          "categories" => Map.new(categories, &{&1, true}),
          "category_scores" => Map.new(categories, &{&1, 0.99})
        }
      ]
    }

    Application.put_env(:email_provider, EmailProvider.Moderation,
      enabled: true,
      api_key: "test-key",
      plug: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(body))
      end
    )

    on_exit(fn -> Application.put_env(:email_provider, EmailProvider.Moderation, previous) end)
  end

  # Same idea, pointed at the Claude client instead: a Plug standing in for
  # Anthropic's Messages API, returning a forced tool_use block.
  defp stub_spam_filter(is_spam: is_spam, category: category) do
    previous = Application.get_env(:email_provider, EmailProvider.SpamFilter, [])

    body = %{
      "content" => [
        %{
          "type" => "tool_use",
          "name" => "classify_spam",
          "input" => %{"is_spam" => is_spam, "category" => category, "confidence" => 0.97}
        }
      ]
    }

    Application.put_env(:email_provider, EmailProvider.SpamFilter,
      enabled: true,
      api_key: "test-key",
      plug: fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, Jason.encode!(body))
      end
    )

    on_exit(fn -> Application.put_env(:email_provider, EmailProvider.SpamFilter, previous) end)
  end

  describe "sending" do
    test "queues a valid message", %{user: user, domain: domain} do
      assert {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))

      assert message.status == "queued"
      assert message.direction == "outbound"
      assert message.recipients == ["recipient@elsewhere.test"]
      assert message.rfc_message_id =~ "@#{domain.name}>"
    end

    test "records an accepted event", %{user: user, domain: domain} do
      {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))

      assert [event] = Mail.list_events(domain)
      assert event.type == "accepted"
      assert event.message_id == message.id
    end

    test "refuses a domain that has not been verified", %{user: user} do
      domain = domain_fixture(user, %{verified: false})

      assert {:error, :domain_not_verified, details} =
               Mail.send_message(user, domain, send_params(domain))

      assert details.state == "unverified"
      assert length(details.required_records) == 2
    end

    test "refuses a from address on someone else's domain", %{user: user, domain: domain} do
      params = send_params(domain, %{"from" => "someone@not-yours.test"})

      assert {:error, :forbidden_sender, details} = Mail.send_message(user, domain, params)
      assert details.got == "someone@not-yours.test"
    end

    test "accepts a subdomain of the sending domain", %{user: user, domain: domain} do
      params = send_params(domain, %{"from" => "bot@news.#{domain.name}"})
      assert {:ok, [_message]} = Mail.send_message(user, domain, params)
    end

    test "requires a body", %{user: user, domain: domain} do
      params = domain |> send_params() |> Map.drop(["text"])
      assert {:error, :bad_request, reason} = Mail.send_message(user, domain, params)
      assert reason =~ "at least one of"
    end

    test "rejects a malformed recipient", %{user: user, domain: domain} do
      params = send_params(domain, %{"to" => "not-an-address"})
      assert {:error, :bad_request, reason} = Mail.send_message(user, domain, params)
      assert reason =~ "invalid recipient"
    end
  end

  describe "warmup enforcement" do
    test "refuses once the daily cap is spent", %{user: user, domain: domain} do
      for n <- 1..10 do
        assert {:ok, _} =
                 Mail.send_message(
                   user,
                   domain,
                   send_params(domain, %{"to" => "r#{n}@elsewhere.test"})
                 )
      end

      assert {:error, :rate_limited, details} =
               Mail.send_message(user, domain, send_params(domain))

      assert details.daily_limit == 10
      assert details.remaining_today == 0
      assert details.retry_after_seconds > 0
    end

    test "counts every recipient, not every request", %{user: user, domain: domain} do
      params =
        send_params(domain, %{"to" => "a@elsewhere.test,b@elsewhere.test,c@elsewhere.test"})

      assert {:ok, [_message]} = Mail.send_message(user, domain, params)
      assert Warmup.sent_today(domain) == 3
    end

    test "test mode does not spend the allowance", %{user: user, domain: domain} do
      params = send_params(domain, %{"o:testmode" => "yes"})

      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.test_mode
      assert message.status == "sent"
      assert Warmup.sent_today(domain) == 0
    end
  end

  describe "content screening" do
    test "refuses flagged outbound content and does not spend allowance", %{
      user: user,
      domain: domain
    } do
      stub_moderation(flagged: true, categories: ["harassment/threatening"])

      assert {:error, :content_rejected, details} =
               Mail.send_message(user, domain, send_params(domain))

      assert "harassment/threatening" in details.categories
      assert Warmup.sent_today(domain) == 0

      # Recorded, but never queued: a refusal costs the account nothing in
      # allowance and everything in standing.
      assert [message] = Repo.all(Message)
      assert message.status == "rejected"
      refute message.sent_at
    end

    test "lets clean content through and records that it was screened", %{
      user: user,
      domain: domain
    } do
      stub_moderation(flagged: false, categories: [])

      assert {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))
      refute message.moderation_flagged
      assert message.moderation_action == "allowed"
      assert message.moderation_checked_at
    end

    test "an inbound flagged message is filed in spam, not dropped", %{domain: domain} do
      stub_moderation(flagged: true, categories: ["violence"])

      assert {:ok, message} =
               Mail.receive_message(domain, %{
                 sender: "stranger@elsewhere.test",
                 recipients: ["inbox@#{domain.name}"],
                 subject: "unpleasant",
                 text: "unpleasant things"
               })

      assert message.folder == "spam"
      assert message.moderation_action == "filed_spam"
      assert message.status == "received"
    end

    test "an inbound message that could not be screened is not reported as allowed", %{
      domain: domain
    } do
      previous = Application.get_env(:email_provider, EmailProvider.Moderation, [])
      Application.put_env(:email_provider, EmailProvider.Moderation, enabled: false)
      on_exit(fn -> Application.put_env(:email_provider, EmailProvider.Moderation, previous) end)

      assert {:ok, message} =
               Mail.receive_message(domain, %{
                 sender: "friend@elsewhere.test",
                 recipients: ["inbox@#{domain.name}"],
                 subject: "hello",
                 text: "hello there"
               })

      assert message.folder == "inbox"
      assert message.moderation_action == "not_screened"
      assert is_nil(message.moderation_checked_at)
    end

    test "a clean inbound message lands in the inbox", %{domain: domain} do
      stub_moderation(flagged: false, categories: [])

      assert {:ok, message} =
               Mail.receive_message(domain, %{
                 sender: "friend@elsewhere.test",
                 recipients: ["inbox@#{domain.name}"],
                 subject: "hello",
                 text: "hello there"
               })

      assert message.folder == "inbox"
    end

    test "a screening outage does not stop the send by default", %{user: user, domain: domain} do
      previous = Application.get_env(:email_provider, EmailProvider.Moderation, [])

      Application.put_env(:email_provider, EmailProvider.Moderation,
        enabled: true,
        api_key: "test-key",
        on_error: :allow,
        plug: fn conn -> Plug.Conn.resp(conn, 500, "upstream is down") end
      )

      on_exit(fn -> Application.put_env(:email_provider, EmailProvider.Moderation, previous) end)

      assert {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))
      # Recorded as unscreened so it can be found later, not quietly marked clean.
      assert message.moderation_action == "not_screened"
    end

    test "a refused message is recorded rather than vanishing", %{user: user, domain: domain} do
      stub_moderation(flagged: true, categories: ["violence"])

      assert {:error, :content_rejected, _details} =
               Mail.send_message(user, domain, send_params(domain))

      # Without this the operator cannot count refusals, and repeated abuse
      # looks identical to an account that has never been refused.
      assert [message] = Repo.all(Message)
      assert message.status == "rejected"
      assert message.moderation_action == "blocked"
      assert message.moderation_flagged
      assert EmailProvider.Reputation.recent_refusals(user) == 1
    end

    test "an account that keeps being refused stops being able to send",
         %{user: user, domain: domain} do
      stub_moderation(flagged: true, categories: ["violence"])

      # Eight refusals is the throttle. Each of these is refused for content.
      for _ <- 1..8 do
        assert {:error, :content_rejected, _} =
                 Mail.send_message(user, domain, send_params(domain))
      end

      # The ninth is refused before screening even runs: the sender, not the
      # content, is now the problem.
      assert {:error, :sender_throttled, details} =
               Mail.send_message(user, domain, send_params(domain))

      assert details.message =~ "paused"

      # And a fresh account is untouched by any of it.
      other = user_fixture()
      assert EmailProvider.Reputation.check_sending(other) == :ok
    end

    test "it can be told to fail closed instead", %{user: user, domain: domain} do
      previous = Application.get_env(:email_provider, EmailProvider.Moderation, [])

      Application.put_env(:email_provider, EmailProvider.Moderation,
        enabled: true,
        api_key: "test-key",
        on_error: :block,
        plug: fn conn -> Plug.Conn.resp(conn, 500, "upstream is down") end
      )

      on_exit(fn -> Application.put_env(:email_provider, EmailProvider.Moderation, previous) end)

      assert {:error, :content_rejected, details} =
               Mail.send_message(user, domain, send_params(domain))

      refute details.screened
    end
  end

  describe "an empty moderation key" do
    test "is treated as no key, not as a key that fails", %{user: user, domain: domain} do
      previous = Application.get_env(:email_provider, EmailProvider.Moderation, [])

      # No plug: if this made a request at all, it would try the real network.
      Application.put_env(:email_provider, EmailProvider.Moderation, enabled: true, api_key: "")
      on_exit(fn -> Application.put_env(:email_provider, EmailProvider.Moderation, previous) end)

      assert {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))
      assert message.moderation_action == "not_screened"
      assert is_nil(message.moderation_checked_at)
    end
  end

  describe "spam filtering" do
    test "refuses outbound content the spam filter flags, even when moderation is clean",
         %{user: user, domain: domain} do
      stub_moderation(flagged: false, categories: [])
      stub_spam_filter(is_spam: true, category: "phishing")

      assert {:error, :content_rejected, details} =
               Mail.send_message(user, domain, send_params(domain))

      assert "phishing" in details.categories
      assert Warmup.sent_today(domain) == 0

      assert [message] = Repo.all(Message)
      assert message.status == "rejected"
      assert message.moderation_flagged
      assert "phishing" in message.moderation_categories
    end

    test "an inbound message the spam filter flags is filed in spam, not dropped", %{
      domain: domain
    } do
      stub_moderation(flagged: false, categories: [])
      stub_spam_filter(is_spam: true, category: "bulk_unsolicited")

      assert {:ok, message} =
               Mail.receive_message(domain, %{
                 sender: "deals@bulk-mailer.test",
                 recipients: ["inbox@#{domain.name}"],
                 subject: "You won't believe this offer",
                 text: "Buy now, limited time only"
               })

      assert message.folder == "spam"
      assert message.moderation_action == "filed_spam"
      assert "bulk_unsolicited" in message.moderation_categories
    end

    test "a message both screeners clear sends normally, with both counted as screened",
         %{user: user, domain: domain} do
      stub_moderation(flagged: false, categories: [])
      stub_spam_filter(is_spam: false, category: "none")

      assert {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))
      refute message.moderation_flagged
      assert message.moderation_action == "allowed"
    end

    test "a spam-filter outage does not stop the send by default", %{user: user, domain: domain} do
      stub_moderation(flagged: false, categories: [])
      previous = Application.get_env(:email_provider, EmailProvider.SpamFilter, [])

      Application.put_env(:email_provider, EmailProvider.SpamFilter,
        enabled: true,
        api_key: "test-key",
        on_error: :allow,
        plug: fn conn -> Plug.Conn.resp(conn, 500, "the model is down") end
      )

      on_exit(fn -> Application.put_env(:email_provider, EmailProvider.SpamFilter, previous) end)

      assert {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))
      # Moderation screened it clean, so the merged verdict still reads
      # "allowed" — the outage cost nothing here, which is exactly the point
      # of running two independent screeners.
      assert message.moderation_action == "allowed"
    end
  end

  describe "suppressions" do
    test "drops a suppressed recipient and sends to the rest", %{user: user, domain: domain} do
      {:ok, _} = Suppressions.add(domain, "bounce", "bad@elsewhere.test", %{reason: "550"})

      params = send_params(domain, %{"to" => "bad@elsewhere.test,good@elsewhere.test"})

      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.recipients == ["good@elsewhere.test"]
      assert Warmup.sent_today(domain) == 1
    end

    test "refuses when every recipient is suppressed", %{user: user, domain: domain} do
      {:ok, _} = Suppressions.add(domain, "unsubscribe", "recipient@elsewhere.test")

      assert {:error, :all_recipients_suppressed, details} =
               Mail.send_message(user, domain, send_params(domain))

      assert [%{type: "unsubscribe"}] = details.suppressed
    end

    test "a tag-scoped unsubscribe only bites messages carrying that tag", %{
      user: user,
      domain: domain
    } do
      {:ok, _} =
        Suppressions.add(domain, "unsubscribe", "recipient@elsewhere.test", %{tag: "newsletter"})

      assert {:ok, [_]} =
               Mail.send_message(user, domain, send_params(domain, %{"o:tag" => "receipts"}))

      assert {:error, :all_recipients_suppressed, _} =
               Mail.send_message(user, domain, send_params(domain, %{"o:tag" => "newsletter"}))
    end
  end

  describe "templates, variables and scheduling" do
    test "renders a stored template", %{user: user, domain: domain} do
      {:ok, _template} =
        Templates.create(domain, %{
          "name" => "welcome",
          "template" => "<p>Hello {{name}}, welcome to {{product}}.</p>",
          "subject" => "Welcome, {{name}}"
        })

      params =
        domain
        |> send_params()
        |> Map.drop(["text", "subject"])
        |> Map.merge(%{
          "template" => "welcome",
          "t:variables" => Jason.encode!(%{"name" => "Ada", "product" => "HoneyTrap"})
        })

      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.body_html == "<p>Hello Ada, welcome to HoneyTrap.</p>"
      assert message.subject == "Welcome, Ada"
    end

    test "an unknown template is a 404, not a blank message", %{user: user, domain: domain} do
      params = send_params(domain, %{"template" => "nope"})
      assert {:error, :not_found, details} = Mail.send_message(user, domain, params)
      assert details.message =~ "nope"
    end

    test "recipient variables produce one message per recipient", %{user: user, domain: domain} do
      params =
        send_params(domain, %{
          "to" => "a@elsewhere.test,b@elsewhere.test",
          "text" => "Hello %recipient.name%",
          "recipient-variables" =>
            Jason.encode!(%{
              "a@elsewhere.test" => %{"name" => "Ada"},
              "b@elsewhere.test" => %{"name" => "Bob"}
            })
        })

      assert {:ok, messages} = Mail.send_message(user, domain, params)
      assert length(messages) == 2
      assert Enum.map(messages, & &1.body_text) |> Enum.sort() == ["Hello Ada", "Hello Bob"]
      # Distinct Message-IDs: two messages, two identities on the wire.
      assert messages |> Enum.map(& &1.rfc_message_id) |> Enum.uniq() |> length() == 2
    end

    test "an unknown placeholder is left visible rather than blanked", %{
      user: user,
      domain: domain
    } do
      params =
        send_params(domain, %{
          "text" => "Hello %recipient.nickname%",
          "recipient-variables" =>
            Jason.encode!(%{"recipient@elsewhere.test" => %{"name" => "Ada"}})
        })

      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.body_text == "Hello %recipient.nickname%"
    end

    test "schedules a message for later", %{user: user, domain: domain} do
      at = DateTime.utc_now() |> DateTime.add(3600, :second)
      params = send_params(domain, %{"o:deliverytime" => DateTime.to_iso8601(at)})

      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.status == "scheduled"
      assert DateTime.diff(message.scheduled_at, at) |> abs() < 2
    end

    test "refuses a delivery time too far out", %{user: user, domain: domain} do
      at = DateTime.utc_now() |> DateTime.add(10 * 86_400, :second)
      params = send_params(domain, %{"o:deliverytime" => DateTime.to_iso8601(at)})

      assert {:error, :bad_request, reason} = Mail.send_message(user, domain, params)
      assert reason =~ "at most"
    end

    test "accepts an RFC 2822 delivery time", %{user: user, domain: domain} do
      params = send_params(domain, %{"o:deliverytime" => "Fri, 11 Sep 2026 18:00:00 +0000"})
      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.scheduled_at.year == 2026
    end

    test "carries tags and custom headers and variables", %{user: user, domain: domain} do
      params =
        send_params(domain, %{
          "o:tag" => ["welcome", "onboarding"],
          "h:X-Campaign" => "spring",
          "v:customer_id" => "42"
        })

      assert {:ok, [message]} = Mail.send_message(user, domain, params)
      assert message.tags == ["welcome", "onboarding"]
      assert message.headers["X-Campaign"] == "spring"
      assert message.variables["customer_id"] == 42
    end
  end

  defp inbound(domain, attrs \\ %{}) do
    {:ok, message} =
      Mail.receive_message(
        domain,
        Map.merge(
          %{
            sender: "Pat <pat@partner.test>",
            recipients: ["Support <support@#{domain.name}>"],
            subject: "Question",
            text: "First line.\n\nSecond line.",
            message_id: "<orig-1@partner.test>",
            headers: %{}
          },
          attrs
        )
      )

    message
  end

  defp loaded(user, message), do: Mail.get_user_message(user, message.id)

  describe "replies" do
    test "answer inbound mail from the address it was sent to", %{user: user, domain: domain} do
      draft = Mail.reply_draft(loaded(user, inbound(domain)))

      assert draft["from"] == "support@#{domain.name}"
      assert draft["to"] == "Pat <pat@partner.test>"
      assert draft["subject"] == "Re: Question"
      assert draft["text"] =~ "pat@partner.test> wrote:"
      assert draft["text"] =~ "> First line.\n>\n> Second line."
      # Room to write above the quote, rather than the cursor landing in it.
      assert String.starts_with?(draft["text"], "\n\n")
    end

    test "honour Reply-To over the sender", %{user: user, domain: domain} do
      message = inbound(domain, %{headers: %{"reply-to" => "help@partner.test"}})

      assert Mail.reply_draft(loaded(user, message))["to"] == "help@partner.test"
    end

    test "accept a recipient at a subdomain, and leave from blank when there is none",
         %{user: user, domain: domain} do
      sub = inbound(domain, %{recipients: ["ops@eu.#{domain.name}"]})
      assert Mail.reply_draft(loaded(user, sub))["from"] == "ops@eu.#{domain.name}"

      # Reached the domain without naming one of its addresses: a Bcc, a forward.
      blind = inbound(domain, %{recipients: ["someone@elsewhere.test"]})
      assert Mail.reply_draft(loaded(user, blind))["from"] == nil
    end

    test "follow up outbound mail to the same people, without stacking Re:",
         %{user: user, domain: domain} do
      {:ok, [sent]} =
        Mail.send_message(
          user,
          domain,
          send_params(domain, %{
            "to" => "a@elsewhere.test, b@elsewhere.test",
            "subject" => "RE: Hi"
          })
        )

      draft = Mail.reply_draft(loaded(user, sent))

      assert draft["from"] == "sender@#{domain.name}"
      assert draft["to"] == "a@elsewhere.test, b@elsewhere.test"
      assert draft["subject"] == "RE: Hi"
    end

    test "thread the reply under the original", %{user: user, domain: domain} do
      message =
        inbound(domain, %{
          message_id: "orig-2@partner.test",
          headers: %{"references" => "<root@partner.test>\r\n <mid@partner.test>"}
        })

      {:ok, [reply]} =
        Mail.send_reply(user, loaded(user, message), %{
          "from" => "support@#{domain.name}",
          "to" => message.sender,
          "subject" => "Re: Question",
          "text" => "Answer.",
          "o:testmode" => "yes"
        })

      assert reply.direction == "outbound"
      assert reply.recipients == ["Pat <pat@partner.test>"]
      # A bare id gains its angle brackets; a folded References header is
      # flattened onto one line before it goes back out on the wire.
      assert reply.headers["In-Reply-To"] == "<orig-2@partner.test>"

      assert reply.headers["References"] ==
               "<root@partner.test> <mid@partner.test> <orig-2@partner.test>"

      rendered = EmailProvider.Delivery.Mime.render(reply)
      assert rendered =~ "In-Reply-To: <orig-2@partner.test>\r\n"
    end

    test "go through the same checks as any send", %{user: user, domain: domain} do
      message = loaded(user, inbound(domain))

      assert {:error, :forbidden_sender, _} =
               Mail.send_reply(user, message, %{
                 "from" => "me@not-yours.test",
                 "to" => "pat@partner.test",
                 "text" => "Answer."
               })
    end

    test "refuse a message that belongs to somebody else", %{user: user, domain: domain} do
      message = loaded(user, inbound(domain))
      stranger = user_fixture()

      assert_raise FunctionClauseError, fn ->
        Mail.send_reply(stranger, message, %{"from" => "x@#{domain.name}", "text" => "hi"})
      end
    end
  end

  describe "list_events/2 time filters" do
    setup %{user: user, domain: domain} do
      {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))

      # :utc_datetime_usec insists on microsecond precision, so the time is
      # built with it rather than being truncated to the second.
      at = fn hour ->
        DateTime.new!(~D[2026-12-18], Time.new!(hour, 0, 0, {0, 6}), "Etc/UTC")
      end

      for hour <- [10, 14, 20] do
        EmailProvider.Repo.insert!(%EmailProvider.Mail.Event{
          message_id: message.id,
          domain_id: domain.id,
          type: "opened",
          recipient: "reader-#{hour}@elsewhere.test",
          tags: [],
          payload: %{},
          occurred_at: at.(hour)
        })
      end

      %{domain: domain, at: at}
    end

    test "begin keeps what came after it", %{domain: domain, at: at} do
      events =
        Mail.list_events(domain, %{"event" => "opened", "begin" => DateTime.to_iso8601(at.(13))})

      assert length(events) == 2
      refute Enum.any?(events, &(&1.recipient == "reader-10@elsewhere.test"))
    end

    test "end keeps what came before it", %{domain: domain, at: at} do
      events =
        Mail.list_events(domain, %{"event" => "opened", "end" => DateTime.to_iso8601(at.(13))})

      assert [event] = events
      assert event.recipient == "reader-10@elsewhere.test"
    end

    test "together they close a window, which is what lets a history be walked",
         %{domain: domain, at: at} do
      events =
        Mail.list_events(domain, %{
          "event" => "opened",
          "begin" => DateTime.to_iso8601(at.(12)),
          "end" => DateTime.to_iso8601(at.(16))
        })

      assert [event] = events
      assert event.recipient == "reader-14@elsewhere.test"
    end

    test "an empty window is empty rather than everything", %{domain: domain, at: at} do
      assert Mail.list_events(domain, %{
               "event" => "opened",
               "begin" => DateTime.to_iso8601(at.(15)),
               "end" => DateTime.to_iso8601(at.(16))
             }) == []
    end

    test "RFC 2822 is accepted as well as ISO 8601", %{domain: domain} do
      events =
        Mail.list_events(domain, %{
          "event" => "opened",
          "begin" => "Fri, 18 Dec 2026 13:00:00 +0000"
        })

      assert length(events) == 2
    end
  end

  describe "permanent_failure?/1 via the public predicate" do
    # Exercised through bounce?/1, which only fires on a permanent code.
    test "a 451 carrying 4.7.500 is not a 5xx" do
      # The enhanced status code contains a literal "500". A bare \\b5\\d\\d\\b
      # matched it, so Microsoft's deferral was recorded as permanent and
      # never retried - the reply says to try again later in so many words.
      refute Mail.permanent_failure?(
               "451 4.7.500 Server busy. Please try again later from [95.111.235.216]"
             )
    end

    test "a real 5xx reply is still permanent" do
      assert Mail.permanent_failure?("550 5.1.1 User unknown")
      assert Mail.permanent_failure?("554 5.7.1 Service unavailable")
      assert Mail.permanent_failure?("550-5.7.1 [95.111.235.216] Gmail has detected")
    end

    test "a 4xx reply is not permanent" do
      refute Mail.permanent_failure?("451 4.3.0 Temporary server error")
      refute Mail.permanent_failure?("452 4.2.2 Mailbox full")
    end

    test "an address in the text does not make a failure permanent" do
      refute Mail.permanent_failure?("421 4.4.2 timeout from [95.111.235.216]")
    end

    test "the client's own verdict wins over the rendered text" do
      refute Mail.permanent?({:temporary_failure, ~c"1.2.3.4", "451 4.7.500 Server busy"}, "")
      assert Mail.permanent?({:permanent_failure, ~c"1.2.3.4", "550 5.1.1 User unknown"}, "")
    end
  end

  describe "bounce?/1" do
    # The strings are real, taken from messages this server sent on
    # 18 December 2026.

    test "Gmail refusing on our IP reputation is not the recipient's fault" do
      refute Mail.bounce?(
               "550-5.7.1 [95.111.235.216] Gmail has detected that this message is " <>
                 "likely suspicious due to the very low reputation of the sending IP " <>
                 "address. To best protect our users from spam, the message has been blocked."
             )
    end

    test "a host blocked for policy is not the recipient's fault" do
      refute Mail.bounce?("554 5.7.1 Service unavailable; Client host blocked")
    end

    test "an unauthenticated sender is not the recipient's fault" do
      refute Mail.bounce?("550 5.7.26 Unauthenticated email is not accepted")
    end

    test "being told we send too fast is not the recipient's fault" do
      refute Mail.bounce?("550 5.7.1 Rate limit exceeded for this sender")
    end

    test "a missing mailbox is still a bounce" do
      assert Mail.bounce?("550 5.1.1 User unknown")
    end

    test "the plain-English forms are still bounces" do
      assert Mail.bounce?("550 No such user here")
      assert Mail.bounce?("551 User unknown in local recipient table")
      assert Mail.bounce?("550 Mailbox unavailable")
    end

    test "a rejected recipient address is still a bounce" do
      assert Mail.bounce?(
               "550 5.1.1 <nobody@example.test>: Recipient address rejected: " <>
                 "User unknown in virtual mailbox table"
             )
    end

    test "a deferral is not a bounce" do
      refute Mail.bounce?("451 4.7.500 Server busy. Please try again later")
    end

    test "a policy block is not the recipient's fault, singular or plural" do
      # Mimecast says "policies". The first version of this rule matched
      # only "policy", so 554s from one of the larger mail filters kept
      # being filed as dead mailboxes.
      refute Mail.bounce?(
               "554 Email rejected due to security policies - https://community.mimecast.com"
             )

      refute Mail.bounce?("550 5.7.1 Message rejected due to local policy")
    end

    test "the word spam anywhere means it was about us" do
      refute Mail.bounce?("550 Message rejected as spam")
    end
  end
end
