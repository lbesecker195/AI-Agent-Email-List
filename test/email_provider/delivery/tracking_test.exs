defmodule EmailProvider.Delivery.TrackingTest do
  use EmailProvider.DataCase, async: true

  alias EmailProvider.Delivery.{Mime, Tracking}
  alias EmailProvider.Mail.Message

  defp message(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        direction: "outbound",
        sender: "sender@example.test",
        recipients: ["reader@elsewhere.test"],
        subject: "Hello",
        body_text: nil,
        body_html: nil,
        tracking_opens: false,
        tracking_clicks: false
      },
      attrs
    )
  end

  describe "a message that did not ask for tracking" do
    test "is left exactly as the sender wrote it" do
      html = ~s(<html><body><p><a href="https://example.test/a">here</a></p></body></html>)

      assert Tracking.apply_to(html, message(%{body_html: html})) == html
    end

    test "is the default for a message that says nothing about tracking" do
      html = ~s(<p><a href="https://example.test/a">here</a></p>)
      bare = %{id: Ecto.UUID.generate(), direction: "outbound", body_html: html}

      assert Tracking.apply_to(html, bare) == html
    end
  end

  describe "a message that asked for tracking" do
    test "carries a pixel just inside the closing body tag" do
      html = ~s(<html><body><p>Hi</p></body></html>)
      out = Tracking.apply_to(html, message(%{body_html: html, tracking_opens: true}))

      assert out =~ ~r{<p>Hi</p><img src="https?://[^"]+/o/[A-Za-z0-9_.-]+"}
      assert out =~ ~s(width="1" height="1")
      assert String.ends_with?(out, "</body></html>")
    end

    test "gets the pixel appended when there is no body tag to aim at" do
      html = "<p>Hi</p>"
      out = Tracking.apply_to(html, message(%{body_html: html, tracking_opens: true}))

      assert String.starts_with?(out, "<p>Hi</p><img src=")
    end

    test "has its http and https links rewritten through the redirect" do
      html = ~s(<a href="http://a.test/x">a</a><a href='https://b.test/y'>b</a>)
      out = Tracking.apply_to(html, message(%{body_html: html, tracking_clicks: true}))

      refute out =~ "a.test"
      refute out =~ "b.test"
      assert out |> String.split("/c/") |> length() == 3
    end

    test "leaves alone what is not an http link, opted out, or an unsubscribe" do
      html = """
      <a href="mailto:someone@example.test">mail</a>
      <a href="tel:+15550000">call</a>
      <a href="#top">top</a>
      <a href="https://a.test/keep" data-no-track>opted out</a>
      <a href="https://a.test/unsubscribe?u=1">stop these</a>
      """

      out = Tracking.apply_to(html, message(%{body_html: html, tracking_clicks: true}))

      assert out == html
    end

    test "keeps the two flags independent" do
      html = ~s(<body><a href="https://a.test/x">a</a></body>)

      opens = Tracking.apply_to(html, message(%{body_html: html, tracking_opens: true}))
      assert opens =~ "/o/"
      refute opens =~ "/c/"
      assert opens =~ "https://a.test/x"

      clicks = Tracking.apply_to(html, message(%{body_html: html, tracking_clicks: true}))
      assert clicks =~ "/c/"
      refute clicks =~ "/o/"
    end
  end

  describe "what is never tracked" do
    test "a message with no HTML part" do
      msg =
        message(%{body_text: "Plain words only.", tracking_opens: true, tracking_clicks: true})

      assert Tracking.apply_to(nil, msg) == nil
      assert Tracking.apply_to("", msg) == ""

      rendered = Mime.render(msg)
      refute rendered =~ "/o/"
      assert rendered =~ "Content-Type: text/plain"
    end

    test "inbound mail, even with the flags set" do
      html = ~s(<a href="https://a.test/x">a</a>)

      msg =
        message(%{
          direction: "inbound",
          body_html: html,
          tracking_opens: true,
          tracking_clicks: true
        })

      assert Tracking.apply_to(html, msg) == html
    end

    test "a raw MIME send, which goes out as the caller composed it" do
      raw = """
      From: sender@example.test\r
      To: reader@elsewhere.test\r
      Subject: Verbatim\r
      Content-Type: text/html\r
      \r
      <body><a href="https://a.test/x">a</a></body>\r
      """

      msg = message(%{mime_raw: raw, tracking_opens: true, tracking_clicks: true})
      rendered = Mime.render(msg)

      refute rendered =~ "/o/"
      refute rendered =~ "/c/"
      assert rendered =~ "https://a.test/x"
    end
  end

  describe "tokens" do
    test "an open token names its message and nothing in the clear" do
      msg = message(%{})
      token = Tracking.open_token(msg)

      assert Tracking.verify_open(token) == {:ok, msg.id}
      refute token =~ msg.id
      refute token =~ String.replace(msg.id, "-", "")
    end

    test "a click token carries the link position" do
      msg = message(%{})
      token = Tracking.click_token(msg, 4)

      assert Tracking.verify_click(token) == {:ok, msg.id, 4}
    end

    test "one endpoint's token does not verify at the other" do
      msg = message(%{})

      assert Tracking.verify_click(Tracking.open_token(msg)) == :error
      assert Tracking.verify_open(Tracking.click_token(msg, 0)) == :error
    end

    test "nothing forged, truncated or empty verifies" do
      token = Tracking.open_token(message(%{}))

      assert Tracking.verify_open("nonsense") == :error
      assert Tracking.verify_open(binary_part(token, 0, byte_size(token) - 4)) == :error
      assert Tracking.verify_open("") == :error
      assert Tracking.verify_open(nil) == :error
      assert Tracking.verify_click("nonsense") == :error
    end
  end

  describe "resolving a destination" do
    test "is the link that was in the message, unescaped" do
      html =
        ~s(<p><a href="https://a.test/one?x=1&amp;y=2">one</a> <a href=https://b.test/two>two</a></p>)

      msg = %Message{id: Ecto.UUID.generate(), body_html: html}

      assert Tracking.destination(msg, 0) == {:ok, "https://a.test/one?x=1&y=2"}
      assert Tracking.destination(msg, 1) == {:ok, "https://b.test/two"}
    end

    test "numbers the same links the rewrite numbered" do
      html =
        ~s(<a href="mailto:x@y.test">m</a><a href="https://a.test/1">1</a><a href="https://a.test/2">2</a>)

      msg = %Message{id: Ecto.UUID.generate(), body_html: html}

      out =
        Tracking.apply_to(html, message(%{id: msg.id, body_html: html, tracking_clicks: true}))

      # The mailto holds position 0 though it was not rewritten, so the two
      # tokens that did go out stand for positions 1 and 2 and resolve to the
      # links those positions held.
      assert positions(out) == [1, 2]
      assert Tracking.destination(msg, 1) == {:ok, "https://a.test/1"}
      assert Tracking.destination(msg, 2) == {:ok, "https://a.test/2"}
    end

    test "refuses a position that is not a trackable link" do
      html = ~s(<a href="mailto:x@y.test">m</a><a href="https://a.test/u" data-no-track>u</a>)
      msg = %Message{id: Ecto.UUID.generate(), body_html: html}

      assert Tracking.destination(msg, 0) == :error
      assert Tracking.destination(msg, 1) == :error
      assert Tracking.destination(msg, 7) == :error
      assert Tracking.destination(%Message{body_html: nil}, 0) == :error
    end
  end

  # The link positions the rewritten hrefs of a body actually carry.
  defp positions(html) do
    ~r{/c/([A-Za-z0-9_.-]+)}
    |> Regex.scan(html)
    |> Enum.map(fn [_match, token] ->
      {:ok, _id, index} = Tracking.verify_click(token)
      index
    end)
  end
end
