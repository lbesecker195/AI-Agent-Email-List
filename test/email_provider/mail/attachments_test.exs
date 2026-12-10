defmodule EmailProvider.Mail.AttachmentsTest do
  use ExUnit.Case, async: true

  alias EmailProvider.Mail.Attachments

  # A 1x1 PNG, which is a real image and small enough to read in a diff.
  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

  defp related(opts \\ []) do
    cid = Keyword.get(opts, :cid, "logo123")
    image = Keyword.get(opts, :image, @png)

    """
    From: Dispatch <dispatch@example.com>\r
    To: someone@example.com\r
    Subject: Your order has shipped\r
    MIME-Version: 1.0\r
    Content-Type: multipart/related; boundary="REL"\r
    \r
    --REL\r
    Content-Type: text/html; charset=utf-8\r
    \r
    <html><body><img src="cid:#{cid}"><img src="https://cdn.example.com/x.png"></body></html>\r
    --REL\r
    Content-Type: image/png; name="logo.png"\r
    Content-Transfer-Encoding: base64\r
    Content-ID: <#{cid}>\r
    Content-Disposition: inline; filename="logo.png"\r
    \r
    #{image}\r
    --REL--\r
    """
  end

  defp message(raw), do: %{mime_raw: raw}

  describe "list/1" do
    test "finds the parts a message carries and leaves its body out" do
      assert [%{content_type: "image/png", filename: "logo.png", content_id: "logo123"}] =
               related() |> message() |> Attachments.list()
    end

    test "numbers them in the order the message carries them" do
      raw = """
      From: a@example.com\r
      To: b@example.com\r
      MIME-Version: 1.0\r
      Content-Type: multipart/mixed; boundary="MIX"\r
      \r
      --MIX\r
      Content-Type: text/plain\r
      \r
      See attached.\r
      --MIX\r
      Content-Type: application/pdf\r
      Content-Transfer-Encoding: base64\r
      Content-Disposition: attachment; filename="first.pdf"\r
      \r
      JVBERi0xLjQK\r
      --MIX\r
      Content-Type: text/csv\r
      Content-Disposition: attachment; filename="second.csv"\r
      \r
      a,b\r
      --MIX--\r
      """

      assert [%{index: 0, filename: "first.pdf"}, %{index: 1, filename: "second.csv"}] =
               raw |> message() |> Attachments.list()
    end

    test "a text part the sender attached on purpose is an attachment, not a body" do
      raw = """
      From: a@example.com\r
      To: b@example.com\r
      MIME-Version: 1.0\r
      Content-Type: multipart/mixed; boundary="MIX"\r
      \r
      --MIX\r
      Content-Type: text/plain\r
      \r
      The log is attached.\r
      --MIX\r
      Content-Type: text/plain; name="debug.log"\r
      Content-Disposition: attachment; filename="debug.log"\r
      \r
      line one\r
      --MIX--\r
      """

      assert [%{filename: "debug.log", content_type: "text/plain"}] =
               raw |> message() |> Attachments.list()
    end

    test "a message that is only a body has nothing to list" do
      raw = """
      From: a@example.com\r
      To: b@example.com\r
      Content-Type: text/html\r
      \r
      <p>Just words</p>\r
      """

      assert [] = raw |> message() |> Attachments.list()
    end

    test "a message with no raw bytes, or bytes that make no sense, has none either" do
      assert Attachments.list(%{mime_raw: nil}) == []
      assert Attachments.list(%{mime_raw: ""}) == []
      # The decoder is forgiving: a line of prose reads as a bare body with
      # nothing attached rather than as a failure.
      assert Attachments.list(%{mime_raw: "this was never a message"}) == []
      assert Attachments.list(%{}) == []
    end

    test "decodes the part rather than handing back its base64" do
      [image] = related() |> message() |> Attachments.list()

      assert image.size == byte_size(Base.decode64!(@png))
      assert <<0x89, "PNG", _rest::binary>> = image.data
    end
  end

  describe "inline/2" do
    test "puts a carried picture into the body and leaves a remote one alone" do
      msg = message(related())
      attachments = Attachments.list(msg)

      html = Attachments.inline(~s(<img src="cid:logo123">), attachments)

      assert html =~ "data:image/png;base64,"
      refute html =~ "cid:logo123"

      assert Attachments.inline(~s(<img src="https://cdn.example.com/x.png">), attachments) ==
               ~s(<img src="https://cdn.example.com/x.png">)
    end

    test "matches a content id whatever case it was written in" do
      attachments = related(cid: "LoGo123") |> message() |> Attachments.list()

      assert Attachments.inline(~s(<img src="cid:logo123">), attachments) =~ "data:image/png"
    end

    test "reaches a reference in a style rule as well as one in a src" do
      attachments = related() |> message() |> Attachments.list()

      html = "<div style=\"background: url(cid:logo123)\">"

      assert Attachments.inline(html, attachments) =~ "data:image/png;base64,"
    end

    test "leaves a reference to a part the message does not carry exactly as it was" do
      attachments = related() |> message() |> Attachments.list()
      html = ~s(<img src="cid:nothing-like-it">)

      assert Attachments.inline(html, attachments) == html
    end

    test "leaves the body alone when there is nothing to put in it" do
      assert Attachments.inline("<p>hello</p>", []) == "<p>hello</p>"
      assert Attachments.inline(nil, []) == nil
    end

    test "will not inline something too big to put in a page" do
      big = :binary.copy(<<0>>, 1_600_000) |> Base.encode64()
      attachments = related(image: big) |> message() |> Attachments.list()

      assert [%{size: 1_600_000}] = attachments
      # Still listed for download, just not poured into the HTML.
      assert Attachments.inline(~s(<img src="cid:logo123">), attachments) =~ "cid:logo123"
    end

    test "will not inline a part that is not a picture" do
      raw = """
      From: a@example.com\r
      To: b@example.com\r
      MIME-Version: 1.0\r
      Content-Type: multipart/related; boundary="REL"\r
      \r
      --REL\r
      Content-Type: text/html\r
      \r
      <p>hi</p>\r
      --REL\r
      Content-Type: text/html\r
      Content-ID: <sneaky>\r
      Content-Disposition: attachment; filename="payload.html"\r
      \r
      <script>alert(1)</script>\r
      --REL--\r
      """

      attachments = raw |> message() |> Attachments.list()
      html = ~s(<iframe src="cid:sneaky">)

      assert [%{filename: "payload.html"}] = attachments
      assert Attachments.inline(html, attachments) == html
    end
  end

  describe "safe_filename/1" do
    test "keeps an ordinary name" do
      assert Attachments.safe_filename(%{filename: "invoice 2026.pdf", index: 0}) ==
               "invoice 2026.pdf"
    end

    test "takes the path out of a name that carries one" do
      safe = Attachments.safe_filename(%{filename: "../../etc/passwd", index: 0})

      refute safe =~ "/"
      refute String.starts_with?(safe, ".")
    end

    test "takes out what would end a header and start another" do
      safe =
        Attachments.safe_filename(%{
          filename: "ok\r\nContent-Disposition: inline\"; x=\"y",
          index: 0
        })

      refute safe =~ "\r"
      refute safe =~ "\n"
      refute safe =~ "\""
    end

    test "falls back to the position when nothing is left of the name" do
      assert Attachments.safe_filename(%{filename: "", index: 2}) == "attachment-3"
      assert Attachments.safe_filename(%{filename: "///", index: 0}) == "attachment-1"
    end
  end

  describe "state/1" do
    test "tells a message that carried nothing from one we never got whole" do
      assert {:ok, [_logo]} = related() |> message() |> Attachments.state()

      body_only = """
      From: a@example.com\r
      To: b@example.com\r
      Content-Type: text/html\r
      \r
      <p>Just words</p>\r
      """

      assert {:ok, []} = body_only |> message() |> Attachments.state()

      # Posted to the inbound endpoint as parsed fields: there was never an
      # original to keep, which is a different answer from "carried nothing".
      assert :never_stored = Attachments.state(%{mime_raw: nil})
      assert :never_stored = Attachments.state(%{mime_raw: ""})
      assert :never_stored = Attachments.state(%{})

      # Stored, but not readable now: a multipart whose boundary never appears
      # is the shape `Delivery.Inbound` already has a fallback for. Also not
      # the same answer as carrying nothing.
      broken =
        "From: a@example.com\r\nContent-Type: multipart/mixed; boundary=\"GONE\"\r\n\r\nno parts\r\n"

      assert :unreadable = Attachments.state(%{mime_raw: broken})
      assert [] = Attachments.list(%{mime_raw: broken})
    end

    test "says whether the original was kept" do
      assert Attachments.original?(%{mime_raw: "From: a@example.com"})
      refute Attachments.original?(%{mime_raw: nil})
      refute Attachments.original?(%{mime_raw: ""})
      refute Attachments.original?(%{})
    end
  end

  describe "fetch/2" do
    test "returns the part at a position, and an error past the end" do
      msg = message(related())

      assert {:ok, %{filename: "logo.png"}} = Attachments.fetch(msg, 0)
      assert :error = Attachments.fetch(msg, 1)
      assert :error = Attachments.fetch(msg, -1)
      assert :error = Attachments.fetch(msg, "0")
    end
  end

  describe "human_size/1" do
    test "reads as a size rather than as a number of bytes" do
      assert Attachments.human_size(512) == "512 B"
      assert Attachments.human_size(2_400) == "2.4 kB"
      assert Attachments.human_size(2_400_000) == "2.4 MB"
    end
  end
end
