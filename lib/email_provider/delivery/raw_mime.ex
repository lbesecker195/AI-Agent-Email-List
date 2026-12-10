defmodule EmailProvider.Delivery.RawMime do
  @moduledoc """
  The HTML part of a message somebody else composed.

  `/messages.mime` hands us finished bytes and we relay them, so tracking used
  to stop at the door: the renderer returned the bytes before the link rewrite
  or the open pixel could run, and a caller who had turned tracking on for
  their domain got `delivered` and nothing else for every send. This module is
  how those bytes are reached into, and it does as little as it can - it finds
  the one leaf part holding the HTML, hands back its decoded body, and can put
  a new body in its place. Every other byte, boundary, part and header stays
  exactly as it arrived, which is what makes it safe to sign the result.

  ## Why it walks the structure

  Finding the part means parsing, not scanning for something delimiter-shaped.
  A quoted-printable body may well contain a line starting with `--`, since
  `-` passes through that encoding untouched and an HTML comment wrapping
  across a line produces exactly that. Only the boundary declared by the
  enclosing part says which of those lines is a delimiter, so the walk reads
  each `Content-Type` on the way down.

  ## Why the replacement comes back base64

  A rewritten body is re-encoded base64 and the part's
  `Content-Transfer-Encoding` is set to match, whatever it was before. The
  alternative is re-encoding quoted-printable, and `Mime` already gives the
  reason not to: DKIM signs whatever we emit, so an encoder that is merely
  usually right produces signatures that are merely usually valid. Decoding is
  left to `:mimemail`, which the inbound path has trusted with far stranger
  mail than ours.
  """

  alias EmailProvider.Delivery.Dkim

  @doc """
  The decoded `text/html` body of `raw`, or `:error` when it has none.

  The same function the rewrite uses, deliberately: a click token carries the
  position of a link, and the redirect resolves it by numbering the links of
  this string again. If the two sides read a different body, every click
  resolves to the wrong URL or to nothing.
  """
  @spec html(binary()) :: {:ok, String.t()} | :error
  def html(raw) when is_binary(raw) do
    case decode_html(raw) do
      nil -> :error
      html -> {:ok, html}
    end
  end

  def html(_raw), do: :error

  @doc """
  `raw` with its HTML body replaced by `fun.(html)`.

  Returns `{:ok, raw}` untouched when `fun` changes nothing, so a message that
  asked for tracking but had no trackable link is still relayed byte for byte.
  `:error` when there is no HTML part to replace, which leaves the caller
  holding the original.
  """
  @spec replace_html(binary(), (String.t() -> String.t())) :: {:ok, String.t()} | :error
  def replace_html(raw, fun) when is_binary(raw) and is_function(fun, 1) do
    with {:ok, html} <- html(raw),
         {:ok, span} <- locate(raw) do
      case fun.(html) do
        ^html -> {:ok, raw}
        rewritten -> {:ok, splice(raw, span, rewritten)}
      end
    end
  end

  def replace_html(_raw, _fun), do: :error

  # -- decoding --------------------------------------------------------------

  defp decode_html(raw) do
    {type, subtype, _headers, _params, body} = :mimemail.decode(raw)
    first_html(to_string(type), to_string(subtype), body)
  catch
    # Same stance as the inbound path: a message mimemail cannot take apart is
    # relayed as it is rather than refused. Nothing is tracked, which is the
    # behaviour before this module existed.
    _kind, _reason -> nil
  end

  defp first_html("text", "html", body) when is_binary(body), do: to_string(body)

  defp first_html("multipart", _subtype, parts) when is_list(parts) do
    Enum.find_value(parts, fn {type, subtype, _headers, _params, body} ->
      first_html(to_string(type), to_string(subtype), body)
    end)
  end

  defp first_html(_type, _subtype, _body), do: nil

  # -- locating --------------------------------------------------------------

  defp locate(raw), do: walk(raw, 0, byte_size(raw))

  defp walk(raw, at, limit) when at < limit do
    with {:ok, headers_at, headers_length, body_at} <- header_block(raw, at, limit) do
      headers = header_map(raw, headers_at, headers_length)
      {type, params} = content_type(headers)

      cond do
        String.starts_with?(type, "multipart/") ->
          case params["boundary"] do
            nil -> :error
            boundary -> walk_parts(raw, boundary, body_at, limit)
          end

        type == "text/html" ->
          {:ok,
           %{
             headers_at: headers_at,
             headers_length: headers_length,
             body_at: body_at,
             body_length: max(limit - body_at, 0)
           }}

        true ->
          :error
      end
    end
  end

  defp walk(_raw, _at, _limit), do: :error

  defp walk_parts(raw, boundary, body_at, limit) do
    raw
    |> delimiters(boundary, body_at, limit)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(:error, fn [opening, closing] ->
      part_at = after_line(raw, opening, limit)
      # The CRLF before a delimiter belongs to the delimiter, not to the part
      # body it closes.
      part_limit = max(closing - 2, part_at)

      case walk(raw, part_at, part_limit) do
        {:ok, span} -> {:ok, span}
        :error -> nil
      end
    end)
  end

  defp delimiters(raw, boundary, body_at, limit) do
    marker = "--" <> boundary
    scope = {body_at, max(limit - body_at, 0)}

    # A multipart body may open with its delimiter on the first line, with no
    # CRLF in front of it to match on. Python's EmailMessage writes exactly
    # that, so the opening delimiter has to be looked for separately.
    leading = if match_at?(raw, body_at, marker), do: [body_at], else: []

    rest =
      case scope do
        {_at, 0} ->
          []

        _ ->
          raw
          |> :binary.matches("\r\n" <> marker, scope: scope)
          |> Enum.map(fn {at, _length} -> at + 2 end)
      end

    Enum.sort(leading ++ rest)
  end

  defp header_block(raw, at, limit) do
    case :binary.match(raw, "\r\n\r\n", scope: {at, max(limit - at, 0)}) do
      {found, _length} -> {:ok, at, found - at, found + 4}
      :nomatch -> :error
    end
  end

  defp header_map(raw, at, length) do
    raw
    |> binary_part(at, length)
    |> Dkim.parse_headers()
    |> Map.new(fn {name, value} -> {String.downcase(name), value} end)
  end

  defp content_type(headers) do
    value = Map.get(headers, "content-type") || "text/plain"
    [type | parameters] = String.split(value, ";")

    params =
      parameters
      |> Enum.flat_map(fn parameter ->
        case String.split(parameter, "=", parts: 2) do
          [name, value] ->
            [{name |> String.trim() |> String.downcase(), strip_quotes(String.trim(value))}]

          _ ->
            []
        end
      end)
      |> Map.new()

    {type |> String.trim() |> String.downcase(), params}
  end

  defp strip_quotes(<<?", rest::binary>>) do
    rest |> String.trim_trailing("\"")
  end

  defp strip_quotes(value), do: value

  defp match_at?(raw, at, string) do
    size = byte_size(string)
    byte_size(raw) >= at + size and binary_part(raw, at, size) == string
  end

  defp after_line(raw, at, limit) do
    case :binary.match(raw, "\r\n", scope: {at, max(limit - at, 0)}) do
      {found, _length} -> found + 2
      :nomatch -> limit
    end
  end

  # -- splicing --------------------------------------------------------------

  defp splice(raw, span, html) do
    before = binary_part(raw, 0, span.headers_at)
    headers = binary_part(raw, span.headers_at, span.headers_length)
    tail_at = span.body_at + span.body_length

    before <>
      base64_encoding(headers) <>
      "\r\n\r\n" <>
      base64_lines(html) <>
      binary_part(raw, tail_at, byte_size(raw) - tail_at)
  end

  defp base64_encoding(headers) do
    kept =
      headers
      |> String.split("\r\n")
      |> drop_header("content-transfer-encoding")
      |> Enum.join("\r\n")
      |> String.trim_trailing("\r\n")

    kept <> "\r\n" <> "Content-Transfer-Encoding: base64"
  end

  # Folded continuation lines belong to the header they continue, so dropping a
  # header means dropping the lines that follow it until one starts a new name.
  defp drop_header(lines, name) do
    {kept, _dropping} =
      Enum.reduce(lines, {[], false}, fn line, {kept, dropping} ->
        cond do
          String.starts_with?(String.downcase(line), name <> ":") -> {kept, true}
          dropping and continuation?(line) -> {kept, true}
          true -> {[line | kept], false}
        end
      end)

    Enum.reverse(kept)
  end

  defp continuation?(<<c, _rest::binary>>) when c in [?\s, ?\t], do: true
  defp continuation?(_line), do: false

  defp base64_lines(content) do
    content
    |> Base.encode64()
    |> chunk(76)
    |> Enum.join("\r\n")
  end

  defp chunk("", _width), do: [""]

  defp chunk(string, width) do
    string
    |> String.to_charlist()
    |> Enum.chunk_every(width)
    |> Enum.map(&List.to_string/1)
  end
end
