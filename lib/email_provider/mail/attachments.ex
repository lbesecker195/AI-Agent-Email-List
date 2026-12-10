defmodule EmailProvider.Mail.Attachments do
  @moduledoc """
  The parts of a received message that are not its body.

  ## Read from the raw message, not stored again

  `Delivery.Inbound` keeps the first `text/plain` and the first `text/html`
  part of an incoming message and discards everything else, which is why an
  email whose pictures travel inside it — a logo, a signature image, the whole
  body of a marketing message — showed nothing but broken images in the
  console. The pictures were never missing: they sit in `messages.mime_raw`,
  which is the message exactly as it arrived.

  So this reads them back out of that column on demand rather than copying
  them into a table of their own. No migration, no second copy of bytes we
  already hold, and nothing that can drift out of step with the message. The
  cost is decoding the MIME again on each view, which is milliseconds for the
  sizes mail actually comes in, and it is paid only on the page that shows a
  single message.

  A message with no `mime_raw` — one sent by this service, or received before
  the raw was kept — simply has no attachments. Nothing here raises: mail is
  somebody else's bytes, and a message that cannot be decoded a second time
  still has to render.

  ## What counts as an attachment

  Every leaf part except the one or two that are already the body. A
  `text/plain` or `text/html` leaf with no filename and no `Content-Disposition:
  attachment` is a body part, and the first of each is dropped; a second one,
  or one with a filename, is a real attachment that happens to be text.

  ## Pictures go into the page, not through an endpoint

  `inline/2` rewrites `cid:` references into `data:` URIs so the body carries
  its own pictures. The alternative was an endpoint per part, which would mean
  serving somebody else's bytes from our own origin and getting the content
  type, the disposition and the cache headers right on every one of them. A
  `data:` URI needs none of that, cannot be addressed from outside the page it
  is in, and keeps the sandboxed iframe self-contained.

  Only images are inlined, and only up to 1.5 MB each, so a message carrying a
  video cannot turn into an HTML page the size of a video.
  Anything larger stays a `cid:` reference and is listed as an attachment to
  download, which is also what happens to a reference with no matching part.
  """

  require Logger

  alias EmailProvider.Mail.Message

  @inline_limit 1_500_000

  # A cid: reference ends at a quote, whitespace, a closing bracket or the
  # paren that closes a CSS url(). Everything else is part of the id.
  @cid ~r/cid:([^"'\s>)]+)/i

  @type attachment :: %{
          index: non_neg_integer(),
          filename: String.t(),
          content_type: String.t(),
          content_id: String.t() | nil,
          inline?: boolean(),
          size: non_neg_integer(),
          data: binary()
        }

  @doc """
  Every attachment on a message, in the order the message carries them.

  `index` is the position in this list and is what a download URL names, so it
  has to stay a pure function of the stored bytes: the page numbers the
  attachments and the download resolves one by running this again.
  """
  @spec list(Message.t() | map()) :: [attachment()]
  def list(message) do
    case state(message) do
      {:ok, attachments} -> attachments
      _ -> []
    end
  end

  @doc """
  What is known about a message's parts, which is not the same question as
  what they are.

  An empty attachment list has three quite different causes and the reader
  deserves to be told which one they are looking at:

    * `{:ok, []}` — the message was read and carried nothing but its body. Any
      picture it shows is hosted somewhere else and fetched by the reader.
    * `:never_stored` — the message reached us already broken into fields, with
      no original to keep. The parts were not lost here; they never arrived.
      Mail that comes in over SMTP always has its original; mail posted to the
      inbound endpoint as parsed fields never does. Received mail only: a sent
      message is read from its own attachment rows, which are what went on the
      wire, so it is never in this state.
    * `:unreadable` — the original is stored but will not decode now. Rare, and
      worth knowing about rather than rendering as "no attachments": it means
      the bytes are there and this code cannot read them.

  Without this, all three render as a message with nothing attached, and the
  one question a reader actually has — is it missing, or was it never there? —
  has no answer on the page.
  """
  @spec state(Message.t() | map()) :: {:ok, [attachment()]} | :never_stored | :unreadable
  def state(%{direction: "outbound", attachments: rows}) when is_list(rows) do
    {:ok,
     rows
     |> Enum.sort_by(& &1.position)
     |> Enum.with_index()
     |> Enum.map(fn {row, index} ->
       # Same shape a received message's parts take, so the console renders
       # sent and received mail with one template rather than two.
       %{
         index: index,
         filename: row.filename,
         content_type: row.content_type,
         content_id: row.content_id,
         inline?: row.disposition == "inline",
         size: row.size,
         data: row.data,
         body_candidate?: false
       }
     end)}
  end

  def state(%{mime_raw: raw}) when is_binary(raw) and raw != "" do
    case decode(raw) do
      {:ok, decoded} ->
        attachments =
          decoded
          |> leaves()
          |> drop_body_parts()
          |> Enum.with_index()
          |> Enum.map(fn {part, index} -> Map.put(part, :index, index) end)

        {:ok, attachments}

      :error ->
        :unreadable
    end
  end

  def state(_message), do: :never_stored

  @doc "Whether the original bytes of this message were kept."
  @spec original?(Message.t() | map()) :: boolean()
  def original?(%{mime_raw: raw}), do: is_binary(raw) and raw != ""
  def original?(_message), do: false

  @doc "The attachment at `index`, or `:error`."
  @spec fetch(Message.t() | map(), integer()) :: {:ok, attachment()} | :error
  def fetch(message, index) when is_integer(index) and index >= 0 do
    case message |> list() |> Enum.at(index) do
      nil -> :error
      attachment -> {:ok, attachment}
    end
  end

  def fetch(_message, _index), do: :error

  @doc """
  Rewrite `cid:` references in an HTML body into `data:` URIs.

  Returns the body unchanged when there is nothing to match — no attachments,
  no `cid:` in the HTML, or a reference naming a part this message does not
  carry. A reference left alone renders exactly as it did before, which is to
  say as a missing image, so nothing here can make a body worse than it was.
  """
  @spec inline(String.t() | nil, [attachment()]) :: String.t() | nil
  def inline(html, attachments)

  def inline(html, []) when is_binary(html), do: html

  def inline(html, attachments) when is_binary(html) and is_list(attachments) do
    by_id =
      attachments
      |> Enum.filter(&inlinable?/1)
      |> Map.new(&{String.downcase(&1.content_id), &1})

    if by_id == %{} do
      html
    else
      Regex.replace(@cid, html, fn whole, id ->
        case Map.fetch(by_id, id |> unescape() |> String.downcase()) do
          {:ok, attachment} -> data_uri(attachment)
          :error -> whole
        end
      end)
    end
  end

  def inline(html, _attachments), do: html

  @doc "The `data:` URI for one attachment."
  @spec data_uri(attachment()) :: String.t()
  def data_uri(%{content_type: type, data: data}) do
    "data:" <> type <> ";base64," <> Base.encode64(data)
  end

  @doc """
  Whether this attachment is a picture small enough to put in a page.

  Used for the body rewrite and for the thumbnail beside the download link, so
  that both answer the question the same way.
  """
  @spec previewable?(attachment()) :: boolean()
  def previewable?(%{content_type: type, size: size}),
    do: String.starts_with?(type, "image/") and size <= @inline_limit

  def previewable?(_attachment), do: false

  @doc """
  A filename safe to put in a `Content-Disposition` header and in a link.

  Mail is written by strangers, so the name on a part is untrusted input: a
  path in it would be read as a path by whatever unpacks the download, and a
  newline in it would end the header and start another. Everything outside a
  conservative set becomes an underscore, and a name left with nothing at all
  falls back to the part's position.
  """
  @spec safe_filename(attachment()) :: String.t()
  def safe_filename(%{filename: name, index: index}) do
    cleaned =
      name
      |> String.replace(~r/[^A-Za-z0-9._ -]/u, "_")
      |> String.trim()
      |> String.replace(~r/^\.+/, "")
      |> String.slice(0, 120)

    # A name that was nothing but characters we replaced is no name at all:
    # "___" tells a reader less than the part's position does.
    if Regex.match?(~r/[A-Za-z0-9]/, cleaned),
      do: cleaned,
      else: "attachment-#{index + 1}"
  end

  @doc "A size for people: 2.4 MB rather than 2411724."
  @spec human_size(non_neg_integer()) :: String.t()
  def human_size(bytes) when bytes < 1_000, do: "#{bytes} B"
  def human_size(bytes) when bytes < 1_000_000, do: "#{Float.round(bytes / 1_000, 1)} kB"
  def human_size(bytes), do: "#{Float.round(bytes / 1_000_000, 1)} MB"

  # -- internals -------------------------------------------------------------

  defp inlinable?(%{content_id: id} = attachment) when is_binary(id) and id != "",
    do: previewable?(attachment)

  defp inlinable?(_attachment), do: false

  # Somebody else's bytes, parsed a second time. The first parse already
  # survived this message; this one is wrapped all the same, because a message
  # that decoded once at receive time may be read back after a library upgrade.
  defp decode(raw) do
    {:ok, :mimemail.decode(raw)}
  catch
    kind, reason ->
      Logger.warning("attachment decode failed (#{inspect(kind)}): #{inspect(reason)}")
      :error
  end

  defp leaves({"multipart", _subtype, _headers, _params, parts}) when is_list(parts) do
    Enum.flat_map(parts, &leaves/1)
  end

  defp leaves({type, subtype, headers, params, body}) when is_binary(body) do
    [part(type, subtype, headers, params, body)]
  end

  defp leaves(_part), do: []

  defp part(type, subtype, headers, params, body) do
    content_type = "#{type}/#{subtype}"
    disposition = to_string(Map.get(params, :disposition, "inline"))
    filename = filename(params)

    %{
      filename: filename || "",
      content_type: content_type,
      content_id: content_id(headers),
      inline?: disposition != "attachment",
      size: byte_size(body),
      data: body,
      body_candidate?:
        content_type in ["text/plain", "text/html"] and disposition != "attachment" and
          is_nil(filename)
    }
  end

  # The first text/plain and the first text/html that could be the body are the
  # body: `Inbound` stored exactly those two and the console already shows them.
  # A later one is a part the sender meant to send as well.
  defp drop_body_parts(parts) do
    {kept, _seen} =
      Enum.reduce(parts, {[], MapSet.new()}, fn part, {kept, seen} ->
        type = part.content_type

        if part.body_candidate? and not MapSet.member?(seen, type) do
          {kept, MapSet.put(seen, type)}
        else
          {[Map.delete(part, :body_candidate?) | kept], seen}
        end
      end)

    Enum.reverse(kept)
  end

  defp filename(params) do
    disposition = Map.get(params, :disposition_params, [])
    content_type = Map.get(params, :content_type_params, [])

    lookup(disposition, "filename") || lookup(content_type, "name")
  end

  defp lookup(pairs, key) when is_list(pairs) do
    Enum.find_value(pairs, fn
      {name, value} -> if String.downcase(to_string(name)) == key, do: to_string(value)
      _ -> nil
    end)
  end

  defp lookup(_pairs, _key), do: nil

  # `Content-ID: <logo@example.com>`; an HTML body writes `cid:logo@example.com`,
  # so the brackets come off here and the two sides compare equal.
  defp content_id(headers) when is_list(headers) do
    case lookup(headers, "content-id") do
      nil -> nil
      value -> value |> String.trim() |> String.trim_leading("<") |> String.trim_trailing(">")
    end
  end

  defp content_id(_headers), do: nil

  # A cid: in an href or src arrives HTML-escaped like any other attribute.
  defp unescape(value), do: String.replace(value, "&amp;", "&")
end
