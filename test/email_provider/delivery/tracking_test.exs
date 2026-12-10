defmodule EmailProvider.Delivery.TrackingTest do
  use EmailProvider.DataCase, async: true

  alias EmailProvider.Delivery.{Mime, RawMime, Tracking}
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

    test "a raw MIME send that did not ask for it" do
      raw = """
      From: sender@example.test\r
      To: reader@elsewhere.test\r
      Subject: Verbatim\r
      Content-Type: text/html\r
      \r
      <body><a href="https://a.test/x">a</a></body>\r
      """

      msg = message(%{mime_raw: raw, tracking_opens: false, tracking_clicks: false})
      rendered = Mime.render(msg)

      refute rendered =~ "/o/"
      refute rendered =~ "/c/"
      # Byte for byte, not merely untracked: nothing takes the message apart
      # when there is nothing to put into it.
      assert rendered =~ "https://a.test/x"
      assert rendered =~ "Content-Type: text/html\r\n\r\n"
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

  describe "a raw MIME send that asked for tracking" do
    test "is instrumented, and a click resolves to the link it replaced" do
      raw = """
      From: Desk <desk@example.test>\r
      To: reader@elsewhere.test\r
      Subject: Edition\r
      MIME-Version: 1.0\r
      Content-Type: text/html; charset="utf-8"\r
      Content-Transfer-Encoding: quoted-printable\r
      \r
      <body><a href=3D"https://sponsor.test/offer">Offer</a></body>\r
      """

      msg = message(%{mime_raw: raw, tracking_opens: true, tracking_clicks: true})
      rendered = Mime.render(msg)

      assert {:ok, html} = RawMime.html(rendered)
      assert html =~ "/c/"
      assert html =~ "/o/"
      # The sponsor's URL is gone from the copy on the wire; the stored row
      # still has it, which is where the redirect reads it from.
      refute html =~ "sponsor.test"

      # The round trip this all rests on: a click token carries a position and
      # nothing else, and the redirect numbers the links of the same body to
      # turn that position back into a URL. Reading a different body here than
      # the rewrite read would send every click to the wrong place.
      assert Tracking.destination(msg, 0) == {:ok, "https://sponsor.test/offer"}
    end

    test "the message still parses, so what DKIM signs is still a message" do
      raw = """
      From: Desk <desk@example.test>\r
      To: reader@elsewhere.test\r
      Subject: Edition\r
      Content-Type: multipart/alternative; boundary="B"\r
      \r
      --B\r
      Content-Type: text/plain\r
      \r
      Plain words.\r
      --B\r
      Content-Type: text/html; charset="utf-8"\r
      \r
      <body><a href="https://sponsor.test/offer">Offer</a></body>\r
      --B--\r
      """

      msg = message(%{mime_raw: raw, tracking_opens: true, tracking_clicks: true})
      rendered = Mime.render(msg)

      assert rendered =~ "Plain words."
      assert rendered =~ "--B--"
      assert {:ok, _html} = RawMime.html(rendered)
      assert Tracking.destination(msg, 0) == {:ok, "https://sponsor.test/offer"}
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
