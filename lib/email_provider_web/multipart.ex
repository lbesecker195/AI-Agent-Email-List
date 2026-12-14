defmodule EmailProviderWeb.Multipart do
  @moduledoc """
  How a multipart form body becomes params.

  Mailgun's API takes several files by repeating the field name — one
  `attachment` part per file, one `inline` part per picture — and its clients
  do the same. Plug's default decoder, `Plug.Conn.Query`, gives a name with no
  `[]` suffix one value, and a repeat *overwrites* it: post sixteen inline
  pictures and the sixteenth is the only one that survives. Nothing raises, the
  request is accepted, and the message goes out with one picture and fifteen
  broken boxes.

  Naming those two fields as a list is what makes the repeat mean what the
  caller intended. Everything else keeps the default behaviour, because
  collecting every repeated field into a list would change the shape of
  `from`, `to` and `h:` params that callers send once and this service reads
  as single values.

  A part under one of these names that is not a file is left for
  `EmailProvider.Mail.Params` to ignore, as before: it arrives as a list
  holding a string instead of a bare string, and `list_uploads/1` filters it
  out either way.

  This is the `:multipart_to_params` module given to `Plug.Parsers`. Plug calls
  `decode_init/1` once, `decode_each/2` for each part in request order, then
  `decode_done/1`. Only the field name is changed here; the rest is Plug's own
  default, including its limit on the number of params.
  """

  alias Plug.Conn.Query

  @file_fields ~w(attachment inline)

  @doc "Starts a decoder with the parser's options."
  def decode_init(opts), do: Query.decode_init(opts)

  @doc "Adds one `{name, headers, body_or_upload}` part, as a list for the file fields."
  def decode_each({name, headers, body}, decoder) do
    Query.decode_each({list_name(name), headers, body}, decoder)
  end

  @doc "Returns the params."
  def decode_done(decoder), do: Query.decode_done(decoder)

  defp list_name(name) when name in @file_fields, do: name <> "[]"
  defp list_name(name), do: name
end
