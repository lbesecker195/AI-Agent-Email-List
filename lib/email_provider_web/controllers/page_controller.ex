defmodule EmailProviderWeb.PageController do
  use EmailProviderWeb, :controller

  require EEx

  alias EmailProvider.{Domains, Warmup}
  alias EmailProvider.Domains.Domain
  alias EmailProviderWeb.{Articles, PageHTML}
  alias EmailProviderWeb.MCP.Tools

  @llms_template Path.join(:code.priv_dir(:email_provider), "templates/llms.txt.eex")
  @external_resource @llms_template

  EEx.function_from_file(:defp, :render_llms, @llms_template, [:assigns])

  # One copy of each, shared with the footer every page renders.
  @contact EmailProviderWeb.Chrome.contact()
  @source EmailProviderWeb.Chrome.source()

  # The domain the DNS panel shows records for. A real domain's records come
  # from `Domains.dns_records/1`, so the panel is built from the same function
  # the API answers with rather than from a hand-written example that can drift.
  @example_domain "mail.yourcompany.com"
  @example_selector "ep7f3a9c2e"
  @example_dkim "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA…"

  @doc """
  GET /

  Content-negotiated, because two very different callers arrive here. A person
  following the domain gets a page describing the service; anything asking for
  JSON gets a descriptor it can parse. Returning a bare 404 at the root of a
  service, which is what an API-only app does by default, tells neither of them
  anything.
  """
  def index(conn, _params) do
    if wants_html?(conn) do
      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, PageHTML.index(landing_assigns(conn)))
    else
      json(conn, %{
        service: "Agent Email List",
        description: "Email sending and receiving API. Mailgun-shaped.",
        documentation: base_url(conn) <> "/llms.txt",
        health: base_url(conn) <> "/health",
        source: @source,
        contact: @contact,
        start_here: %{
          method: "POST",
          url: base_url(conn) <> "/v1/accounts",
          params: %{email: "you@company.com", password: "a sufficiently long password"}
        }
      })
    end
  end

  # Browsers ask for text/html explicitly. Everything else — curl with no
  # headers, an HTTP library, an agent — gets JSON, which is the safer default
  # for a service whose every other endpoint speaks it.
  defp wants_html?(conn) do
    conn
    |> Plug.Conn.get_req_header("accept")
    |> Enum.any?(&String.contains?(&1, "text/html"))
  end

  # Everything the landing page states about this service, read from the
  # service. A page that says "10 a day" because somebody typed it is a page
  # that will be wrong the first time the ladder changes.
  defp landing_assigns(conn) do
    guides = guides()

    %{
      base_url: base_url(conn),
      host: host_of(base_url(conn)),
      smtp_host: smtp_host(),
      smtp_port: smtp_port(),
      tools: tools(),
      ladder: ladder(),
      first_cap: first_cap(),
      rung_count: length(Warmup.stages()),
      dns_records: example_dns_records(),
      example_domain: @example_domain,
      guides: guides,
      categories: categories(guides)
    }
  end

  defp host_of(base_url) do
    base_url |> URI.parse() |> Map.get(:host) || base_url
  end

  # Names and whether a key is needed, which is the part a reader is deciding
  # on. The descriptions are written for agents and are too long for a card.
  defp tools do
    Enum.map(Tools.list(), fn tool ->
      %{name: tool.name, public: Tools.public?(tool.name)}
    end)
  end

  defp smtp_listener, do: Application.get_env(:email_provider, EmailProvider.SMTP.Listener, [])

  defp smtp_host, do: Keyword.get(smtp_listener(), :hostname, Domains.mx_host())

  defp smtp_port do
    smtp_listener() |> Keyword.get(:submission, []) |> Keyword.get(:port, 587)
  end

  defp example_dns_records do
    Domains.dns_records(%Domain{
      name: @example_domain,
      dkim_selector: @example_selector,
      dkim_public_der_b64: @example_dkim
    })
  end

  defp guides do
    Enum.map(Articles.all(), fn article ->
      %{
        slug: article.slug,
        title: article.list_title || article.heading || article.title,
        description: article.description,
        category: article.category,
        keyword: article.keyword,
        minutes: max(div(article.words, 200), 1)
      }
    end)
  end

  # Ordered by how much there is to read on each, so the fullest shelf is first
  # rather than whichever file happens to sort first.
  defp categories(guides) do
    guides
    |> Enum.frequencies_by(& &1.category)
    |> Enum.sort_by(fn {name, count} -> {-count, name} end)
    |> Enum.map(fn {name, count} -> %{name: name, count: count} end)
  end

  @doc """
  GET /app

  Kept as a redirect. It used to be a single-page dashboard, which the
  server-rendered console replaced; two things doing the same job is worse than
  one, and an old link should still land somewhere sensible.
  """
  def app(conn, _params), do: redirect(conn, to: "/domains")

  @doc """
  GET /:slug — one article.

  Everything is rendered at compile time, so this action only assembles the
  metadata that depends on the request: the canonical URL has to name the host
  the reader actually reached, or two hostnames pointing here would compete with
  each other in search results for the same page.
  """
  def article(conn, %{"slug" => slug}) do
    case EmailProviderWeb.Articles.get(slug) do
      nil ->
        conn
        |> put_status(:not_found)
        |> put_resp_content_type("application/json")
        |> send_resp(404, Jason.encode!(%{message: "not found"}))

      article ->
        canonical = base_url(conn) <> "/" <> article.slug

        conn
        |> put_view(html: EmailProviderWeb.ConsoleHTML)
        |> render(:article,
          article: article,
          canonical: canonical,
          host: host_of(canonical),
          published_on: pretty_date(article.published),
          # 200 words a minute is the usual reading estimate for prose.
          reading_minutes: max(div(article.words, 200), 1),
          structured_data: structured_data(article, canonical)
        )
    end
  end

  defp pretty_date(iso) do
    case Date.from_iso8601(iso) do
      {:ok, date} -> Calendar.strftime(date, "%d %B %Y")
      _ -> iso
    end
  end

  # Schema.org Article, so a search engine has the headline, date and author
  # without having to infer them from the markup.
  defp structured_data(article, canonical) do
    Jason.encode!(
      %{
        "@context" => "https://schema.org",
        "@type" => "Article",
        "headline" => article.title,
        "description" => article.description,
        "datePublished" => article.published,
        "dateModified" => article.published,
        "author" => %{"@type" => "Person", "name" => "Logan Besecker"},
        "publisher" => %{"@type" => "Organization", "name" => "Agent Email List"},
        "mainEntityOfPage" => %{"@type" => "WebPage", "@id" => canonical},
        "wordCount" => article.words,
        "about" => article.keyword
      },
      # Escapes < > and & as \u sequences, so no value can close the script tag
      # early and start writing markup of its own.
      escape: :html_safe
    )
  end

  @doc """
  GET /.well-known/mcp-registry-auth

  Proves to the MCP registry that whoever publishes under this domain's
  namespace controls the domain. The value is a public key, so serving it
  openly is the entire point; the private half never leaves the operator.
  """
  def mcp_registry_auth(conn, _params) do
    case Application.get_env(:email_provider, :mcp_registry_public_key) do
      key when is_binary(key) and key != "" ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, "v=MCPv1; k=ed25519; p=" <> key)

      _ ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(404, "No MCP registry key is configured for this deployment.")
    end
  end

  @doc """
  GET /sitemap.xml

  Only the pages worth indexing. The console is behind a session and the API is
  not prose, so neither belongs here.
  """
  def sitemap(conn, _params) do
    base = base_url(conn)

    urls =
      [
        %{loc: base <> "/", priority: "1.0"},
        %{loc: base <> "/llms.txt", priority: "0.5"}
      ] ++
        Enum.map(EmailProviderWeb.Articles.all(), fn article ->
          %{loc: base <> "/" <> article.slug, priority: "0.9", lastmod: article.published}
        end)

    body =
      [
        ~s(<?xml version="1.0" encoding="UTF-8"?>),
        ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">),
        Enum.map(urls, fn url ->
          [
            "<url><loc>",
            url.loc,
            "</loc>",
            if(url[:lastmod], do: "<lastmod>#{url.lastmod}</lastmod>", else: ""),
            "<priority>",
            url.priority,
            "</priority></url>"
          ]
        end),
        "</urlset>"
      ]
      |> IO.iodata_to_binary()

    conn |> put_resp_content_type("application/xml") |> send_resp(200, body)
  end

  @doc """
  GET /llms.txt

  The agent-facing description of this API.

  The sending ladder in it is read from the running configuration rather than
  written down, so the limits an agent plans around are the limits it will
  actually meet. A quickstart that is wrong about the cap is worse than no
  quickstart: the agent finds out at message eleven, halfway through a job.

  Served as text/plain so it reads the same in a terminal and a browser.
  """
  def llms(conn, _params) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, render_llms(assigns(conn)))
  end

  defp assigns(conn) do
    %{
      base_url: base_url(conn),
      ladder: ladder(),
      first_cap: first_cap(),
      spf_host: Domains.spf_host(),
      mx_host: Domains.mx_host(),
      profile_words: EmailProvider.Profiles.target_words()
    }
    |> Map.merge(limits())
  end

  # Read from the running configuration rather than typed into the template, so
  # the figures an agent plans against are the ones it will actually meet.
  defp limits do
    signup = Application.get_env(:email_provider, EmailProviderWeb.Plugs.SignupLimit, [])
    api = Application.get_env(:email_provider, EmailProviderWeb.Plugs.ApiAuth, [])
    reputation = Application.get_env(:email_provider, EmailProvider.Reputation, [])

    %{
      signup_per_hour: Keyword.get(signup, :per_hour, 5),
      signup_per_day: Keyword.get(signup, :per_day, 20),
      requests_per_minute: Keyword.get(api, :requests_per_minute, 600),
      domains_unverified: Keyword.get(reputation, :domains_unverified, 3),
      domains_verified: Keyword.get(reputation, :domains_verified, 50),
      refusals_before_throttle: Keyword.get(reputation, :refusals_before_throttle, 8)
    }
  end

  defp base_url(conn) do
    case Application.get_env(:email_provider, :public_base_url) do
      url when is_binary(url) -> String.trim_trailing(url, "/")
      _ -> "#{conn.scheme}://#{conn.host}#{port_suffix(conn)}"
    end
  end

  defp port_suffix(%{scheme: :http, port: 80}), do: ""
  defp port_suffix(%{scheme: :https, port: 443}), do: ""
  defp port_suffix(%{port: port}), do: ":#{port}"

  # The ladder as rows, so the template stays presentation and the meaning of
  # each rung is decided in one place.
  defp ladder do
    Warmup.stages()
    |> Enum.with_index(1)
    |> Enum.map(fn {stage, index} ->
      %{
        index: index,
        cap: format_cap(stage.daily_limit),
        rule: describe(stage.until)
      }
    end)
  end

  defp first_cap do
    case Warmup.stages() do
      [%{daily_limit: limit} | _] -> format_cap(limit)
      _ -> "unknown"
    end
  end

  defp format_cap(:unlimited), do: "unlimited"
  defp format_cap(n) when is_integer(n), do: delimit(n)

  defp describe(:never), do: "nothing; this is the last rung"
  defp describe({:sending_days, n}), do: "after sending on #{n} separate days"

  defp describe({:stage_volume, n}),
    do: "after #{delimit(n)} more messages sent while on this rung"

  defp describe({:lifetime_sent, n}), do: "at #{delimit(n)} messages lifetime"

  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
