defmodule EmailProvider.Delivery.Mime do
  @moduledoc """
  Render a stored message into RFC 5322 bytes.

  Bodies go out base64 in 76-character lines. Quoted-printable would be more
  readable on the wire, but base64 is unambiguous for any byte sequence, and
  DKIM signs whatever we emit — an encoder that is merely *usually* right would
  produce signatures that are merely usually valid.
  """

  alias EmailProvider.Delivery.RawMime
  alias EmailProvider.Delivery.Tracking
  alias EmailProvider.Mail.Message

  @doc "Build the full RFC 5322 message, CRLF line endings throughout."
  @spec render(Message.t() | map(), keyword()) :: String.t()
  def render(message, opts \\ [])

  def render(%{mime_raw: raw} = message, _opts) when is_binary(raw) and raw != "" do
    normalized = normalize_newlines(raw)

    # A raw send used to end here, which meant a customer could turn tracking
    # on for their domain and get `delivered` and nothing else for every
    # message - the flags were honoured on one send path and silently ignored
    # on the other. `RawMime` replaces the HTML part and leaves every other
    # byte alone, so what DKIM signs is still almost entirely the caller's own
    # composition.
    #
    # Guarded before parsing: taking a message apart and re-encoding a part of
    # it is real work on a 500 KB newsletter, and wasted on a send nobody
    # asked to track.
    if Tracking.wanted?(message) do
      case RawMime.replace_html(normalized, &Tracking.apply_to(&1, message)) do
        {:ok, instrumented} -> instrumented
        :error -> normalized
      end
    else
      normalized
    end
  end

  def render(message, opts) do
    {headers, body} = parts(message, opts)

    header_block =
      headers
      |> Enum.map(fn {name, value} -> "#{name}: #{value}" end)
      |> Enum.join("\r\n")

    header_block <> "\r\n\r\n" <> body
  end

  @doc """
  The header list and body, kept separate so DKIM can sign each in its own way.

  This is also where open and click tracking goes in, which is why it happens
  here rather than when the message is stored: the row keeps the sender's own
  HTML, and only the copy on the wire carries a pixel or a rewritten link. See
  `EmailProvider.Delivery.Tracking`, which is a no-op unless the message asked
  for it.
  """
  def parts(message, opts \\ []) do
    text = Map.get(message, :body_text)
    html = message |> Map.get(:body_html) |> Tracking.apply_to(message)

    {content_headers, body} =
      text
      |> body_for(html)
      |> with_attachments(Map.get(message, :attachments, []))

    base = [
      {"From", Map.get(message, :sender)},
      {"To", join_addresses(Map.get(message, :recipients, []))},
      {"Subject", encode_subject(Map.get(message, :subject) || "")},
      {"Date", rfc2822_date(Keyword.get(opts, :date, DateTime.utc_now()))},
      {"Message-ID", Map.get(message, :rfc_message_id) || generate_message_id(message)},
      {"MIME-Version", "1.0"}
    ]

    cc = Map.get(message, :cc, [])
    base = if cc == [], do: base, else: base ++ [{"Cc", join_addresses(cc)}]

    # Bcc is deliberately absent: it is an envelope instruction, not a header.
    # Emitting it would disclose the blind recipients to everyone else.

    custom =
      message
      |> Map.get(:headers, %{})
      |> Enum.reject(fn {name, _v} -> String.downcase(name) in reserved_headers() end)
      |> Enum.map(fn {name, value} -> {name, to_string(value)} end)

    {base ++ content_headers ++ custom, body}
  end

  defp reserved_headers do
    ~w(from to cc bcc subject date message-id mime-version content-type
       content-transfer-encoding dkim-signature)
  end

  defp body_for(text, html)
       when is_binary(text) and is_binary(html) and text != "" and html != "" do
    boundary = "--=_ep_" <> (16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower))

    body =
      [
        "--" <> boundary,
        "Content-Type: text/plain; charset=utf-8",
        "Content-Transfer-Encoding: base64",
        "",
        base64_lines(text),
        "--" <> boundary,
        "Content-Type: text/html; charset=utf-8",
        "Content-Transfer-Encoding: base64",
        "",
        base64_lines(html),
        "--" <> boundary <> "--",
        ""
      ]
      |> Enum.join("\r\n")

    {[{"Content-Type", ~s(multipart/alternative; boundary="#{boundary}")}], body}
  end

  defp body_for(_text, html) when is_binary(html) and html != "" do
    {[
       {"Content-Type", "text/html; charset=utf-8"},
       {"Content-Transfer-Encoding", "base64"}
     ], base64_lines(html) <> "\r\n"}
  end

  defp body_for(text, _html) do
    {[
       {"Content-Type", "text/plain; charset=utf-8"},
       {"Content-Transfer-Encoding", "base64"}
     ], base64_lines(text || "") <> "\r\n"}
  end

  # The body as built above becomes one part inside a multipart, rather than
  # the message itself. Structure follows what mail clients expect:
  #
  #     multipart/mixed
  #     ├── multipart/related         (only when something is inline)
  #     │   ├── the body (text, html, or multipart/alternative)
  #     │   └── inline parts, referenced from the html by content id
  #     └── attachments
  #
  # Wrapping here rather than when the message is stored is what keeps open
  # and click tracking working: `parts/2` has already rewritten the html
  # above, and the row still holds the sender's own.
  defp with_attachments(built, []), do: built

  defp with_attachments(built, attachments) when is_list(attachments) do
    {inline, attached} = Enum.split_with(attachments, &(&1.disposition == "inline"))

    built
    |> nest("multipart/related", inline)
    |> nest("multipart/mixed", attached)
  end

  # Not loaded is not the same as none, and guessing "none" here would put a
  # message on the wire without the files the sender attached — the exact
  # failure this code exists to stop. Delivery preloads them; anything that
  # renders a stored message has to do the same.
  defp with_attachments(_built, %Ecto.Association.NotLoaded{}) do
    raise ArgumentError,
          "cannot render a message whose attachments are not loaded: " <>
            "preload :attachments before rendering"
  end

  defp with_attachments(built, _none), do: built

  defp nest(built, _type, []), do: built

  defp nest({content_headers, body}, type, parts) do
    boundary = "--=_ep_" <> (16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower))

    inner =
      content_headers
      |> Enum.map(fn {name, value} -> "#{name}: #{value}" end)
      |> Enum.join("\r\n")

    body =
      [
        "--" <> boundary,
        inner,
        "",
        body,
        Enum.map(parts, &part(&1, boundary)),
        "--" <> boundary <> "--",
        ""
      ]
      |> List.flatten()
      |> Enum.join("\r\n")

    {[{"Content-Type", ~s(#{type}; boundary="#{boundary}")}], body}
  end

  defp part(attachment, boundary) do
    filename = header_safe(attachment.filename)

    [
      "--" <> boundary,
      ~s(Content-Type: #{header_safe(attachment.content_type)}; name="#{filename}"),
      "Content-Transfer-Encoding: base64",
      ~s(Content-Disposition: #{attachment.disposition}; filename="#{filename}"),
      content_id_header(attachment),
      "",
      base64_lines(attachment.data)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp content_id_header(%{content_id: id}) when is_binary(id) and id != "",
    do: "Content-ID: <#{header_safe(id)}>"

  defp content_id_header(_attachment), do: nil

  # A filename comes from whoever sent the message. A newline in it would end
  # the header and begin one of the sender's choosing; a quote would end the
  # quoted string. Neither belongs in a header this code is writing.
  defp header_safe(value) do
    value
    |> to_string()
    |> String.replace(~r/[\r\n"\\]/, "")
    |> String.slice(0, 200)
  end

  defp base64_lines(content) do
    content
    |> Base.encode64()
    |> wrap(76)
    |> Enum.join("\r\n")
  end

  defp wrap("", _width), do: [""]

  defp wrap(string, width) do
    string
    |> String.to_charlist()
    |> Enum.chunk_every(width)
    |> Enum.map(&to_string/1)
  end

  @doc "Encode a subject per RFC 2047 when it is not plain ASCII."
  def encode_subject(subject) do
    if ascii?(subject) do
      subject
    else
      "=?UTF-8?B?" <> Base.encode64(subject) <> "?="
    end
  end

  defp ascii?(string), do: String.to_charlist(string) |> Enum.all?(&(&1 in 32..126))

  def join_addresses(addresses) when is_list(addresses), do: Enum.join(addresses, ", ")
  def join_addresses(address) when is_binary(address), do: address
  def join_addresses(_), do: ""

  @doc "Generate a Message-ID scoped to the sending domain."
  def generate_message_id(message) do
    host =
      message
      |> Map.get(:sender, "")
      |> to_string()
      |> String.split("@")
      |> List.last()
      |> to_string()
      |> String.trim_trailing(">")

    host = if host == "", do: "localhost", else: host
    local = 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    "<#{local}@#{host}>"
  end

  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @doc "RFC 2822 date, always in +0000 since we work in UTC."
  def rfc2822_date(%DateTime{} = dt) do
    dow = Enum.at(@days, Date.day_of_week(DateTime.to_date(dt)) - 1)
    mon = Enum.at(@months, dt.month - 1)

    :io_lib.format(~c"~s, ~2..0B ~s ~4..0B ~2..0B:~2..0B:~2..0B +0000", [
      dow,
      dt.day,
      mon,
      dt.year,
      dt.hour,
      dt.minute,
      dt.second
    ])
    |> to_string()
  end

  defp normalize_newlines(raw) do
    raw |> String.replace("\r\n", "\n") |> String.replace("\n", "\r\n")
  end
end
