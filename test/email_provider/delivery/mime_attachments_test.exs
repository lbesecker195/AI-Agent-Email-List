defmodule EmailProvider.Delivery.MimeAttachmentsTest do
  @moduledoc """
  What a message with files on it puts on the wire.

  These assert on the bytes rather than on the struct, because the bytes are
  the product: a message that looks right in the database and arrives without
  its invoice has failed at the only thing it was asked to do.
  """

  use ExUnit.Case, async: true

  alias EmailProvider.Delivery.Mime

  defp message(attachments, overrides \\ %{}) do
    Map.merge(
      %{
        sender: "billing@example.com",
        recipients: ["customer@example.com"],
        subject: "Invoice",
        body_text: "Your invoice is attached.",
        body_html: nil,
        attachments: attachments
      },
      overrides
    )
  end

  defp attachment(overrides \\ %{}) do
    Map.merge(
      %{
        position: 0,
        filename: "invoice.pdf",
        content_type: "application/pdf",
        disposition: "attachment",
        content_id: nil,
        size: 8,
        data: "%PDF-1.4"
      },
      overrides
    )
  end

  test "a message with no files looks exactly as it did before" do
    wire = Mime.render(message([]))

    refute wire =~ "multipart/mixed"
    assert wire =~ "Content-Type: text/plain; charset=utf-8"
  end

  test "an attachment rides in a multipart/mixed next to the body" do
    wire = Mime.render(message([attachment()]))

    assert wire =~ "Content-Type: multipart/mixed;"
    assert wire =~ ~s(Content-Disposition: attachment; filename="invoice.pdf")
    assert wire =~ ~s(Content-Type: application/pdf; name="invoice.pdf")
    assert wire =~ "Content-Transfer-Encoding: base64"
    assert wire =~ Base.encode64("%PDF-1.4")
    # The body is still in there, as its own part.
    assert wire =~ Base.encode64("Your invoice is attached.")
  end

  test "an inline part goes in a multipart/related and carries its content id" do
    inline = attachment(%{filename: "logo.png", content_type: "image/png", disposition: "inline"})
    inline = %{inline | content_id: "logo.png", data: "PNGDATA", size: 7}

    wire =
      Mime.render(message([inline], %{body_html: ~s(<img src="cid:logo.png">), body_text: nil}))

    assert wire =~ "Content-Type: multipart/related;"
    assert wire =~ "Content-ID: <logo.png>"
    assert wire =~ ~s(Content-Disposition: inline; filename="logo.png")
    refute wire =~ "multipart/mixed"
  end

  test "files and inline pictures together nest related inside mixed" do
    inline =
      attachment(%{
        filename: "logo.png",
        content_type: "image/png",
        disposition: "inline",
        content_id: "logo.png"
      })

    wire = Mime.render(message([inline, attachment(%{position: 1})]))

    assert wire =~ "multipart/mixed"
    assert wire =~ "multipart/related"
    # The related part is inside the mixed one, not beside it.
    assert :binary.match(wire, "multipart/mixed") < :binary.match(wire, "multipart/related")
  end

  test "a filename cannot end the header it is written into" do
    sneaky =
      attachment(%{filename: "ok.pdf\r\nBcc: someone@elsewhere.test\r\nX: \"quoted\""})

    wire = Mime.render(message([sneaky]))

    # The text survives inside the quoted filename, which is harmless. What
    # must not survive is the line break that would turn it into a header of
    # the sender's choosing, or the quote that would end the string early.
    refute wire =~ "\r\nBcc:"
    assert wire =~ ~s(filename="ok.pdfBcc: someone@elsewhere.testX: quoted")
  end

  test "rendering refuses to guess when the files were not loaded" do
    not_loaded =
      message(%Ecto.Association.NotLoaded{
        __field__: :attachments,
        __owner__: EmailProvider.Mail.Message,
        __cardinality__: :many
      })

    assert_raise ArgumentError, ~r/preload :attachments/, fn -> Mime.render(not_loaded) end
  end
end
