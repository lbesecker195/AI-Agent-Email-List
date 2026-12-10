defmodule EmailProvider.Delivery.RawMimeTest do
  use ExUnit.Case, async: true

  alias EmailProvider.Delivery.RawMime

  # The shape our own newsletter sends: an attachment beside an alternative
  # pair, with the inline art related to the HTML rather than attached. Three
  # nested boundaries, which is the case a scanner gets wrong.
  @nested """
  From: Desk <desk@example.test>\r
  To: reader@elsewhere.test\r
  Subject: Edition\r
  MIME-Version: 1.0\r
  Content-Type: multipart/mixed; boundary="OUTER"\r
  \r
  --OUTER\r
  Content-Type: multipart/alternative; boundary="MIDDLE"\r
  \r
  --MIDDLE\r
  Content-Type: text/plain; charset="utf-8"\r
  Content-Transfer-Encoding: 7bit\r
  \r
  Plain words.\r
  --MIDDLE\r
  Content-Type: multipart/related; boundary="INNER"\r
  \r
  --INNER\r
  Content-Type: text/html; charset="utf-8"\r
  Content-Transfer-Encoding: quoted-printable\r
  \r
  <body><a href=3D"https://sponsor.test/offer">Offer</a>\r
  --> a line that starts like a delimiter and is not one\r
  <img src=3D"cid:hero.png"></body>\r
  --INNER\r
  Content-Type: image/png\r
  Content-Transfer-Encoding: base64\r
  Content-ID: <hero.png>\r
  \r
  iVBORw0KGgo=\r
  --INNER--\r
  --MIDDLE--\r
  --OUTER\r
  Content-Type: application/pdf\r
  Content-Transfer-Encoding: base64\r
  Content-Disposition: attachment; filename="Executive_Report.pdf"\r
  \r
  JVBERi0xLjQK\r
  --OUTER--\r
  """

  describe "html/1" do
    test "reads the HTML part out of a nested message" do
      assert {:ok, html} = RawMime.html(@nested)
      assert html =~ ~s(href="https://sponsor.test/offer")
      assert html =~ ~s(src="cid:hero.png")
      # Decoded, not as it sits on the wire.
      refute html =~ "=3D"
    end

    test "a line that merely looks like a delimiter does not end the part" do
      assert {:ok, html} = RawMime.html(@nested)
      assert html =~ "a line that starts like a delimiter and is not one"
    end

    test "a message with no HTML part" do
      raw = """
      From: a@example.test\r
      To: b@example.test\r
      Content-Type: text/plain\r
      \r
      Words only.\r
      """

      assert RawMime.html(raw) == :error
    end

    test "bytes mimemail cannot take apart are left to the caller" do
      assert RawMime.html("not a message at all") == :error
    end
  end

  describe "replace_html/2" do
    test "replaces the HTML body and nothing else" do
      assert {:ok, rewritten} =
               RawMime.replace_html(@nested, fn html ->
                 String.replace(html, "Offer", "Instrumented")
               end)

      # The new body is base64 now, and says so.
      assert rewritten =~ "Content-Type: text/html; charset=\"utf-8\"\r\n"
      assert rewritten =~ "Content-Transfer-Encoding: base64\r\n"
      refute rewritten =~ "Content-Transfer-Encoding: quoted-printable"

      assert {:ok, html} = RawMime.html(rewritten)
      assert html =~ "Instrumented"

      # Every other part survives untouched.
      assert rewritten =~ "Plain words."
      assert rewritten =~ "Content-ID: <hero.png>"
      assert rewritten =~ "iVBORw0KGgo="
      assert rewritten =~ ~s(filename="Executive_Report.pdf")
      assert rewritten =~ "JVBERi0xLjQK"
      assert rewritten =~ "--OUTER--"
      assert rewritten =~ "Subject: Edition"
    end

    test "a rewrite that changes nothing returns the original bytes" do
      assert {:ok, @nested} = RawMime.replace_html(@nested, & &1)
    end

    test "a single-part HTML message" do
      raw = """
      From: a@example.test\r
      To: b@example.test\r
      Content-Type: text/html; charset="utf-8"\r
      \r
      <body><a href="https://a.test/x">a</a></body>\r
      """

      assert {:ok, rewritten} =
               RawMime.replace_html(raw, &String.replace(&1, "a.test", "b.test"))

      assert {:ok, html} = RawMime.html(rewritten)
      assert html =~ "https://b.test/x"
      refute rewritten =~ "Subject"
      assert rewritten =~ "From: a@example.test"
    end

    test "a base64 HTML body round-trips" do
      body = Base.encode64(~s(<body><a href="https://a.test/x">a</a></body>))

      raw = """
      From: a@example.test\r
      To: b@example.test\r
      Content-Type: text/html; charset="utf-8"\r
      Content-Transfer-Encoding: base64\r
      \r
      #{body}\r
      """

      assert {:ok, rewritten} =
               RawMime.replace_html(raw, &String.replace(&1, "a.test", "b.test"))

      assert {:ok, html} = RawMime.html(rewritten)
      assert html =~ "https://b.test/x"
    end

    test "nothing to replace" do
      raw = """
      From: a@example.test\r
      Content-Type: text/plain\r
      \r
      Words.\r
      """

      assert RawMime.replace_html(raw, & &1) == :error
    end
  end
end
