defmodule EmailProviderWeb.EventController do
  use EmailProviderWeb, :controller

  plug EmailProviderWeb.Plugs.RequireScope, "events:read"

  alias EmailProvider.Mail
  alias EmailProvider.Mail.Params
  alias EmailProviderWeb.Views

  @doc "GET /v3/:domain/events"
  def index(conn, params) do
    case unreadable_time(params) do
      nil ->
        events = Mail.list_events(conn.assigns.domain, params)
        json(conn, %{items: Enum.map(events, &Views.event/1)})

      field ->
        conn
        |> put_status(:bad_request)
        |> json(%{
          message:
            "#{field} is not a time I can read. Use ISO 8601 " <>
              "(2026-12-18T20:00:00Z) or RFC 2822 " <>
              "(Fri, 18 Dec 2026 20:00:00 +0000)."
        })
    end
  end

  # A time filter that cannot be parsed used to be dropped, which turned
  # "events since Friday" into "every event there is" - the caller gets a
  # plausible-looking answer to a question it did not ask. A caller filtering
  # by time is usually deciding something, so this says no instead.
  defp unreadable_time(params) do
    Enum.find(["begin", "end"], fn field ->
      case Map.get(params, field) do
        nil -> false
        value -> Params.parse_datetime(value) == :error
      end
    end)
  end
end
