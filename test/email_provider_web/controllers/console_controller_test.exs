defmodule EmailProviderWeb.ConsoleControllerTest do
  use EmailProviderWeb.ConnCase, async: true

  import EmailProvider.Fixtures

  alias EmailProvider.{Accounts, Domains}

  @password "a sufficiently long password"

  defp sign_in(conn, user) do
    Plug.Test.init_test_session(conn, user_id: user.id)
  end

  defp account(attrs \\ %{}) do
    user_fixture(Map.merge(%{password: @password}, attrs))
  end

  describe "signing up" do
    test "creates an account, signs in, and hands over a key", %{conn: conn} do
      email = unique_email()

      conn =
        post(conn, "/signup", %{"email" => email, "name" => "New", "password" => @password})

      assert redirected_to(conn) == "/account"
      assert %{email: ^email} = Accounts.get_user_by_email(email)

      # Somebody who came to build against the API should leave with a key
      # rather than having to find the page that mints one.
      body =
        conn
        |> recycle()
        |> sign_in(Accounts.get_user_by_email(email))
        |> get("/account")
        |> html_response(200)

      assert body =~ "ep_live_"
      assert body =~ "only time it is shown"
    end

    test "shows the key once and not again", %{conn: conn} do
      email = unique_email()
      conn = post(conn, "/signup", %{"email" => email, "password" => @password})
      user = Accounts.get_user_by_email(email)

      first = conn |> recycle() |> sign_in(user) |> get("/account") |> html_response(200)
      assert first =~ "ep_live_"

      # A reload must not repeat a secret that was described as shown once.
      second = build_conn() |> sign_in(user) |> get("/account") |> html_response(200)
      refute second =~ "only time it is shown"
    end

    test "reports a password that is too short", %{conn: conn} do
      email = unique_email()
      conn = post(conn, "/signup", %{"email" => email, "password" => "short"})

      # The form comes back with the problem named, rather than redirecting.
      assert html_response(conn, 200) =~ "Password"
      assert is_nil(Accounts.get_user_by_email(email))
    end

    test "reports an address that is already taken", %{conn: conn} do
      user = account()
      conn = post(conn, "/signup", %{"email" => user.email, "password" => @password})

      assert html_response(conn, 200) =~ "Email"
    end
  end

  describe "signing in" do
    test "works, and returns to where you were headed", %{conn: conn} do
      user = account()

      conn =
        conn
        |> get("/send")
        |> recycle()
        |> post("/login", %{"email" => user.email, "password" => @password})

      assert redirected_to(conn) == "/send"
    end

    test "does not say which half was wrong", %{conn: conn} do
      user = account()

      wrong_password = post(conn, "/login", %{"email" => user.email, "password" => "nope"})

      unknown_email =
        post(build_conn(), "/login", %{"email" => "nobody@nowhere.test", "password" => @password})

      # Distinguishing the two would turn this form into a way to find out which
      # addresses have accounts.
      assert html_response(wrong_password, 200) =~ "do not match"
      assert html_response(unknown_email, 200) =~ "do not match"
    end

    test "signing out ends the session", %{conn: conn} do
      user = account()
      conn = conn |> sign_in(user) |> post("/logout")

      assert redirected_to(conn) == "/"
      assert build_conn() |> get("/domains") |> redirected_to() == "/login"
    end
  end

  describe "pages that need an account" do
    test "redirect to login when signed out", %{conn: conn} do
      for path <- ["/domains", "/send", "/messages", "/account"] do
        assert conn |> get(path) |> redirected_to() == "/login",
               "#{path} should require signing in"
      end
    end

    test "a suspended account is signed out immediately", %{conn: conn} do
      user = account()

      user
      |> EmailProvider.Accounts.User.changeset(%{status: "suspended"})
      |> EmailProvider.Repo.update!()

      # The user is looked up per request rather than trusted from the cookie,
      # so suspension bites now rather than when the session expires.
      assert conn |> sign_in(user) |> get("/domains") |> redirected_to() == "/login"
    end
  end

  describe "domains" do
    setup %{conn: conn} do
      user = account()
      %{conn: sign_in(conn, user), user: user}
    end

    test "lists them and adds one", %{conn: conn, user: user} do
      assert get(conn, "/domains") |> html_response(200) =~ "No domains yet"

      created = post(conn, "/domains", %{"name" => "console-test.example.com"})
      assert redirected_to(created) == "/domains/console-test.example.com"

      # The SMTP password exists in the clear exactly once, and this is it.
      assert Phoenix.Flash.get(created.assigns.flash, :info) =~ "SMTP password"
      assert Domains.get_user_domain(user, "console-test.example.com")
    end

    test "reports a malformed name instead of a changeset", %{conn: conn} do
      conn = post(conn, "/domains", %{"name" => "not a domain"})

      assert redirected_to(conn) == "/domains"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "bare domain"
    end

    test "shows the records to publish and how far along it is", %{conn: conn, user: user} do
      domain = domain_fixture(user, %{verified: false})
      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "v=spf1"
      assert body =~ "v=DKIM1"
      assert body =~ "SPF record published"
      assert body =~ "Not verified yet"
    end

    test "verifying says what is still missing", %{conn: conn, user: user} do
      domain = domain_fixture(user, %{verified: false})
      conn = post(conn, "/domains/#{domain.name}/verify")

      assert redirected_to(conn) == "/domains/#{domain.name}"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "SPF and DKIM"
    end

    test "another account's domain is not reachable", %{conn: conn} do
      other = domain_fixture(account())

      conn = get(conn, "/domains/#{other.name}")
      assert redirected_to(conn) == "/domains"
    end
  end

  describe "sending" do
    setup %{conn: conn} do
      user = account()
      domain = domain_fixture(user)
      %{conn: sign_in(conn, user), user: user, domain: domain}
    end

    test "says so when there is nothing to send from", %{conn: conn} do
      user = account()
      body = build_conn() |> sign_in(user) |> get("/send") |> html_response(200)

      assert body =~ "No verified domain yet"
    end

    test "offers only verified domains", %{conn: conn, user: user, domain: domain} do
      unverified = domain_fixture(user, %{verified: false})
      body = conn |> get("/send") |> html_response(200)

      assert body =~ domain.name
      refute body =~ unverified.name
    end

    test "sends, and lands on the message list", %{conn: conn, domain: domain} do
      conn =
        post(conn, "/send", %{
          "domain" => domain.name,
          "from" => "me@#{domain.name}",
          "to" => "someone@elsewhere.test",
          "subject" => "Hello",
          "text" => "Body"
        })

      assert redirected_to(conn) == "/messages"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Queued"
    end

    test "test mode says plainly that nothing was sent", %{conn: conn, domain: domain} do
      conn =
        post(conn, "/send", %{
          "domain" => domain.name,
          "from" => "me@#{domain.name}",
          "to" => "someone@elsewhere.test",
          "text" => "Body",
          "test_mode" => "yes"
        })

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Nothing was sent"
    end

    test "refuses a from address on someone else's domain, in plain words",
         %{conn: conn, domain: domain} do
      conn =
        post(conn, "/send", %{
          "domain" => domain.name,
          "from" => "spoofed@not-mine.test",
          "to" => "victim@elsewhere.test",
          "text" => "Body"
        })

      body = html_response(conn, 200)

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
               "must be an address at #{domain.name}"

      # What was typed comes back, rather than an empty form.
      assert body =~ "victim@elsewhere.test"
    end

    test "cannot send from a domain belonging to someone else", %{conn: conn} do
      other = domain_fixture(account())

      conn =
        post(conn, "/send", %{
          "domain" => other.name,
          "from" => "me@#{other.name}",
          "to" => "someone@elsewhere.test",
          "text" => "Body"
        })

      assert html_response(conn, 200)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "domain you own"
    end
  end

  describe "message detail" do
    setup %{conn: conn} do
      user = account()
      domain = domain_fixture(user)
      %{conn: sign_in(conn, user), user: user, domain: domain}
    end

    test "a row links to its detail page", %{conn: conn, domain: domain} do
      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "Clickable subject",
          text: "Hello."
        })

      body = conn |> get("/messages") |> html_response(200)

      assert body =~ "/messages/#{message.id}"
      assert body =~ "Clickable subject"
    end

    test "sent mail is a tab away, not mixed into the inbox", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {:ok, [sent]} =
        EmailProvider.Mail.send_message(
          user,
          domain,
          send_params(domain, %{"subject" => "Something I sent"})
        )

      refute conn |> get("/messages") |> html_response(200) =~ "Something I sent"
      assert conn |> get("/messages?box=sent") |> html_response(200) =~ "Something I sent"
      assert conn |> get("/messages?box=all") |> html_response(200) =~ "/messages/#{sent.id}"
    end

    test "shows the body, correspondents, and status of a sent message", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {:ok, [message]} =
        EmailProvider.Mail.send_message(
          user,
          domain,
          send_params(domain, %{"subject" => "Full detail", "text" => "The message body."})
        )

      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ "Full detail"
      assert body =~ "The message body."
      assert body =~ "recipient@elsewhere.test"
      assert body =~ message.status
    end

    test "shows an inbound message's sender rather than a recipient list", %{
      user: user,
      domain: domain
    } do
      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "Inbound",
          text: "Hello from outside."
        })

      owner_conn = build_conn() |> sign_in(user)
      body = owner_conn |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ "someone@elsewhere.test"
    end

    test "renders an HTML body inside a sandbox rather than executing it", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {:ok, [message]} =
        EmailProvider.Mail.send_message(
          user,
          domain,
          send_params(domain, %{
            "subject" => "HTML body",
            "html" => "<p>Hello <strong>there</strong></p><script>alert(1)</script>"
          })
        )

      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      # The body is escaped into an iframe's srcdoc attribute, not rendered
      # into the page — so a literal, live <script> tag must never appear.
      assert body =~ "sandbox=\"\""
      assert body =~ "srcdoc="
      refute body =~ "<script>alert(1)</script>"
    end

    test "cannot be viewed by another account", %{user: user, domain: domain} do
      {:ok, [message]} = EmailProvider.Mail.send_message(user, domain, send_params(domain))

      stranger = account()
      conn = build_conn() |> sign_in(stranger) |> get("/messages/#{message.id}")

      assert redirected_to(conn) == "/messages"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not found"
    end

    test "a nonexistent or malformed id redirects rather than erroring", %{conn: conn} do
      conn = get(conn, "/messages/not-a-uuid")
      assert redirected_to(conn) == "/messages"

      conn = get(build_conn() |> sign_in(account()), "/messages/#{Ecto.UUID.generate()}")
      assert redirected_to(conn) == "/messages"
    end
  end

  describe "the opens and clicks readout" do
    setup do
      user = account()
      %{user: user, domain: domain_fixture(user), conn: build_conn() |> sign_in(user)}
    end

    test "a domain that has delivered nothing shows a dash, not nought", %{
      conn: conn,
      domain: domain
    } do
      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "Opens and clicks"
      # 0.0% would read as "nobody opened your mail" rather than "no mail yet".
      assert body =~ "—"
      refute body =~ "0.0%"
    end

    test "rates are counted against delivered mail, once per message", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      delivered =
        for _ <- 1..4 do
          {:ok, [message]} =
            EmailProvider.Mail.send_message(user, domain, %{
              "from" => "me@#{domain.name}",
              "to" => "someone@elsewhere.test",
              "html" => "<p>hi</p>"
            })

          message
          |> EmailProvider.Mail.Message.changeset(%{
            status: "sent",
            delivered_at: DateTime.utc_now()
          })
          |> EmailProvider.Repo.update!()
        end

      [first, second | _] = delivered

      # Two opens on one message still count as one message opened.
      EmailProvider.Mail.record_event(first, "opened", %{"automated" => false})
      EmailProvider.Mail.record_event(first, "opened", %{"automated" => false})
      EmailProvider.Mail.record_event(second, "clicked", %{"automated" => false})

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "25.0%"

      engagement = EmailProvider.Mail.engagement(domain)
      assert engagement.open_rate == 25.0
      assert engagement.click_rate == 25.0
      assert engagement.read_open_rate == 25.0
      assert engagement.read_click_rate == 25.0
    end

    test "a machine's hits are counted apart from a reader's", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      delivered =
        for _ <- 1..4 do
          {:ok, [message]} =
            EmailProvider.Mail.send_message(user, domain, %{
              "from" => "me@#{domain.name}",
              "to" => "someone@elsewhere.test",
              "html" => "<p>hi</p>"
            })

          message
          |> EmailProvider.Mail.Message.changeset(%{
            status: "sent",
            delivered_at: DateTime.utc_now()
          })
          |> EmailProvider.Repo.update!()
        end

      [gateway, reader, both | _] = delivered

      EmailProvider.Mail.record_event(gateway, "opened", %{"automated" => true})
      EmailProvider.Mail.record_event(reader, "opened", %{"automated" => false})

      # One message fetched by the gateway and then opened by the person it
      # was sent to. Both are recorded; only one of them is a reader.
      EmailProvider.Mail.record_event(both, "opened", %{"automated" => true})
      EmailProvider.Mail.record_event(both, "opened", %{"automated" => false})

      engagement = EmailProvider.Mail.engagement(domain)

      assert engagement.opened == 3
      assert engagement.read_opened == 2
      assert engagement.open_rate == 75.0
      assert engagement.read_open_rate == 50.0

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      # The figure other providers publish leads, so a sender can compare it
      # with what they are used to, and the reader share sits beside it so
      # the gap is visible rather than hidden.
      assert body =~ "75.0%"
      assert body =~ "3 messages · 2 of them a reader's"
    end

    test "an unclassified hit counts in the headline total but not as a reader", %{
      user: user,
      domain: domain
    } do
      {:ok, [message]} =
        EmailProvider.Mail.send_message(user, domain, %{
          "from" => "me@#{domain.name}",
          "to" => "someone@elsewhere.test",
          "html" => "<p>hi</p>"
        })

      message =
        message
        |> EmailProvider.Mail.Message.changeset(%{
          status: "sent",
          delivered_at: DateTime.utc_now()
        })
        |> EmailProvider.Repo.update!()

      # A hit from before classification existed. There is nothing on it to
      # say which it was, so it is not claimed as a reader.
      EmailProvider.Mail.record_event(message, "opened", %{})

      engagement = EmailProvider.Mail.engagement(domain)

      assert engagement.opened == 1
      assert engagement.read_opened == 0
      assert engagement.read_open_rate == 0.0
    end

    test "a new domain tracks opens and clicks without being asked", %{domain: domain} do
      assert domain.tracking_opens
      assert domain.tracking_clicks
    end

    test "the owner can turn tracking off again", %{conn: conn, domain: domain} do
      conn = post(conn, "/domains/#{domain.name}/tracking", %{})

      assert redirected_to(conn) == "/domains/#{domain.name}"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Tracking is off"

      reloaded = EmailProvider.Domains.get_domain_by_name(domain.name)
      refute reloaded.tracking_opens
      refute reloaded.tracking_clicks
    end

    test "and turn only opens back on", %{conn: conn, domain: domain} do
      conn = post(conn, "/domains/#{domain.name}/tracking", %{"tracking_opens" => "yes"})

      reloaded = EmailProvider.Domains.get_domain_by_name(domain.name)
      assert reloaded.tracking_opens
      refute reloaded.tracking_clicks
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Opens are tracked"
    end

    test "another account cannot touch this domain's tracking", %{domain: domain} do
      stranger = account(%{email: "stranger-tracking@example.test"})

      conn =
        build_conn()
        |> sign_in(stranger)
        |> post("/domains/#{domain.name}/tracking", %{"tracking_opens" => "yes"})

      assert redirected_to(conn) == "/domains"
      assert EmailProvider.Domains.get_domain_by_name(domain.name).tracking_opens
    end
  end

  describe "attaching a file in the console" do
    setup do
      user = account()
      %{user: user, domain: domain_fixture(user), conn: build_conn() |> sign_in(user)}
    end

    test "a file chosen on the send form goes out with the message", %{
      conn: conn,
      domain: domain
    } do
      conn =
        post(conn, "/send", %{
          "domain" => domain.name,
          "from" => "me@#{domain.name}",
          "to" => "customer@elsewhere.test",
          "subject" => "Invoice",
          "text" => "Attached.",
          "test_mode" => "yes",
          "attachment" => [
            %Plug.Upload{
              path: write_temp("console.pdf", "%PDF console"),
              filename: "console.pdf",
              content_type: "application/pdf"
            }
          ]
        })

      assert redirected_to(conn) == "/messages"

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.one!()
        |> EmailProvider.Repo.preload(:attachments)

      assert [stored] = message.attachments
      assert stored.filename == "console.pdf"
      assert EmailProvider.Delivery.Mime.render(message) =~ Base.encode64("%PDF console")
    end

    test "an empty file field attaches nothing at all", %{conn: conn, domain: domain} do
      conn =
        post(conn, "/send", %{
          "domain" => domain.name,
          "from" => "me@#{domain.name}",
          "to" => "customer@elsewhere.test",
          "subject" => "Nothing attached",
          "text" => "Just words.",
          "test_mode" => "yes",
          # What a browser posts when the picker was never opened.
          "attachment" => [%Plug.Upload{path: "/dev/null", filename: "", content_type: nil}]
        })

      assert redirected_to(conn) == "/messages"

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.one!()
        |> EmailProvider.Repo.preload(:attachments)

      assert message.attachments == []
    end
  end

  describe "a message this account sent with a file on it" do
    setup do
      user = account()
      domain = domain_fixture(user)

      {:ok, [message]} =
        EmailProvider.Mail.send_message(user, domain, %{
          "from" => "billing@#{domain.name}",
          "to" => "customer@example.com",
          "subject" => "Invoice",
          "text" => "Attached.",
          "o:testmode" => "yes",
          "attachment" => %Plug.Upload{
            path: write_temp("invoice.pdf", "%PDF-1.4 sent"),
            filename: "invoice.pdf",
            content_type: "application/pdf"
          }
        })

      %{conn: build_conn() |> sign_in(user), user: user, message: message}
    end

    defp write_temp(name, data) do
      path = Path.join(System.tmp_dir!(), "#{System.unique_integer([:positive])}-#{name}")
      File.write!(path, data)
      on_exit(fn -> File.rm(path) end)
      path
    end

    test "lists what it was sent with and hands the file back", %{
      conn: conn,
      user: user,
      message: message
    } do
      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ "Attachments"
      assert body =~ "invoice.pdf"

      download =
        build_conn() |> sign_in(user) |> get("/messages/#{message.id}/attachments/0")

      assert download.status == 200
      assert download.resp_body == "%PDF-1.4 sent"
    end

    test "is not told it arrived in pieces", %{conn: conn, message: message} do
      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      # Wording written for received mail, and nonsense on a message this
      # account sent itself.
      refute body =~ "reached us already split into fields"
      refute body =~ "carried no files of its own"
    end
  end

  describe "a message that carries its pictures with it" do
    @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    setup do
      user = account()
      domain = domain_fixture(user)

      raw = """
      From: Dispatch <dispatch@elsewhere.test>\r
      To: me@#{domain.name}\r
      Subject: Your order has shipped\r
      MIME-Version: 1.0\r
      Content-Type: multipart/related; boundary="REL"\r
      \r
      --REL\r
      Content-Type: text/html; charset=utf-8\r
      \r
      <html><body><img src="cid:logo123"></body></html>\r
      --REL\r
      Content-Type: image/png; name="logo.png"\r
      Content-Transfer-Encoding: base64\r
      Content-ID: <logo123>\r
      Content-Disposition: inline; filename="logo.png"\r
      \r
      #{@png}\r
      --REL\r
      Content-Type: application/pdf; name="invoice.pdf"\r
      Content-Transfer-Encoding: base64\r
      Content-Disposition: attachment; filename="invoice.pdf"\r
      \r
      JVBERi0xLjQK\r
      --REL--\r
      """

      parsed = EmailProvider.Delivery.Inbound.parse(raw)

      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: parsed.from,
          recipients: ["me@#{domain.name}"],
          subject: parsed.subject,
          text: parsed.text,
          html: parsed.html,
          headers: parsed.headers,
          raw: parsed.raw
        })

      %{user: user, domain: domain, message: message, conn: build_conn() |> sign_in(user)}
    end

    test "shows the picture in the body instead of a broken image", %{
      conn: conn,
      message: message
    } do
      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      # The srcdoc is HTML-escaped into an attribute, so the data: URI appears
      # with escaped quotes around it rather than as written.
      assert body =~ "data:image/png;base64,"
      refute body =~ "cid:logo123"
    end

    test "lists what the message carried, with a way to keep a copy", %{
      conn: conn,
      message: message
    } do
      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ "Attachments"
      assert body =~ "invoice.pdf"
      assert body =~ "logo.png"
      assert body =~ "/messages/#{message.id}/attachments/0"
      assert body =~ "/messages/#{message.id}/attachments/1"
    end

    test "serves an attachment as a file and never as a page", %{conn: conn, message: message} do
      conn = get(conn, "/messages/#{message.id}/attachments/1")

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]

      assert get_resp_header(conn, "content-disposition") == [
               ~s(attachment; filename="invoice.pdf")
             ]

      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert conn.resp_body == Base.decode64!("JVBERi0xLjQK")
    end

    test "hands over the message exactly as it arrived", %{conn: conn, message: message} do
      conn = get(conn, "/messages/#{message.id}/original")

      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition =~ ".eml"
      assert conn.resp_body =~ "Content-Type: multipart/related"
    end

    test "says a message carried nothing rather than leaving it ambiguous", %{user: user} do
      domain = domain_fixture(user)

      {:ok, plain} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "No parts at all",
          text: "Just words.",
          raw: "From: someone@elsewhere.test\r\nSubject: No parts at all\r\n\r\nJust words.\r\n"
        })

      body = build_conn() |> sign_in(user) |> get("/messages/#{plain.id}") |> html_response(200)

      # Plain text has nowhere to put a picture, which is its own answer.
      assert body =~ "plain text only"
      assert body =~ "/messages/#{plain.id}/original"
    end

    test "an HTML message with nothing attached says where its pictures live", %{user: user} do
      domain = domain_fixture(user)

      raw =
        "From: someone@elsewhere.test\r\nSubject: Hosted elsewhere\r\n" <>
          "Content-Type: text/html; charset=utf-8\r\n\r\n" <>
          "<p>See <img src=\"https://cdn.elsewhere.test/banner.png\"></p>\r\n"

      {:ok, hosted} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "Hosted elsewhere",
          html: "<p>See <img src=\"https://cdn.elsewhere.test/banner.png\"></p>",
          raw: raw
        })

      body = build_conn() |> sign_in(user) |> get("/messages/#{hosted.id}") |> html_response(200)

      assert body =~ "carried no files of its own"
      refute body =~ "plain text only"
    end

    test "says so when the message never reached us whole", %{user: user} do
      domain = domain_fixture(user)

      # What the inbound endpoint stores when a forwarder posts parsed fields.
      {:ok, forwarded} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "Forwarded in pieces",
          html: "<p>A picture was here</p>"
        })

      body =
        build_conn() |> sign_in(user) |> get("/messages/#{forwarded.id}") |> html_response(200)

      assert body =~ "never received"
      refute body =~ "/messages/#{forwarded.id}/original"

      # And the download says the same rather than erroring.
      conn = build_conn() |> sign_in(user) |> get("/messages/#{forwarded.id}/original")
      assert redirected_to(conn) == "/messages/#{forwarded.id}"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "was not kept"
    end

    test "will not hand an attachment to another account", %{message: message} do
      conn =
        build_conn() |> sign_in(account()) |> get("/messages/#{message.id}/attachments/0")

      assert redirected_to(conn) == "/messages/#{message.id}"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not there"
    end

    test "a position that is not one redirects rather than erroring", %{
      user: user,
      message: message
    } do
      for index <- ["9", "-1", "nope", "0.5", "1e3"] do
        conn =
          build_conn()
          |> sign_in(user)
          |> get("/messages/#{message.id}/attachments/#{index}")

        assert redirected_to(conn) == "/messages/#{message.id}"
      end
    end
  end

  describe "replying" do
    setup %{conn: conn} do
      user = account()
      domain = domain_fixture(user)

      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "Can you help?",
          text: "Original question.",
          message_id: "<question-1@elsewhere.test>"
        })

      %{conn: sign_in(conn, user), user: user, domain: domain, message: message}
    end

    test "the message page offers a reply already addressed", %{
      conn: conn,
      domain: domain,
      message: message
    } do
      body = conn |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ ~s(action="/messages/#{message.id}/reply")
      assert body =~ ~s(value="me@#{domain.name}")
      assert body =~ ~s(value="someone@elsewhere.test")
      assert body =~ "Re: Can you help?"
      assert body =~ "&gt; Original question."
    end

    test "sends, threads, and lands on the reply", %{conn: conn, domain: domain, message: message} do
      conn =
        post(conn, "/messages/#{message.id}/reply", %{
          "from" => "me@#{domain.name}",
          "to" => "someone@elsewhere.test",
          "subject" => "Re: Can you help?",
          "text" => "Here is the answer.",
          "test_mode" => "yes"
        })

      "/messages/" <> reply_id = redirected_to(conn)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Nothing was sent"

      reply = EmailProvider.Repo.get!(EmailProvider.Mail.Message, reply_id)
      assert reply.direction == "outbound"
      assert reply.recipients == ["someone@elsewhere.test"]
      assert reply.body_text == "Here is the answer."
      assert reply.headers["In-Reply-To"] == "<question-1@elsewhere.test>"
    end

    test "a refused reply comes back with what was typed", %{conn: conn, message: message} do
      conn =
        post(conn, "/messages/#{message.id}/reply", %{
          "from" => "me@not-my-domain.test",
          "to" => "someone@elsewhere.test",
          "text" => "Words worth keeping."
        })

      body = html_response(conn, 200)
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "'from' must be an address at"
      assert body =~ "Words worth keeping."
      assert body =~ ~s(value="me@not-my-domain.test")
    end

    test "an unverified domain says why it cannot reply", %{user: user} do
      domain = domain_fixture(user, %{verified: false})

      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          subject: "Early",
          text: "Before DNS."
        })

      body = build_conn() |> sign_in(user) |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ "cannot send a reply yet"
      refute body =~ "/messages/#{message.id}/reply"
    end

    test "a disabled domain says so rather than asking for DNS", %{
      user: user,
      domain: domain,
      message: message
    } do
      domain
      |> EmailProvider.Domains.Domain.changeset(%{state: "disabled"})
      |> EmailProvider.Repo.update!()

      body = build_conn() |> sign_in(user) |> get("/messages/#{message.id}") |> html_response(200)

      assert body =~ "is disabled, so it cannot send a reply"
      refute body =~ "is not verified"
      refute body =~ "/messages/#{message.id}/reply"
    end

    test "cannot reply to another account's message", %{message: message} do
      conn =
        build_conn()
        |> sign_in(account())
        |> post("/messages/#{message.id}/reply", %{
          "from" => "x@elsewhere.test",
          "to" => "someone@elsewhere.test",
          "text" => "Hijack."
        })

      assert redirected_to(conn) == "/messages"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not found"

      refute EmailProvider.Repo.get_by(EmailProvider.Mail.Message, body_text: "Hijack.")
    end
  end

  describe "api keys" do
    setup %{conn: conn} do
      user = account()
      %{conn: sign_in(conn, user), user: user}
    end

    test "created and revoked from the page", %{conn: conn, user: user} do
      created = post(conn, "/account/keys", %{"label" => "for the script"})
      assert redirected_to(created) == "/account"

      [key] = Accounts.list_api_keys(user)
      assert key.label == "for the script"

      revoked = build_conn() |> sign_in(user) |> post("/account/keys/#{key.id}/revoke")
      assert redirected_to(revoked) == "/account"
      assert [%{revoked_at: revoked_at}] = Accounts.list_api_keys(user)
      assert revoked_at
    end

    test "cannot revoke a key belonging to someone else", %{conn: conn} do
      {other_key, _plaintext} = api_key_fixture(account())

      conn = post(conn, "/account/keys/#{other_key.id}/revoke")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "No such key"
      assert %{revoked_at: nil} = EmailProvider.Repo.get!(Accounts.ApiKey, other_key.id)
    end
  end

  describe "navigation" do
    test "shows the admin link to admins and nobody else", %{conn: conn} do
      user = account()
      refute conn |> sign_in(user) |> get("/account") |> html_response(200) =~ ~s(href="/admin")

      {:ok, admin} = Accounts.set_admin(account(), true)

      assert build_conn() |> sign_in(admin) |> get("/account") |> html_response(200) =~
               ~s(href="/admin")
    end
  end

  describe "forms" do
    test "every one of them carries a CSRF token", %{conn: conn} do
      user = account()
      domain = domain_fixture(user)
      authed = sign_in(conn, user)

      for path <- ["/login", "/signup"] do
        assert build_conn() |> get(path) |> html_response(200) =~ "_csrf_token",
               "#{path} has an unprotected form"
      end

      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "someone@elsewhere.test",
          recipients: ["me@#{domain.name}"],
          text: "hi"
        })

      for path <- [
            "/domains",
            "/send",
            "/account",
            "/domains/#{domain.name}",
            "/messages/#{message.id}"
          ] do
        assert authed |> recycle() |> sign_in(user) |> get(path) |> html_response(200) =~
                 "_csrf_token",
               "#{path} has an unprotected form"
      end
    end
  end

  describe "finding mail" do
    setup %{conn: conn} do
      user = user_fixture()
      domain = domain_fixture(user)
      %{conn: sign_in(conn, user), user: user, domain: domain}
    end

    defp inbound(domain, attrs) do
      {:ok, message} =
        EmailProvider.Mail.receive_message(
          domain,
          Map.merge(
            %{
              sender: "someone@elsewhere.test",
              recipients: ["me@#{domain.name}"],
              subject: "A subject",
              text: "A body."
            },
            attrs
          )
        )

      message
    end

    test "searches the sender's address", %{conn: conn, domain: domain} do
      inbound(domain, %{sender: "alice@accounts.test", subject: "From Alice"})
      inbound(domain, %{sender: "bob@elsewhere.test", subject: "From Bob"})

      body = conn |> get("/messages?q=alice@accounts.test") |> html_response(200)

      assert body =~ "From Alice"
      refute body =~ "From Bob"
    end

    test "searches the subject", %{conn: conn, domain: domain} do
      inbound(domain, %{subject: "Invoice 2291"})
      inbound(domain, %{subject: "Something else"})

      body = conn |> get("/messages?q=invoice") |> html_response(200)

      assert body =~ "Invoice 2291"
      refute body =~ "Something else"
    end

    test "searches the body, which is not shown in the list", %{conn: conn, domain: domain} do
      inbound(domain, %{subject: "Has the word", text: "There is a pelican in this one."})
      inbound(domain, %{subject: "Has not", text: "Nothing of the sort."})

      body = conn |> get("/messages?q=pelican") |> html_response(200)

      assert body =~ "Has the word"
      refute body =~ "Has not"
    end

    test "searches the recipients of sent mail", %{conn: conn, user: user, domain: domain} do
      {:ok, _} =
        EmailProvider.Mail.send_message(
          user,
          domain,
          send_params(domain, %{"to" => "hunted@example.test", "subject" => "To the hunted"})
        )

      body = conn |> get("/messages?box=sent&q=hunted@example.test") |> html_response(200)

      assert body =~ "To the hunted"
    end

    test "search is case-insensitive", %{conn: conn, domain: domain} do
      inbound(domain, %{subject: "Quarterly Report"})

      assert conn |> get("/messages?q=QUARTERLY") |> html_response(200) =~ "Quarterly Report"
    end

    test "a wildcard typed into the box is searched for literally", %{
      conn: conn,
      domain: domain
    } do
      inbound(domain, %{subject: "Literal % sign"})
      inbound(domain, %{subject: "No sign here"})

      body = conn |> get("/messages?q=%25") |> html_response(200)

      assert body =~ "Literal"
      refute body =~ "No sign here"
    end

    test "searching does not reach another account's mail", %{conn: conn, domain: domain} do
      inbound(domain, %{subject: "Mine alone"})

      stranger = user_fixture()
      stranger_domain = domain_fixture(stranger)
      inbound(stranger_domain, %{subject: "Mine alone"})

      body = conn |> get("/messages?q=Mine alone") |> html_response(200)

      assert body =~ "1 message"
    end

    test "nothing found says so, and names what was searched for", %{conn: conn} do
      body = conn |> get("/messages?q=nothing+matches+this") |> html_response(200)

      assert body =~ "Nothing matches"
      assert body =~ "nothing matches this"
    end
  end

  describe "paging through mail" do
    setup %{conn: conn} do
      user = user_fixture()
      domain = domain_fixture(user)

      # Inserted straight in rather than through receive_message: thirty trips
      # through screening per test starved the sandbox pool and failed an
      # unrelated test. Explicit timestamps a minute apart also make "newest
      # first" something this actually tests, instead of leaning on the id.
      now = DateTime.utc_now()

      rows =
        for n <- 1..30 do
          %{
            id: Ecto.UUID.generate(),
            user_id: user.id,
            domain_id: domain.id,
            direction: "inbound",
            storage_key: Ecto.UUID.generate(),
            sender: "sender#{n}@elsewhere.test",
            recipients: ["me@#{domain.name}"],
            cc: [],
            subject: "Message number #{n}",
            body_text: "Body #{n}.",
            status: "received",
            folder: "inbox",
            test_mode: false,
            inserted_at: DateTime.add(now, n * 60, :second),
            updated_at: DateTime.add(now, n * 60, :second)
          }
        end

      EmailProvider.Repo.insert_all(EmailProvider.Mail.Message, rows)

      %{conn: sign_in(conn, user), user: user, domain: domain}
    end

    test "the first page holds 25 of 30 and offers the rest", %{conn: conn} do
      body = conn |> get("/messages") |> html_response(200)

      assert body =~ "30 messages"
      assert body =~ "page 1 of 2"
      assert body =~ "Older"
      assert body =~ "?box=inbox&amp;page=2"
    end

    test "the second page holds the remainder", %{conn: conn} do
      first = conn |> get("/messages") |> html_response(200)
      second = conn |> get("/messages?page=2") |> html_response(200)

      # 30 messages, newest first: the oldest five are the ones page one cannot
      # hold, and they must not also appear on page one.
      assert second =~ "Message number 5"
      refute first =~ "Message number 5<"
      assert second =~ "page 2 of 2"
    end

    test "a page past the end lands on the last one rather than empty", %{conn: conn} do
      body = conn |> get("/messages?page=99") |> html_response(200)

      assert body =~ "page 2 of 2"
      assert body =~ "Message number 1<"
    end

    test "a page that is not a number is the first page", %{conn: conn} do
      assert conn |> get("/messages?page=drop+table") |> html_response(200) =~ "page 1 of 2"
    end

    test "paging keeps the box and the search term", %{conn: conn} do
      body = conn |> get("/messages?box=all&q=Message+number+1") |> html_response(200)

      assert body =~ "box=all"
      assert body =~ "q=Message+number+1"
    end

    test "one page of results shows no pager", %{conn: conn, domain: domain} do
      body = conn |> get("/messages?q=number 7") |> html_response(200)

      assert body =~ "Message number 7"
      refute body =~ "Older"
      assert domain
    end
  end

  describe "mailboxes" do
    setup %{conn: conn} do
      user = user_fixture()
      domain = domain_fixture(user)
      %{conn: sign_in(conn, user), user: user, domain: domain}
    end

    defp to_address(domain, address, subject) do
      {:ok, message} =
        EmailProvider.Mail.receive_message(domain, %{
          sender: "outsider@elsewhere.test",
          recipients: [address],
          subject: subject,
          text: "Body."
        })

      message
    end

    test "an address can be declared and shows on the domain page", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      posted = post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      assert redirected_to(posted) == "/domains/#{domain.name}"

      body =
        build_conn() |> sign_in(user) |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "sales@#{domain.name}"
    end

    test "a declared address is stored in lower case", %{conn: conn, user: user, domain: domain} do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "SaLeS"})

      assert [mailbox] = EmailProvider.Domains.list_mailboxes(domain)
      assert mailbox.local_part == "sales"
      assert user
    end

    test "the same address twice is refused", %{conn: conn, domain: domain} do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "SALES"})

      assert [_only_one] = EmailProvider.Domains.list_mailboxes(domain)
    end

    test "an address that is not one is refused", %{conn: conn, domain: domain} do
      conn = post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "not a mailbox!"})

      assert redirected_to(conn) == "/domains/#{domain.name}"
      assert EmailProvider.Domains.list_mailboxes(domain) == []
    end

    test "a mailbox lists the mail addressed to it, whatever case it was sent in", %{
      conn: conn,
      domain: domain
    } do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      [mailbox] = EmailProvider.Domains.list_mailboxes(domain)

      to_address(domain, "sales@#{domain.name}", "For sales")
      to_address(domain, "SALES@#{String.upcase(domain.name)}", "Also for sales")
      to_address(domain, "support@#{domain.name}", "For support")

      body = conn |> get("/messages?mailbox=#{mailbox.id}") |> html_response(200)

      assert body =~ "For sales"
      assert body =~ "Also for sales"
      refute body =~ "For support"
    end

    test "a mailbox declared today finds mail that arrived before it", %{
      conn: conn,
      domain: domain
    } do
      to_address(domain, "sales@#{domain.name}", "Arrived first")

      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      [mailbox] = EmailProvider.Domains.list_mailboxes(domain)

      assert conn |> get("/messages?mailbox=#{mailbox.id}") |> html_response(200) =~
               "Arrived first"
    end

    test "mail no mailbox claims is still reachable", %{conn: conn, domain: domain} do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})

      to_address(domain, "sales@#{domain.name}", "Claimed")
      to_address(domain, "stray@#{domain.name}", "Unclaimed")

      body = conn |> get("/messages?mailbox=unclaimed:#{domain.id}") |> html_response(200)

      assert body =~ "Unclaimed"
      refute body =~ "Claimed"
    end

    test "a whole domain can be read at once", %{conn: conn, user: user, domain: domain} do
      other = domain_fixture(user)

      to_address(domain, "anyone@#{domain.name}", "On this domain")
      to_address(other, "anyone@#{other.name}", "On the other domain")

      body = conn |> get("/messages?mailbox=domain:#{domain.id}") |> html_response(200)

      assert body =~ "On this domain"
      refute body =~ "On the other domain"
    end

    test "the owner sees every mailbox at once by default", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      other = domain_fixture(user)

      to_address(domain, "sales@#{domain.name}", "One domain")
      to_address(other, "sales@#{other.name}", "Another domain")

      body = conn |> get("/messages") |> html_response(200)

      assert body =~ "One domain"
      assert body =~ "Another domain"
    end

    test "removing a mailbox leaves its mail where it was", %{conn: conn, domain: domain} do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      [mailbox] = EmailProvider.Domains.list_mailboxes(domain)
      to_address(domain, "sales@#{domain.name}", "Still here")

      post(conn, "/domains/#{domain.name}/mailboxes/#{mailbox.id}/remove")

      assert EmailProvider.Domains.list_mailboxes(domain) == []
      assert conn |> get("/messages") |> html_response(200) =~ "Still here"

      assert conn |> get("/messages?mailbox=unclaimed:#{domain.id}") |> html_response(200) =~
               "Still here"
    end

    test "another account's mailbox is not readable", %{conn: conn, domain: domain} do
      stranger = user_fixture()
      stranger_domain = domain_fixture(stranger)

      {:ok, theirs} =
        EmailProvider.Domains.create_mailbox(stranger_domain, %{"local_part" => "sales"})

      to_address(stranger_domain, "sales@#{stranger_domain.name}", "Not yours")
      to_address(domain, "sales@#{domain.name}", "Yours")

      # Falls back to everything this account can see, which is its own mail.
      body = conn |> get("/messages?mailbox=#{theirs.id}") |> html_response(200)

      refute body =~ "Not yours"
      assert body =~ "Yours"
    end

    test "another account's mailbox cannot be removed", %{conn: conn, domain: domain} do
      stranger = user_fixture()
      stranger_domain = domain_fixture(stranger)

      {:ok, theirs} =
        EmailProvider.Domains.create_mailbox(stranger_domain, %{"local_part" => "sales"})

      post(conn, "/domains/#{domain.name}/mailboxes/#{theirs.id}/remove")

      assert EmailProvider.Domains.list_mailboxes(stranger_domain) != []
    end

    test "a mailbox id that is not a uuid is not an error", %{conn: conn} do
      assert conn |> get("/messages?mailbox=nonsense") |> html_response(200) =~ "Messages"
    end

    test "searching inside a mailbox searches only that mailbox", %{conn: conn, domain: domain} do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      [mailbox] = EmailProvider.Domains.list_mailboxes(domain)

      to_address(domain, "sales@#{domain.name}", "Invoice for sales")
      to_address(domain, "support@#{domain.name}", "Invoice for support")

      body = conn |> get("/messages?mailbox=#{mailbox.id}&q=invoice") |> html_response(200)

      assert body =~ "Invoice for sales"
      refute body =~ "Invoice for support"
    end

    test "the mailbox survives a change of box and of page", %{conn: conn, domain: domain} do
      post(conn, "/domains/#{domain.name}/mailboxes", %{"local_part" => "sales"})
      [mailbox] = EmailProvider.Domains.list_mailboxes(domain)

      body = conn |> get("/messages?mailbox=#{mailbox.id}") |> html_response(200)

      assert body =~ "mailbox=#{mailbox.id}"
      assert body =~ "box=sent&amp;mailbox=#{mailbox.id}"
    end
  end

  describe "opens and clicks by day and by subject" do
    setup do
      user = account()
      %{user: user, domain: domain_fixture(user), conn: build_conn() |> sign_in(user)}
    end

    # Rows inserted rather than sent, for two reasons: this block needs mail
    # delivered on particular days, which `send_message` cannot do because it
    # stamps today, and thirty trips through screening to set up one assertion
    # is what made this file slow the last time.
    defp delivered(user, domain, opts \\ []) do
      now = DateTime.utc_now()
      id = Ecto.UUID.generate()

      EmailProvider.Repo.insert_all(EmailProvider.Mail.Message, [
        %{
          id: id,
          user_id: user.id,
          domain_id: domain.id,
          direction: "outbound",
          storage_key: Ecto.UUID.generate(),
          sender: "me@#{domain.name}",
          recipients: ["someone@elsewhere.test"],
          cc: [],
          subject: Keyword.get(opts, :subject, "Hello"),
          body_text: "Body.",
          status: "sent",
          folder: "sent",
          test_mode: Keyword.get(opts, :test_mode, false),
          # Mail that carried the instrument, which is what the rates divide
          # by. `tracked: false` is the message sent before this domain
          # tracked anything: deliverable, but never openable.
          tracking_opens: Keyword.get(opts, :tracked, true),
          tracking_clicks: Keyword.get(opts, :tracked, true),
          delivered_at: Keyword.get(opts, :delivered_at, now),
          # The same instant as delivery rather than now: a message cannot
          # have been accepted a month after it arrived, and a table that
          # groups on when mail was sent reads this column.
          inserted_at: Keyword.get(opts, :delivered_at, now),
          updated_at: now
        }
      ])

      id
    end

    defp hit(message_id, domain, type, automated) do
      now = DateTime.utc_now()

      EmailProvider.Repo.insert_all(EmailProvider.Mail.Event, [
        %{
          id: Ecto.UUID.generate(),
          message_id: message_id,
          domain_id: domain.id,
          type: type,
          payload: %{"automated" => automated},
          occurred_at: now,
          tags: [],
          inserted_at: now,
          updated_at: now
        }
      ])
    end

    defp days_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 24 * 3600, :second)

    test "a day counts the mail delivered on it, whenever it was opened", %{
      user: user,
      domain: domain
    } do
      # Four delivered yesterday, one of them opened. The open was recorded
      # today, and belongs to yesterday's row all the same: the alternative
      # divides today's opens by today's sends, which is a ratio of two
      # unrelated numbers.
      [first | _] = for _ <- 1..4, do: delivered(user, domain, delivered_at: days_ago(1))
      hit(first, domain, "opened", false)

      delivered(user, domain)

      [today, yesterday] = EmailProvider.Mail.engagement_by_day(domain)

      assert today.day == Date.utc_today()
      assert today.delivered == 1
      assert today.read_open_rate == nil || today.read_open_rate == 0.0

      assert yesterday.day == Date.add(Date.utc_today(), -1)
      assert yesterday.delivered == 4
      assert yesterday.read_opened == 1
      assert yesterday.read_open_rate == 25.0
    end

    test "a day with nothing delivered is left out", %{user: user, domain: domain} do
      delivered(user, domain, delivered_at: days_ago(3))

      assert [row] = EmailProvider.Mail.engagement_by_day(domain)
      assert row.day == Date.add(Date.utc_today(), -3)
    end

    test "machines are counted apart from readers, day by day", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      gateway = delivered(user, domain)
      reader = delivered(user, domain)

      hit(gateway, domain, "opened", true)
      hit(reader, domain, "opened", false)
      hit(reader, domain, "clicked", false)

      assert [row] = EmailProvider.Mail.engagement_by_day(domain)

      assert row.delivered == 2
      assert row.opened == 2
      assert row.read_opened == 1
      assert row.open_rate == 100.0
      assert row.read_open_rate == 50.0
      assert row.read_click_rate == 50.0

      # The row leads with every fetch, which is the figure other providers
      # publish, and carries the reader share beside it. A machine's open is
      # counted, not discarded.
      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "100.0%"
      assert body =~ "· 1 read"
    end

    test "the chosen period bounds the rows", %{user: user, domain: domain} do
      delivered(user, domain, delivered_at: days_ago(40))
      delivered(user, domain)

      assert [_today] = EmailProvider.Mail.engagement_by_day(domain, days: 7)
      assert [_today] = EmailProvider.Mail.engagement_by_day(domain, days: 30)
      assert [_today, _older] = EmailProvider.Mail.engagement_by_day(domain, days: 90)
      assert [_today, _older] = EmailProvider.Mail.engagement_by_day(domain, days: :all)
    end

    test "test-mode sends are left out of both sides", %{user: user, domain: domain} do
      delivered(user, domain, test_mode: true)

      assert EmailProvider.Mail.engagement_by_day(domain) == []
    end

    test "subjects group, busiest first", %{user: user, domain: domain} do
      [first | _] = for _ <- 1..3, do: delivered(user, domain, subject: "Quarterly update")
      once = delivered(user, domain, subject: "One-off")

      hit(first, domain, "opened", false)
      hit(once, domain, "opened", false)
      hit(once, domain, "clicked", false)

      assert [quarterly, one_off] = EmailProvider.Mail.engagement_by_subject(domain)

      assert quarterly.subject == "Quarterly update"
      assert quarterly.delivered == 3
      assert quarterly.read_open_rate == 33.3

      assert one_off.subject == "One-off"
      assert one_off.delivered == 1
      assert one_off.read_open_rate == 100.0
      assert one_off.read_click_rate == 100.0
    end

    test "a subject appears once however many days it was sent over", %{
      user: user,
      domain: domain
    } do
      delivered(user, domain, subject: "Same line", delivered_at: days_ago(1))
      delivered(user, domain, subject: "Same line")

      assert [row] = EmailProvider.Mail.engagement_by_subject(domain)
      assert row.delivered == 2
    end

    test "the page shows both tables, and links a subject to its mail", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      delivered(user, domain, subject: "Quarterly update")

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "Day by day, and by subject"
      assert body =~ "By day"
      assert body =~ "By subject"
      assert body =~ to_string(Date.utc_today())
      assert body =~ "Quarterly update"
      assert body =~ "/messages?box=sent&amp;q=Quarterly+update"
    end

    test "the period in the URL is the period shown", %{conn: conn, user: user, domain: domain} do
      delivered(user, domain, subject: "Last month", delivered_at: days_ago(40))

      month = conn |> get("/domains/#{domain.name}") |> html_response(200)
      refute month =~ "Last month"

      quarter = conn |> get("/domains/#{domain.name}?days=90") |> html_response(200)
      assert quarter =~ "Last month"
      assert quarter =~ ~s(value="90" selected)
    end

    test "a period the page does not offer falls back to the month", %{
      conn: conn,
      domain: domain
    } do
      body = conn |> get("/domains/#{domain.name}?days=banana") |> html_response(200)

      assert body =~ ~s(value="30" selected)
    end

    test "a domain that has delivered nothing says so rather than showing an empty table", %{
      conn: conn,
      domain: domain
    } do
      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "No mail delivered in this period."
    end

    test "mail that carried no pixel is left out of the denominator", %{
      user: user,
      domain: domain
    } do
      # Delivered before this domain tracked anything, so there was no pixel
      # in it and no open was ever possible. Counting it is dividing by an
      # impossibility, and it is what made a real campaign read 2.7%.
      for _ <- 1..3, do: delivered(user, domain, tracked: false)
      opened = delivered(user, domain)
      hit(opened, domain, "opened", false)

      engagement = EmailProvider.Mail.engagement(domain)

      assert engagement.delivered == 4
      assert engagement.opens_measured == 1
      assert engagement.read_opened == 1
      assert engagement.read_open_rate == 100.0

      assert [row] = EmailProvider.Mail.engagement_by_day(domain)
      assert row.delivered == 4
      assert row.opens_measured == 1
      assert row.read_open_rate == 100.0
    end

    test "the page shows what could be measured beside what was sent", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      for _ <- 1..3, do: delivered(user, domain, tracked: false)
      delivered(user, domain)

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "1 carried a pixel"
      assert body =~ "1 of 4"
    end

    test "a domain whose mail all went out untracked has no rate, not nought", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      delivered(user, domain, tracked: false)

      engagement = EmailProvider.Mail.engagement(domain)

      assert engagement.delivered == 1
      assert engagement.opens_measured == 0
      assert engagement.read_open_rate == nil

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "—"
      refute body =~ "0.0%"
    end

    test "clicks divide by the mail whose links were rewritten", %{user: user, domain: domain} do
      delivered(user, domain, tracked: false)
      clicked = delivered(user, domain)
      hit(clicked, domain, "clicked", false)

      engagement = EmailProvider.Mail.engagement(domain)

      assert engagement.clicks_measured == 1
      assert engagement.read_click_rate == 100.0
    end

    test "mail with no subject is one row, named as such", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      delivered(user, domain, subject: nil)

      assert [row] = EmailProvider.Mail.engagement_by_subject(domain)
      assert row.subject == nil

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)
      assert body =~ "No subject"
    end
  end

  describe "sends by day and subject" do
    setup do
      user = account()
      %{user: user, domain: domain_fixture(user), conn: build_conn() |> sign_in(user)}
    end

    # `delivered/2` above cannot serve here: it stamps `inserted_at` with now
    # and never sets `sent_at` or a status, and this block turns on all three.
    # Mail that failed is the whole point of the table being tested.
    defp outbound(user, domain, opts \\ []) do
      now = DateTime.utc_now()
      id = Ecto.UUID.generate()
      sent_at = Keyword.get(opts, :sent_at, now)

      EmailProvider.Repo.insert_all(EmailProvider.Mail.Message, [
        %{
          id: id,
          user_id: user.id,
          domain_id: domain.id,
          direction: "outbound",
          storage_key: Ecto.UUID.generate(),
          sender: "me@#{domain.name}",
          recipients: ["someone@elsewhere.test"],
          cc: [],
          subject: Keyword.get(opts, :subject, "Hello"),
          body_text: "Body.",
          status: Keyword.get(opts, :status, "delivered"),
          folder: "sent",
          test_mode: Keyword.get(opts, :test_mode, false),
          tracking_opens: Keyword.get(opts, :tracked, true),
          tracking_clicks: Keyword.get(opts, :tracked, true),
          sent_at: sent_at,
          delivered_at: Keyword.get(opts, :delivered_at, sent_at),
          inserted_at: now,
          updated_at: now
        }
      ])

      id
    end

    test "one row for each day a subject line went out", %{user: user, domain: domain} do
      for _ <- 1..2, do: outbound(user, domain, subject: "Spring sale", sent_at: days_ago(1))
      outbound(user, domain, subject: "Spring sale")
      outbound(user, domain, subject: "A second line")

      rows = EmailProvider.Mail.sends_by_day_and_subject(domain)

      # Newest day first; within a day the busiest line first, and ties
      # settled alphabetically so the order never wobbles between requests.
      assert [first, second, third] = rows
      assert {first.day, first.subject, first.sent} == {Date.utc_today(), "A second line", 1}
      assert {second.day, second.subject, second.sent} == {Date.utc_today(), "Spring sale", 1}
      assert third.day == Date.add(Date.utc_today(), -1)
      assert {third.subject, third.sent} == {"Spring sale", 2}
    end

    test "a send that never arrived is on the row, which no other table can show", %{
      user: user,
      domain: domain
    } do
      for _ <- 1..3, do: outbound(user, domain, subject: "Spring sale")
      outbound(user, domain, subject: "Spring sale", status: "failed", delivered_at: nil)

      assert [row] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert row.sent == 4
      assert row.delivered == 3
      assert row.failed == 1
      assert row.rejected == 0
      assert row.in_flight == 0
      assert row.delivery_rate == 75.0

      # The point of the new table: a bounce has no delivery date, so the
      # table grouped on delivery dates cannot count it at all.
      assert [day] = EmailProvider.Mail.engagement_by_day(domain)
      assert day.delivered == 3
    end

    test "refused and in-flight mail are counted apart from failures", %{
      user: user,
      domain: domain
    } do
      outbound(user, domain)
      # Screening refused this one before it was ever queued, so it has no
      # send time at all and falls back to the day it was accepted.
      outbound(user, domain, status: "rejected", sent_at: nil, delivered_at: nil)
      outbound(user, domain, status: "queued", delivered_at: nil)

      assert [row] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert row.day == Date.utc_today()
      assert row.sent == 3
      assert row.delivered == 1
      assert row.failed == 0
      assert row.rejected == 1
      assert row.in_flight == 1
    end

    test "mail is filed under the day it was sent, not the day it landed", %{
      user: user,
      domain: domain
    } do
      outbound(user, domain, sent_at: days_ago(1), delivered_at: DateTime.utc_now())

      assert [row] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert row.day == Date.add(Date.utc_today(), -1)
      assert row.delivered == 1

      # The same message, filed under today by the delivered cohort. The two
      # tables are not meant to reconcile row for row.
      assert [day] = EmailProvider.Mail.engagement_by_day(domain)
      assert day.day == Date.utc_today()
    end

    test "test-mode mail is left out", %{user: user, domain: domain} do
      outbound(user, domain, subject: "Spring sale")
      outbound(user, domain, subject: "Spring sale", test_mode: true)

      assert [row] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert row.sent == 1
    end

    test "opens divide by the delivered mail that carried a pixel", %{user: user, domain: domain} do
      [first, _second] = for _ <- 1..2, do: outbound(user, domain, subject: "Spring sale")
      outbound(user, domain, subject: "Spring sale", tracked: false)
      outbound(user, domain, subject: "Spring sale", status: "failed", delivered_at: nil)
      hit(first, domain, "opened", false)

      assert [row] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert row.sent == 4
      assert row.delivered == 3
      # Neither the bounce nor the untracked message could ever record an
      # open, and neither is in the denominator.
      assert row.opens_measured == 2
      assert row.opened == 1
      assert row.read_opened == 1
      assert row.open_rate == 50.0
    end

    test "a machine's open is counted in the total and not in the reader share", %{
      user: user,
      domain: domain
    } do
      first = outbound(user, domain, subject: "Spring sale")
      second = outbound(user, domain, subject: "Spring sale")
      hit(first, domain, "opened", true)
      hit(second, domain, "opened", false)

      assert [row] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert row.opened == 2
      assert row.read_opened == 1
      assert row.open_rate == 100.0
      assert row.read_open_rate == 50.0
    end

    test "the window bounds on the day of sending", %{user: user, domain: domain} do
      outbound(user, domain, subject: "Old line", sent_at: days_ago(40))
      outbound(user, domain, subject: "New line")

      assert [%{subject: "New line"}] = EmailProvider.Mail.sends_by_day_and_subject(domain)
      assert length(EmailProvider.Mail.sends_by_day_and_subject(domain, days: :all)) == 2
    end

    test "the newest rows, capped", %{user: user, domain: domain} do
      for n <- 0..3, do: outbound(user, domain, subject: "Line #{n}", sent_at: days_ago(n))

      rows = EmailProvider.Mail.sends_by_day_and_subject(domain, limit: 2)

      assert Enum.map(rows, & &1.subject) == ["Line 0", "Line 1"]
    end

    test "the page shows the table", %{user: user, domain: domain, conn: conn} do
      for _ <- 1..3, do: outbound(user, domain, subject: "Spring sale")
      outbound(user, domain, subject: "Spring sale", status: "failed", delivered_at: nil)

      body = conn |> get("/domains/#{domain.name}") |> html_response(200)

      assert body =~ "By day and subject"
      assert body =~ "Spring sale"
      assert body =~ "1 failed"
      assert body =~ "75.0%"
    end

    test "a domain that has sent nothing says so", %{domain: domain, conn: conn} do
      body = conn |> get("/domains/#{domain.name}") |> html_response(200)
      assert body =~ "Nothing sent in this period."
    end
  end
end
