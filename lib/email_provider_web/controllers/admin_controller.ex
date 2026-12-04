defmodule EmailProviderWeb.AdminController do
  use EmailProviderWeb, :controller

  alias EmailProvider.Admin

  @doc """
  GET /admin

  The dashboard shell, served without a token. It carries no figures of its own
  and fetches them separately, so landing on this URL uninvited shows an empty
  page rather than a count of anything.
  """
  def index(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, EmailProviderWeb.AdminHTML.index())
  end

  @doc """
  GET /admin/stats

  Every figure, behind the admin token. This is the endpoint that needs
  guarding, and it is the one the page calls.
  """
  def stats(conn, _params), do: json(conn, Admin.overview())

  @doc """
  GET /admin/domains

  Every registered domain, as a sortable table. A shell like `index/1`, for the
  same reason: the list of domains is itself the thing worth guarding.
  """
  def domains(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, EmailProviderWeb.AdminHTML.domains())
  end

  @doc "GET /admin/domains/stats — the rows behind `domains/2`, behind the admin token."
  def domain_stats(conn, _params) do
    json(conn, %{generated_at: DateTime.utc_now(), domains: Admin.domain_activity()})
  end
end
