defmodule EmailProviderWeb.TrackingControllerTest do
  @moduledoc """
  The tracking endpoints, exercised through a real send: a message goes out
  through the queue, and the test follows the pixel and the link that arrived
  on the wire rather than ones it minted for itself.
  """
  use EmailProviderWeb.ConnCase, async: false

  import EmailProvider.Fixtures

  alias EmailProvider.{Admin, Mail, Repo}
  alias EmailProvider.Delivery.{Queue, Sender, Tracking}
  alias EmailProvider.TestSenders

  setup do
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), Process.whereis(Queue))

    user = user_fixture()
    domain = domain_fixture(user)
    %{user: user, domain: domain}
  end

  @html """
  <html><body>
  <p>Hello. <a href="https://docs.example.test/start?a=1&amp;b=2">Get started</a></p>
  <p><a href="https://example.test/unsubscribe?u=9">Unsubscribe</a></p>
  </body></html>
  """

  defp with_sender(module, fun) do
    previous = Application.get_env(:email_provider, Sender, [])
    Application.put_env(:email_provider, Sender, adapter: module)

    try do
      fun.()
    after
      Application.put_env(:email_provider, Sender, previous)
    end
  end

  # Send one message and hand back the HTML that actually reached the wire.
  defp deliver(user, domain, overrides) do
    {:ok, _} = TestSenders.Recording.start_link()

    with_sender(TestSenders.Recording, fn ->
      params =
        send_params(domain, Map.merge(%{"text" => nil, "html" => @html}, overrides))

      {:ok, [message]} = Mail.send_message(user, domain, params)
      Queue.tick_now()

      assert [%{raw: raw}] = TestSenders.Recording.sent()
      {message, wire_html(raw)}
    end)
  end

  # The body is base64 in 76-character lines, and html-only here because the
  # send passes no text part.
  defp wire_html(raw) do
    [_headers, body] = String.split(raw, "\r\n\r\n", parts: 2)
    body |> String.replace("\r\n", "") |> Base.decode64!()
  end

  defp tokens(html, kind) do
    ~r{/#{kind}/([A-Za-z0-9_.-]+)}
    |> Regex.scan(html)
    |> Enum.map(fn [_match, token] -> token end)
  end

  defp types(domain), do: domain |> Mail.list_events() |> Enum.map(& &1.type) |> Enum.sort()

  defp event(domain, type), do: domain |> Mail.list_events() |> Enum.find(&(&1.type == type))

  describe "a tracked send" do
    test "puts a pixel on the wire that records an open when fetched", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, html} = deliver(user, domain, %{"o:tracking-opens" => "yes"})

      assert [token] = tokens(html, "o")

      response = get(conn, "/o/#{token}")

      assert response.status == 200
      assert response.resp_body == Tracking.pixel()
      assert get_resp_header(response, "content-type") == ["image/gif"]
      assert hd(get_resp_header(response, "cache-control")) =~ "no-store"

      assert "opened" in types(domain)
      assert event(domain, "opened").recipient == "recipient@elsewhere.test"
    end

    test "records what fetched the pixel, and not where from", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, html} = deliver(user, domain, %{"o:tracking-opens" => "yes"})
      [token] = tokens(html, "o")

      conn
      |> put_req_header("user-agent", "GoogleImageProxy")
      |> get("/o/#{token}")

      payload = event(domain, "opened").payload

      assert payload["user-agent"] == "GoogleImageProxy"
      assert is_binary(payload["client-hash"])
      refute payload["client-hash"] =~ "127.0.0.1"
      refute Map.has_key?(payload, "ip")
    end

    test "records one open however many times the pixel is fetched", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, html} = deliver(user, domain, %{"o:tracking-opens" => "yes"})
      [token] = tokens(html, "o")

      for _ <- 1..4, do: assert(get(conn, "/o/#{token}").status == 200)

      assert types(domain) == ["accepted", "delivered", "opened"]
    end

    test "redirects a rewritten link to where the sender pointed it", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, html} = deliver(user, domain, %{"o:tracking-clicks" => "yes"})

      # The unsubscribe link is left alone, so there is exactly one.
      assert [token] = tokens(html, "c")
      assert html =~ "https://example.test/unsubscribe?u=9"
      refute html =~ "https://docs.example.test"

      response = get(conn, "/c/#{token}")

      assert response.status == 302

      assert get_resp_header(response, "location") == [
               "https://docs.example.test/start?a=1&b=2"
             ]

      assert "clicked" in types(domain)
      assert event(domain, "clicked").payload["url"] == "https://docs.example.test/start?a=1&b=2"
    end

    test "records every click, unlike every open", %{conn: conn, user: user, domain: domain} do
      {_message, html} = deliver(user, domain, %{"o:tracking" => "yes"})
      [token] = tokens(html, "c")

      for _ <- 1..3, do: assert(get(conn, "/c/#{token}").status == 302)

      clicks = domain |> Mail.list_events() |> Enum.count(&(&1.type == "clicked"))
      assert clicks == 3
    end

    test "shows up as an open rate on the operator dashboard", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, html} = deliver(user, domain, %{"o:tracking" => "yes"})

      [open] = tokens(html, "o")
      [click] = tokens(html, "c")
      get(conn, "/o/#{open}")
      get(conn, "/c/#{click}")

      row = Enum.find(Admin.domain_activity(), &(&1.name == domain.name))

      assert row.delivered == 1
      assert row.open_rate == 100.0
      assert row.click_rate == 100.0

      # And the same figure through the endpoint the dashboard reads.
      previous = Application.get_env(:email_provider, :admin_token)
      Application.put_env(:email_provider, :admin_token, "test-admin-token-aaaaaaaaaaaa")

      try do
        served =
          conn
          |> put_req_header("x-admin-token", "test-admin-token-aaaaaaaaaaaa")
          |> get("/admin/domains/stats")
          |> json_response(200)
          |> Map.get("domains")
          |> Enum.find(&(&1["name"] == domain.name))

        assert served["open_rate"] == 100.0
        assert served["click_rate"] == 100.0
      after
        Application.put_env(:email_provider, :admin_token, previous)
      end
    end
  end

  describe "the click ceiling" do
    test "stops recording long before one link can flood a customer's webhook", %{
      user: user,
      domain: domain
    } do
      {message, _html} = deliver(user, domain, %{"o:tracking-clicks" => "yes"})

      results =
        for _ <- 1..121, do: Mail.record_click(message, "https://docs.example.test/start")

      assert Enum.count(results, &(&1 == :recorded)) == 120
      assert List.last(results) == :throttled
    end
  end

  describe "an untracked send" do
    test "happens when the domain has tracking switched off", %{user: user, domain: domain} do
      {:ok, domain} =
        EmailProvider.Domains.update_domain(domain, %{
          "tracking_opens" => false,
          "tracking_clicks" => false
        })

      {_message, html} = deliver(user, domain, %{})

      assert tokens(html, "o") == []
      assert tokens(html, "c") == []
      assert html =~ "https://docs.example.test/start?a=1&amp;b=2"
      assert types(domain) == ["accepted", "delivered"]
    end

    test "is no longer what a new domain does: tracking is on unless turned off", %{
      user: user,
      domain: domain
    } do
      # The default changed deliberately. A domain nobody has configured now
      # counts opens and clicks, which is what makes the rate on its own page
      # mean anything.
      assert domain.tracking_opens
      assert domain.tracking_clicks

      {_message, html} = deliver(user, domain, %{})

      assert [_pixel] = tokens(html, "o")
      assert [_link] = tokens(html, "c")
    end

    test "stays untracked when the caller says no over a domain that says yes", %{
      user: user,
      domain: domain
    } do
      {:ok, domain} = EmailProvider.Domains.update_domain(domain, %{"tracking_opens" => true})

      {_message, html} = deliver(user, domain, %{"o:tracking-opens" => "no"})

      assert tokens(html, "o") == []
    end

    test "follows the domain default when the caller says nothing", %{
      user: user,
      domain: domain
    } do
      {:ok, domain} = EmailProvider.Domains.update_domain(domain, %{"tracking_opens" => true})

      {_message, html} = deliver(user, domain, %{})

      assert [_token] = tokens(html, "o")
    end
  end

  describe "a token that does not verify" do
    test "still gets the pixel, and records nothing", %{conn: conn, user: user, domain: domain} do
      {_message, _html} = deliver(user, domain, %{"o:tracking-opens" => "yes"})

      response = get(conn, "/o/not-a-real-token")

      assert response.status == 200
      assert response.resp_body == Tracking.pixel()
      refute "opened" in types(domain)
    end

    test "is a 404 at the click endpoint, because there is nowhere to send a reader", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, _html} = deliver(user, domain, %{"o:tracking-clicks" => "yes"})

      response = get(conn, "/c/not-a-real-token")

      assert response.status == 404
      assert get_resp_header(response, "location") == []
      refute "clicked" in types(domain)
    end

    test "includes one endpoint's token presented at the other", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {_message, html} = deliver(user, domain, %{"o:tracking" => "yes"})

      [open] = tokens(html, "o")
      [click] = tokens(html, "c")

      assert get(conn, "/c/#{open}").status == 404

      # The open endpoint cannot 404, so the proof it refused the click token is
      # that nothing was recorded.
      assert get(conn, "/o/#{click}").status == 200
      refute "opened" in types(domain)
    end

    test "includes a token for a message that no longer exists", %{
      conn: conn,
      user: user,
      domain: domain
    } do
      {message, html} = deliver(user, domain, %{"o:tracking" => "yes"})
      [open] = tokens(html, "o")
      [click] = tokens(html, "c")

      Repo.delete!(message)

      assert get(conn, "/o/#{open}").status == 200
      assert get(conn, "/c/#{click}").status == 404
    end
  end
end
