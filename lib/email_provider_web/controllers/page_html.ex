defmodule EmailProviderWeb.PageHTML do
  @moduledoc """
  The landing page.

  HEEx rather than a string: the page now carries code samples, a DNS zone, a
  warmup chart and a card for every article, and all of it is interpolated from
  the running service. Escaping that by hand is a bug waiting to happen, and the
  console already has a view layer to borrow.

  Everything on the page is rendered here rather than fetched: the code panels,
  the guide list and the warmup ladder are all in the HTML, so the page is whole
  with JavaScript switched off. `home.js` only narrows what is already there.

  The figures come from the service itself — the warmup rungs from
  `EmailProvider.Warmup`, the DNS hosts from `EmailProvider.Domains`, the tool
  names from the MCP catalog, the guides from `EmailProviderWeb.Articles` — so
  the page cannot drift from what the API actually does.
  """
  use EmailProviderWeb, :html

  embed_templates "page_html/*"

  @doc """
  The landing page, as a string.

  A string because the controller content-negotiates and sends the body itself;
  the same URL answers an agent with JSON.
  """
  def index(assigns) do
    assigns
    |> Map.put(:snippets, snippets(assigns))
    |> Map.put(:rungs, rungs(assigns.ladder))
    |> home()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  # -- the code workbench ---------------------------------------------------
  #
  # Four ways in, in the order someone meets them: get a key, point an agent at
  # it, send a message, or point existing mail software at the relay. Every
  # sample is the request this service really answers, with this host's name in
  # it, so it can be copied into a terminal as it stands.

  defp snippets(%{base_url: base_url, smtp_host: smtp_host, smtp_port: smtp_port}) do
    [
      %{
        id: "curl",
        label: "curl bootstrap",
        caption: "POST #{base_url}/v1/accounts — an account and an API key",
        flag: "No key needed",
        code: """
        curl -X POST #{base_url}/v1/accounts \\
          -d 'email=you@company.com' \\
          -d 'password=a sufficiently long password'\
        """
      },
      %{
        id: "mcp",
        label: "MCP config",
        caption: "POST #{base_url}/mcp — JSON-RPC 2.0 over HTTP",
        flag: "create_account needs no key",
        code: """
        {
          "mcpServers": {
            "agent-email-list": {
              "type": "http",
              "url": "#{base_url}/mcp"
            }
          }
        }\
        """
      },
      %{
        id: "mailgun",
        label: "Mailgun drop-in",
        caption: "POST #{base_url}/v3/:domain/messages — Mailgun-shaped",
        flag: "Needs a verified domain",
        code: """
        curl -X POST #{base_url}/v3/mail.yourcompany.com/messages \\
          --user 'api:KEY' \\
          -F from='Ada <ada@mail.yourcompany.com>' \\
          -F to=someone@elsewhere.com \\
          -F subject='Hello' \\
          -F text='Hello there.' \\
          -F o:testmode=yes\
        """
      },
      %{
        id: "smtp",
        label: "SMTP relay",
        caption: "Submission on port #{smtp_port}, STARTTLS",
        flag: "Password shown once",
        code: """
        SMTP_HOST=#{smtp_host}
        SMTP_PORT=#{smtp_port}
        SMTP_SECURITY=STARTTLS
        SMTP_USERNAME=postmaster@mail.yourcompany.com
        SMTP_PASSWORD=the smtp_password returned when the domain was added\
        """
      }
    ]
  end

  # -- the warmup chart -----------------------------------------------------
  #
  # The ladder is configuration, and a test can replace it with two rungs or
  # twelve, so the geometry is derived from however many there are rather than
  # drawn by hand. Heights are a schematic climb, not a scale: the rungs span
  # 10 a day to no limit at all, which no honest axis fits on one chart.

  @chart_left 24
  @chart_right 488
  @baseline 100
  @shortest 12
  @tallest 82

  defp rungs(ladder) do
    count = length(ladder)
    slot = (@chart_right - @chart_left) / max(count, 1)
    width = slot * 0.6

    Enum.map(ladder, fn rung ->
      index = rung.index - 1
      height = height_of(index, count)
      centre = @chart_left + slot * (index + 0.5)

      Map.merge(rung, %{
        x: round(centre - width / 2),
        y: round(@baseline - height),
        width: round(width),
        height: round(height),
        centre: round(centre),
        bar_label: bar_label(rung.cap),
        detail: "Rung #{rung.index} — #{cap_label(rung.cap)}. Graduates #{rung.rule}."
      })
    end)
  end

  defp height_of(_index, count) when count < 2, do: @tallest

  defp height_of(index, count) do
    @shortest + (@tallest - @shortest) * index / (count - 1)
  end

  defp cap_label("unlimited"), do: "no daily limit"
  defp cap_label(cap), do: "#{cap} a day"

  # Above the bar, where there is room for about nine characters.
  defp bar_label("unlimited"), do: "no limit"
  defp bar_label(cap), do: "#{cap}/day"

  @doc """
  The copy a reader needs for a DNS row, in one place.

  `dns_records/1` hands back the records a real domain would get, with the
  example domain's name in them, so the panel shows the shape of the thing
  rather than an invention.
  """
  def zone_text(records) do
    Enum.map_join(records, "\n", fn record ->
      "#{record.record_type}\t#{record.name}\t#{record.value}"
    end)
  end
end
