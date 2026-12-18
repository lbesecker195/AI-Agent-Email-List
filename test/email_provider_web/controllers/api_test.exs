defmodule EmailProviderWeb.ApiTest do
  use EmailProviderWeb.ConnCase, async: true

  import EmailProvider.Fixtures

  alias EmailProvider.Suppressions

  setup %{conn: conn} do
    user = user_fixture()
    {_key, plaintext} = api_key_fixture(user, label: "test")
    domain = domain_fixture(user)

    authed =
      conn
      |> put_req_header("authorization", "Basic " <> Base.encode64("api:" <> plaintext))
      |> put_req_header("content-type", "application/x-www-form-urlencoded")

    %{conn: authed, raw_conn: conn, user: user, domain: domain, api_key: plaintext}
  end

  describe "authentication" do
    test "rejects a request with no credentials", %{raw_conn: conn, domain: domain} do
      conn = post(conn, "/v3/#{domain.name}/messages", %{})
      assert json_response(conn, 401)["message"] == "invalid credentials"
    end

    test "rejects a wrong key", %{raw_conn: conn, domain: domain} do
      conn =
        conn
        |> put_req_header("authorization", "Basic " <> Base.encode64("api:ep_live_wrong"))
        |> post("/v3/#{domain.name}/messages", %{})

      assert json_response(conn, 401)
    end

    test "accepts a bearer token too", %{raw_conn: conn, domain: domain, api_key: key} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> key)
        |> get("/v3/#{domain.name}/limits")

      assert json_response(conn, 200)["limits"]["daily_limit"] == 10
    end

    test "a revoked key stops working", %{raw_conn: conn, user: user, domain: domain} do
      {key, plaintext} = api_key_fixture(user)
      {:ok, _} = EmailProvider.Accounts.revoke_api_key(key)

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> get("/v3/#{domain.name}/limits")

      assert json_response(conn, 401)
    end

    test "another account's domain is a 404, not a 403", %{raw_conn: conn} do
      other_domain = domain_fixture(user_fixture())
      {_key, plaintext} = api_key_fixture(user_fixture())

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> get("/v3/#{other_domain.name}/limits")

      assert json_response(conn, 404)["message"] == "domain not found"
    end

    test "a key without the send scope cannot send", %{raw_conn: conn, user: user, domain: domain} do
      {_key, plaintext} = api_key_fixture(user, scopes: ["domains:read"])

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> post("/v3/#{domain.name}/messages", send_params(domain))

      assert json_response(conn, 403)["message"] =~ "not authorized"
    end
  end

  describe "POST /v3/:domain/messages" do
    test "queues a message", %{conn: conn, domain: domain} do
      conn = post(conn, "/v3/#{domain.name}/messages", send_params(domain))
      body = json_response(conn, 200)

      assert body["message"] == "Queued. Thank you."
      assert body["id"] =~ "@#{domain.name}>"
      assert [accepted] = body["accepted"]
      assert accepted["to"] == ["recipient@elsewhere.test"]
    end

    test "reports a missing field", %{conn: conn, domain: domain} do
      conn =
        post(conn, "/v3/#{domain.name}/messages", %{"to" => "a@elsewhere.test", "text" => "hi"})

      assert json_response(conn, 400)["message"] =~ "'from' parameter is missing"
    end

    test "429 with a retry hint once the warmup cap is spent", %{conn: conn, domain: domain} do
      for n <- 1..10 do
        post(
          conn,
          "/v3/#{domain.name}/messages",
          send_params(domain, %{"to" => "r#{n}@elsewhere.test"})
        )
      end

      conn = post(conn, "/v3/#{domain.name}/messages", send_params(domain))
      body = json_response(conn, 429)

      assert body["error"] == "rate_limited"
      assert body["daily_limit"] == 10
      assert body["retry_after_seconds"] > 0
      assert body["graduates_when"] =~ "5 separate days"
    end

    test "403 when the domain is not verified", %{conn: conn, user: user} do
      domain = domain_fixture(user, %{verified: false})

      conn = post(conn, "/v3/#{domain.name}/messages", send_params(domain))
      body = json_response(conn, 403)

      assert body["error"] == "domain_not_verified"
      assert length(body["required_records"]) == 2
    end

    test "accepts raw MIME", %{conn: conn, domain: domain} do
      raw =
        """
        From: sender@#{domain.name}\r
        To: recipient@elsewhere.test\r
        Subject: Raw one\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Sent as MIME.\r
        """

      conn = post(conn, "/v3/#{domain.name}/messages.mime", %{"message" => raw})
      body = json_response(conn, 200)

      assert [accepted] = body["accepted"]
      assert accepted["subject"] == "Raw one"
    end

    test "a pre-built message keeps its attachments and inline pictures", %{
      conn: conn,
      domain: domain
    } do
      # Parsing raw MIME down to a subject and two bodies, then building a
      # fresh message from those, dropped every attachment and every inline
      # image while still answering 200. What goes on the wire has to be the
      # bytes the caller handed us.
      raw =
        """
        From: sender@#{domain.name}\r
        To: recipient@elsewhere.test\r
        Subject: With a file\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="outer"\r
        \r
        --outer\r
        Content-Type: multipart/related; boundary="inner"\r
        \r
        --inner\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Look</p><img src="cid:pic@#{domain.name}">\r
        --inner\r
        Content-Type: image/png\r
        Content-Transfer-Encoding: base64\r
        Content-ID: <pic@#{domain.name}>\r
        Content-Disposition: inline\r
        \r
        iVBORw0KGgo=\r
        --inner--\r
        --outer\r
        Content-Type: application/pdf\r
        Content-Transfer-Encoding: base64\r
        Content-Disposition: attachment; filename="brief.pdf"\r
        \r
        JVBERi0xLjQK\r
        --outer--\r
        """

      conn = post(conn, "/v3/#{domain.name}/messages.mime", %{"message" => raw})
      assert [accepted] = json_response(conn, 200)["accepted"]

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.get_by!(rfc_message_id: accepted["id"])

      # Stored verbatim, so the renderer can put the original on the wire.
      assert message.mime_raw =~ "brief.pdf"
      assert message.mime_raw =~ "Content-ID: <pic@#{domain.name}>"

      on_the_wire = EmailProvider.Delivery.Mime.render(message)
      assert on_the_wire =~ "filename=\"brief.pdf\""
      assert on_the_wire =~ "JVBERi0xLjQK"
      assert on_the_wire =~ "iVBORw0KGgo="
      assert on_the_wire =~ "multipart/related"

      # The parsed body is still kept, because the console reads it.
      assert message.body_html =~ "Look"
    end

    test "a message sent field by field is still built by the service", %{
      conn: conn,
      domain: domain
    } do
      conn =
        post(conn, "/v3/#{domain.name}/messages", %{
          "from" => "sender@#{domain.name}",
          "to" => "recipient@elsewhere.test",
          "subject" => "Built here",
          "html" => "<p>hi</p>"
        })

      assert [accepted] = json_response(conn, 200)["accepted"]

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.get_by!(rfc_message_id: accepted["id"])
        |> EmailProvider.Repo.preload(:attachments)

      assert is_nil(message.mime_raw)
      # Built by the renderer, so the body is base64 as it always was.
      assert EmailProvider.Delivery.Mime.render(message) =~ Base.encode64("<p>hi</p>")
    end
  end

  describe "a pre-built document cannot lie about who sent it" do
    test "a From the account does not own is refused, whatever the form field says", %{
      conn: conn,
      domain: domain
    } do
      raw = """
      From: Treasury <alerts@irs.gov>\r
      To: victim@elsewhere.test\r
      Subject: Your refund\r
      Content-Type: text/plain; charset=utf-8\r
      \r
      Click here.\r
      """

      conn =
        post(conn, "/v3/#{domain.name}/messages.mime", %{
          # A legitimate address on a domain this account owns, next to a
          # document that says something else entirely. The bytes go out as
          # given, so the document is what has to be checked.
          "from" => "billing@#{domain.name}",
          "to" => "victim@elsewhere.test",
          "message" => raw
        })

      assert json_response(conn, 403)["message"] =~ "must be an address at"
      assert EmailProvider.Repo.aggregate(EmailProvider.Mail.Message, :count) == 0
    end

    test "a document with no From at all is refused", %{conn: conn, domain: domain} do
      raw = "To: someone@elsewhere.test\r\nSubject: Anonymous\r\n\r\nNo sender.\r\n"

      conn = post(conn, "/v3/#{domain.name}/messages.mime", %{"message" => raw})

      assert json_response(conn, 400)["message"] =~ "From header"
    end

    test "the document's own From is used when it belongs to the account", %{
      conn: conn,
      domain: domain
    } do
      raw = """
      From: Billing <billing@#{domain.name}>\r
      To: customer@elsewhere.test\r
      Subject: Invoice\r
      Content-Type: text/plain; charset=utf-8\r
      \r
      Your invoice.\r
      """

      conn = post(conn, "/v3/#{domain.name}/messages.mime", %{"message" => raw})

      assert [accepted] = json_response(conn, 200)["accepted"]
      assert accepted["from"] =~ "billing@#{domain.name}"
    end
  end

  describe "sending with files attached" do
    # Mailgun clients post files as multipart uploads, so the test has to as
    # well: a map of strings would exercise a path real callers never take.
    defp upload(name, content_type, data) do
      path = Path.join(System.tmp_dir!(), "#{System.unique_integer([:positive])}-#{name}")
      File.write!(path, data)
      on_exit(fn -> File.rm(path) end)
      %Plug.Upload{path: path, filename: name, content_type: content_type}
    end

    test "an attachment reaches the wire", %{conn: conn, domain: domain} do
      conn =
        post(conn, "/v3/#{domain.name}/messages", %{
          "from" => "billing@#{domain.name}",
          "to" => "customer@example.com",
          "subject" => "Invoice",
          "text" => "Attached.",
          "attachment" => upload("invoice.pdf", "application/pdf", "%PDF-1.4 fake")
        })

      assert [accepted] = json_response(conn, 200)["accepted"]

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.get_by!(rfc_message_id: accepted["id"])
        |> EmailProvider.Repo.preload(:attachments)

      assert [stored] = message.attachments
      assert stored.filename == "invoice.pdf"
      assert stored.content_type == "application/pdf"
      assert stored.disposition == "attachment"
      assert stored.data == "%PDF-1.4 fake"

      wire = EmailProvider.Delivery.Mime.render(message)
      assert wire =~ "multipart/mixed"
      assert wire =~ ~s(filename="invoice.pdf")
      assert wire =~ Base.encode64("%PDF-1.4 fake")
    end

    test "several files and an inline picture all arrive", %{conn: conn, domain: domain} do
      conn =
        post(conn, "/v3/#{domain.name}/messages", %{
          "from" => "billing@#{domain.name}",
          "to" => "customer@example.com",
          "subject" => "Invoice",
          "html" => ~s(<p>See <img src="cid:logo.png"></p>),
          "attachment" => [
            upload("invoice.pdf", "application/pdf", "one"),
            upload("terms.txt", "text/plain", "two")
          ],
          "inline" => upload("logo.png", "image/png", "three")
        })

      assert [accepted] = json_response(conn, 200)["accepted"]

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.get_by!(rfc_message_id: accepted["id"])
        |> EmailProvider.Repo.preload(:attachments)

      assert length(message.attachments) == 3
      inline = Enum.find(message.attachments, &(&1.disposition == "inline"))
      assert inline.filename == "logo.png"
      # Mailgun's rule: an inline part is referenced as cid: its filename.
      assert inline.content_id == "logo.png"

      wire = EmailProvider.Delivery.Mime.render(message)
      assert wire =~ "Content-ID: <logo.png>"
      assert wire =~ ~s(filename="terms.txt")
    end

    # The test above hands `post/3` a map, and a map of uploads never reaches
    # Plug's multipart parser: it lands in `conn.params` as written. So a list
    # under "attachment" asserts on what the parser *would* have built, and
    # stays green whether or not it builds it. For sixteen inline pictures it
    # did not: a repeated field name overwrites, so the sixteenth arrived and
    # the rest were gone, with a 200 and no warning. This one posts bytes.
    defp wire_part(boundary, {name, nil, _content_type, data}) do
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="#{name}"\r\n\r\n) <> data <> "\r\n"
    end

    defp wire_part(boundary, {name, filename, content_type, data}) do
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="#{name}"; filename="#{filename}"\r\n) <>
        "Content-Type: #{content_type}\r\n\r\n" <> data <> "\r\n"
    end

    defp wire_body(boundary, parts) do
      Enum.map_join(parts, &wire_part(boundary, &1)) <> "--#{boundary}--\r\n"
    end

    test "a repeated field carries every file, not only the last", %{
      conn: conn,
      domain: domain
    } do
      boundary = "--test#{System.unique_integer([:positive])}"

      body =
        wire_body(boundary, [
          {"from", nil, nil, "briefing@#{domain.name}"},
          {"to", nil, nil, "reader@example.com"},
          {"subject", nil, nil, "Three pictures"},
          {"html", nil, nil,
           ~s(<img src="cid:one.png"><img src="cid:two.png"><img src="cid:three.png">)},
          {"inline", "one.png", "image/png", "first"},
          {"inline", "two.png", "image/png", "second"},
          {"inline", "three.png", "image/png", "third"},
          {"attachment", "a.txt", "text/plain", "alpha"},
          {"attachment", "b.txt", "text/plain", "beta"}
        ])

      conn =
        conn
        |> put_req_header("content-type", "multipart/form-data; boundary=#{boundary}")
        |> post("/v3/#{domain.name}/messages", body)

      assert [accepted] = json_response(conn, 200)["accepted"]

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.get_by!(rfc_message_id: accepted["id"])
        |> EmailProvider.Repo.preload(:attachments)

      assert message.attachments |> Enum.sort_by(& &1.position) |> Enum.map(& &1.filename) ==
               ["a.txt", "b.txt", "one.png", "two.png", "three.png"]

      wire = EmailProvider.Delivery.Mime.render(message)

      for cid <- ~w(one.png two.png three.png) do
        assert wire =~ "Content-ID: <#{cid}>"
      end

      assert wire =~ ~s(filename="b.txt")
    end

    test "a send too large to carry is refused, not quietly trimmed", %{
      conn: conn,
      domain: domain
    } do
      big = :binary.copy("x", 19_000_000)

      conn =
        post(conn, "/v3/#{domain.name}/messages", %{
          "from" => "billing@#{domain.name}",
          "to" => "customer@example.com",
          "subject" => "Too big",
          "text" => "Attached.",
          "attachment" => upload("huge.bin", "application/octet-stream", big)
        })

      body = json_response(conn, 400)
      assert body["message"] =~ "over the 25 MB a message may carry"
      assert EmailProvider.Repo.aggregate(EmailProvider.Mail.Message, :count) == 0
    end

    test "tracking still applies to a message that carries files", %{
      conn: conn,
      domain: domain
    } do
      conn =
        post(conn, "/v3/#{domain.name}/messages", %{
          "from" => "billing@#{domain.name}",
          "to" => "customer@example.com",
          "subject" => "Invoice",
          "html" => ~s(<p><a href="https://example.com/pay">Pay</a></p>),
          "o:tracking" => "yes",
          "attachment" => upload("invoice.pdf", "application/pdf", "%PDF")
        })

      assert [accepted] = json_response(conn, 200)["accepted"]

      message =
        EmailProvider.Mail.Message
        |> EmailProvider.Repo.get_by!(rfc_message_id: accepted["id"])
        |> EmailProvider.Repo.preload(:attachments)

      wire = EmailProvider.Delivery.Mime.render(message)
      # Wrapping the body in a multipart must not cost the rewrite: the link
      # goes out pointing at this service, and the file is there too.
      refute wire =~ Base.encode64(~s(<p><a href="https://example.com/pay">Pay</a></p>))
      assert wire =~ "multipart/mixed"
      assert wire =~ Base.encode64("%PDF")
    end
  end

  describe "domains" do
    test "lists them", %{conn: conn, domain: domain} do
      body = conn |> get("/v3/domains") |> json_response(200)

      assert body["total_count"] == 1
      assert [listed] = body["items"]
      assert listed["name"] == domain.name
    end

    test "creating one returns the DNS records to publish and the SMTP password once", %{
      conn: conn
    } do
      conn = post(conn, "/v3/domains", %{"name" => "new.example.test"})
      body = json_response(conn, 201)

      assert body["smtp_password"]
      records = body["domain"]["sending_dns_records"]

      spf = Enum.find(records, &(&1["record_type"] == "TXT" and &1["name"] == "new.example.test"))
      assert spf["value"] =~ "v=spf1"

      dkim = Enum.find(records, &String.contains?(&1["name"], "_domainkey"))
      assert dkim["value"] =~ "v=DKIM1; k=rsa; p="
    end

    test "never exposes the private key", %{conn: conn, domain: domain} do
      raw = conn |> get("/v3/domains/#{domain.name}") |> response(200)

      refute raw =~ "PRIVATE KEY"
      refute raw =~ "dkim_private"
    end

    test "a new domain starts unverified and cannot send", %{conn: conn} do
      body = conn |> post("/v3/domains", %{"name" => "fresh.example.test"}) |> json_response(201)
      assert body["domain"]["state"] == "unverified"
    end

    test "rejects a malformed name", %{conn: conn} do
      conn = post(conn, "/v3/domains", %{"name" => "not a domain"})
      assert json_response(conn, 400)["errors"]["name"]
    end
  end

  describe "events, stats and limits" do
    test "events show the accepted message", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain, %{"o:tag" => "welcome"}))

      body = conn |> get("/v3/#{domain.name}/events") |> json_response(200)

      assert [event] = body["items"]
      assert event["event"] == "accepted"
      assert event["tags"] == ["welcome"]
    end

    test "events can be filtered by tag", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain, %{"o:tag" => "alpha"}))
      post(conn, "/v3/#{domain.name}/messages", send_params(domain, %{"o:tag" => "beta"}))

      body = conn |> get("/v3/#{domain.name}/events?tag=alpha") |> json_response(200)

      assert [event] = body["items"]
      assert event["tags"] == ["alpha"]
    end

    test "totals count by event type", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      body = conn |> get("/v3/#{domain.name}/stats/total") |> json_response(200)
      assert body["totals"]["accepted"] == 1
    end

    test "tags report how many messages carry each", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain, %{"o:tag" => "welcome"}))

      body = conn |> get("/v3/#{domain.name}/tags") |> json_response(200)
      assert [%{"tag" => "welcome", "messages" => 1}] = body["items"]
    end

    test "limits describe the warmup position", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      limits = conn |> get("/v3/#{domain.name}/limits") |> json_response(200) |> Map.get("limits")

      assert limits["stage"] == 1
      assert limits["stage_count"] == 5
      assert limits["sent_today"] == 1
      assert limits["remaining_today"] == 9
    end
  end

  describe "suppression lists" do
    test "a bounce can be added, listed and removed", %{conn: conn, domain: domain} do
      conn
      |> post("/v3/#{domain.name}/bounces", %{"address" => "bad@elsewhere.test", "code" => "550"})
      |> json_response(200)

      body = conn |> get("/v3/#{domain.name}/bounces") |> json_response(200)
      assert [%{"address" => "bad@elsewhere.test", "code" => "550"}] = body["items"]

      conn |> delete("/v3/#{domain.name}/bounces/bad@elsewhere.test") |> json_response(200)

      assert conn |> get("/v3/#{domain.name}/bounces") |> json_response(200) |> Map.get("items") ==
               []
    end

    test "the three lists are kept apart", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/unsubscribes", %{"address" => "gone@elsewhere.test"})

      assert conn |> get("/v3/#{domain.name}/bounces") |> json_response(200) |> Map.get("items") ==
               []

      assert [_one] =
               conn
               |> get("/v3/#{domain.name}/unsubscribes")
               |> json_response(200)
               |> Map.get("items")
    end

    test "a suppressed recipient is dropped from a send", %{conn: conn, domain: domain} do
      {:ok, _} = Suppressions.add(domain, "complaint", "angry@elsewhere.test")

      params = send_params(domain, %{"to" => "angry@elsewhere.test,fine@elsewhere.test"})
      body = conn |> post("/v3/#{domain.name}/messages", params) |> json_response(200)

      assert [accepted] = body["accepted"]
      assert accepted["to"] == ["fine@elsewhere.test"]
    end
  end

  describe "templates" do
    test "stored and used in a send", %{conn: conn, domain: domain} do
      conn
      |> post("/v3/#{domain.name}/templates", %{
        "name" => "receipt",
        "template" => "<p>Thanks, {{name}}.</p>",
        "subject" => "Your receipt"
      })
      |> json_response(201)

      params =
        domain
        |> send_params()
        |> Map.drop(["text"])
        |> Map.merge(%{
          "template" => "receipt",
          "t:variables" => Jason.encode!(%{"name" => "Ada"})
        })

      body = conn |> post("/v3/#{domain.name}/messages", params) |> json_response(200)
      assert [accepted] = body["accepted"]

      stored =
        conn
        |> get("/v3/domains/#{domain.name}/messages/#{accepted["storage_key"]}")
        |> json_response(200)

      assert stored["body-html"] == "<p>Thanks, Ada.</p>"
    end
  end

  describe "routes and webhooks" do
    test "a route is created and listed", %{conn: conn} do
      conn
      |> post("/v3/routes", %{
        "priority" => "10",
        "expression" => "match_recipient(\"^support@.*\")",
        "action" => ["forward(\"https://hooks.example.test/in\")", "stop()"]
      })
      |> json_response(201)

      body = conn |> get("/v3/routes") |> json_response(200)
      assert [route] = body["items"]
      assert route["priority"] == 10
      assert route["actions"] == ["forward(\"https://hooks.example.test/in\")", "stop()"]
    end

    test "a nonsense expression is refused", %{conn: conn} do
      conn = post(conn, "/v3/routes", %{"expression" => "rm -rf /"})
      assert json_response(conn, 400)["errors"]["expression"]
    end

    test "a webhook returns its signing key once", %{conn: conn, domain: domain} do
      body =
        conn
        |> post("/v3/domains/#{domain.name}/webhooks", %{
          "id" => "delivered",
          "url" => "https://hooks.example.test/delivered"
        })
        |> json_response(201)

      assert body["signing_key"]

      listed = conn |> get("/v3/domains/#{domain.name}/webhooks") |> json_response(200)
      refute listed["webhooks"]["delivered"]["signing_key"]
    end
  end

  describe "address validation" do
    test "reports malformed syntax", %{conn: conn} do
      body = conn |> get("/v4/address/validate?address=nope") |> json_response(200)

      refute body["is_valid"]
      assert body["reason"] == ["malformed address"]
    end

    test "flags a known disposable domain", %{conn: conn} do
      body = conn |> get("/v4/address/validate?address=a@mailinator.com") |> json_response(200)
      assert body["is_disposable_address"]
    end
  end

  describe "inbound" do
    test "a received message is stored and listed", %{conn: conn, domain: domain} do
      raw =
        """
        From: stranger@elsewhere.test\r
        To: inbox@#{domain.name}\r
        Subject: Hello there\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Just saying hi.\r
        """

      body = conn |> post("/v1/inbound/#{domain.name}", %{"message" => raw}) |> json_response(201)

      assert body["item"]["subject"] == "Hello there"
      assert body["item"]["folder"] == "inbox"
      assert body["item"]["direction"] == "inbound"
    end

    test "a bounce is stored, and says plainly that it has no sender", %{
      conn: conn,
      domain: domain
    } do
      # Parsed fields from a forwarder, which passes the empty envelope sender
      # on as it found it.
      created =
        conn
        |> post("/v1/inbound/#{domain.name}", %{
          "sender" => "",
          "recipient" => "inbox@#{domain.name}",
          "subject" => "Undeliverable",
          "body-plain" => "Your message was not delivered."
        })
        |> json_response(201)

      assert created["item"]["from"] == ""

      listed =
        conn |> get("/v3/#{domain.name}/messages?direction=inbound") |> json_response(200)

      assert [%{"from" => "", "subject" => "Undeliverable"}] = listed["items"]
    end
  end

  describe "accounts" do
    test "signup returns a working key", %{raw_conn: conn} do
      body =
        conn
        |> post("/v1/accounts", %{
          "email" => unique_email(),
          "name" => "New Person",
          "password" => "a sufficiently long password"
        })
        |> json_response(201)

      key = body["api_key"]
      assert key =~ "ep_live_"

      listed =
        conn
        |> put_req_header("authorization", "Bearer " <> key)
        |> get("/v3/domains")
        |> json_response(200)

      assert listed["total_count"] == 0
    end

    test "login rejects a bad password", %{raw_conn: conn, user: user} do
      conn = post(conn, "/v1/accounts/login", %{"email" => user.email, "password" => "wrong"})
      assert json_response(conn, 401)
    end

    test "login returns a token that expires", %{raw_conn: conn, user: user} do
      body =
        conn
        |> post("/v1/accounts/login", %{
          "email" => user.email,
          "password" => "correct horse battery"
        })
        |> json_response(200)

      assert body["token"] =~ "ep_sess_"
      assert body["expires_at"]
    end
  end

  describe "account profile" do
    test "404 before any mail has moved", %{conn: conn} do
      assert conn |> get("/v1/profile") |> json_response(404)
    end

    test "returns the description once a message has been sent", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      body = conn |> get("/v1/profile") |> json_response(200) |> Map.get("profile")

      assert body["description"] =~ "Test User"
      assert body["version"] == 1
      assert body["word_count"] > 0
      assert body["generator"] == "structured"
    end

    test "carries the material it was written from", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      body = conn |> get("/v1/profile") |> json_response(200) |> Map.get("profile")

      assert body["signals"]["total_messages"] == 1
      assert body["signals"]["sending_domains"] == [domain.name]
    end

    test "can be rewritten on demand", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      body = conn |> post("/v1/profile/refresh") |> json_response(200) |> Map.get("profile")
      assert body["version"] == 2
    end

    test "signals can be read on their own", %{conn: conn, domain: domain} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      body = conn |> get("/v1/profile/signals") |> json_response(200) |> Map.get("signals")
      assert body["sent"] == 1
    end

    test "a key without read scope cannot see it", %{raw_conn: conn, user: user, domain: domain} do
      {_key, plaintext} = api_key_fixture(user, scopes: ["messages:send"])
      post(build_conn(), "/v3/#{domain.name}/messages", send_params(domain))

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> plaintext)
        |> get("/v1/profile")

      assert json_response(conn, 403)
    end

    test "one account cannot see another's", %{conn: conn, domain: domain, raw_conn: raw} do
      post(conn, "/v3/#{domain.name}/messages", send_params(domain))

      other = user_fixture()
      {_key, plaintext} = api_key_fixture(other)

      # The endpoint is scoped to the caller; the stranger simply has none yet.
      assert raw
             |> put_req_header("authorization", "Bearer " <> plaintext)
             |> get("/v1/profile")
             |> json_response(404)
    end
  end

  test "health check needs no credentials", %{raw_conn: conn} do
    assert conn |> get("/health") |> json_response(200) |> Map.get("status") == "ok"
  end
end
