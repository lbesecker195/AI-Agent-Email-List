defmodule EmailProviderWeb.Multipart do
  @moduledoc """
  How a multipart form body becomes params.

  Mailgun's API takes several files by repeating the field name — one
  `attachment` part per file, one `inline` part per picture — and its clients
  do the same. Plug's default builder decodes each part with
  `Plug.Conn.Query.decode_each/2`, where a name with no `[]` suffix
  *overwrites*: post sixteen inline pictures and the sixteenth is the only one
  that survives. Nothing raises, the request is accepted, and the message goes
  out with one picture and fifteen broken boxes.

  Naming those two fields as a list is what makes the repeat mean what the
  caller intended. Everything else keeps the default behaviour, because
  collecting every repeated field into a list would change the shape of
  `from`, `to` and `h:` params that callers send once and this service reads
  as single values.

  A part under one of these names that is not a file is left for
  `EmailProvider.Mail.Params` to ignore, as before: it arrives as a list
  holding a string instead of a bare string, and `list_uploads/1` filters it
  out either way.
  """

  @file_fields ~w(attachment inline)

  @doc """
  Build params from the collected parts, per `:multipart_to_params`.

  The body of this function is Plug's own default, with `list_name/1` added.
  """
  def to_params(parts, conn) do
    acc =
      for {name, _headers, body} <- Enum.reverse(parts),
          name != nil,
          reduce: Plug.Conn.Query.decode_init() do
        acc -> Plug.Conn.Query.decode_each({list_name(name), body}, acc)
      end

    {:ok, Plug.Conn.Query.decode_done(acc), conn}
  end

  defp list_name(name) when name in @file_fields, do: name <> "[]"
  defp list_name(name), do: name
end
