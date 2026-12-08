defmodule EmailProviderWeb.Chrome do
  @moduledoc """
  The header, the footer and the mark, for every page that has them.

  The landing page, the console and the articles are three different templates
  rendered three different ways, and before this they each had their own
  navigation and their own footer. One of them was always a little out of date.
  They share these instead.

  The maintainer's address and the repository live here too, so the page, the
  console footer and the JSON descriptor at `/` all quote the same two strings.
  """
  use EmailProviderWeb, :html

  @contact "me@LoganBesecker.com"
  @source "https://github.com/lbesecker195/AI-Agent-Email-List"

  @doc "Where to write."
  def contact, do: @contact

  @doc "Where the source is."
  def source, do: @source

  @doc """
  The mark: an envelope whose flap is also a terminal prompt.

  Drawn rather than loaded, so it is sharp at any size, costs no request, and
  carries no colour that is not already in the palette.
  """
  attr :size, :integer, default: 34

  def emblem(assigns) do
    ~H"""
    <svg
      width={@size}
      height={@size}
      viewBox="0 0 34 34"
      fill="none"
      xmlns="http://www.w3.org/2000/svg"
      aria-hidden="true"
    >
      <rect
        x="0.75"
        y="0.75"
        width="32.5"
        height="32.5"
        rx="6"
        fill="#f8fafc"
        stroke="#0f172a"
        stroke-width="1.5"
      />
      <path
        d="M6 10.5L17 18.5L28 10.5"
        stroke="#059669"
        stroke-width="1.75"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
      <rect x="6" y="10" width="22" height="14" rx="1.5" stroke="#0f172a" stroke-width="1.5" />
      <circle cx="25.5" cy="24.5" r="3" fill="#059669" />
    </svg>
    """
  end

  @doc """
  The sticky header.

  The navigation and the account actions are slots, because the three surfaces
  disagree about them and only about them: the landing page points at its own
  sections, an article points back at the service, and the console points at a
  signed-in person's domains.
  """
  attr :host, :string, default: nil
  attr :width, :string, default: "page", values: ["page", "text"]
  # The landing page's navigation is anchors into a page you can also just
  # scroll, so it folds away on a phone. The console's is the only way to reach
  # the other pages, so it never does.
  attr :nav_always, :boolean, default: false
  slot :nav
  slot :actions

  def masthead(assigns) do
    ~H"""
    <header class="masthead">
      <div class={["wrap", @width == "text" && "text"]}>
        <div class="masthead-left">
          <a class="brand" href="/">
            <.emblem />
            <span>
              <span class="brand-name">Agent Email List</span>
              <span :if={@host} class="brand-host">{@host}</span>
            </span>
          </a>

          <nav :if={@nav != []} class={["mainnav", @nav_always && "always"]} aria-label="Sections">
            {render_slot(@nav)}
          </nav>
        </div>

        <div :if={@actions != []} class="actions">
          {render_slot(@actions)}
        </div>
      </div>
    </header>
    """
  end

  @doc """
  The full footer, for the pages a stranger arrives on.

  It repeats the machine endpoints on purpose: an agent that scrolled to the
  bottom of an article should not have to go back to the top to find `/mcp`.
  """
  attr :host, :string, default: nil
  attr :width, :string, default: "page", values: ["page", "text"]

  def site_footer(assigns) do
    assigns = assign(assigns, contact: @contact, source: @source, year: Date.utc_today().year)

    ~H"""
    <footer class="site-footer">
      <div class={["wrap", @width == "text" && "text"]}>
        <div class="footer-grid">
          <div>
            <div class="footer-brand">
              <span class="dot"></span>
              <strong>Agent Email List</strong>
              <span :if={@host} class="host">{@host}</span>
            </div>
            <p>
              A Mailgun-shaped REST API and a free SMTP relay, built in Elixir and Phoenix
              for human engineers and for agents working on their own.
            </p>
            <p>
              <a href={@source}>Source, Apache 2.0</a>
            </p>
          </div>

          <div class="endpoints">
            <h2>For machines</h2>
            <ul>
              <li><a href="/mcp">POST /mcp — Model Context Protocol</a></li>
              <li><a href="/llms.txt">GET /llms.txt — the API, with live limits</a></li>
              <li><a href="/health">GET /health — liveness</a></li>
              <li><a href="/">GET / — service descriptor as JSON</a></li>
            </ul>
          </div>

          <div>
            <h2>Account</h2>
            <ul>
              <li><a class="go" href="/signup">Create an account →</a></li>
              <li><a href="/login">Sign in</a></li>
              <li><a href="/domains">Your domains</a></li>
              <li>
                Maintained by Logan Besecker
              </li>
              <li>
                <a class="mono" href={"mailto:#{@contact}"}>{@contact}</a>
              </li>
            </ul>
          </div>
        </div>

        <div class="footer-base">
          <p>© {@year} Agent Email List · Free email sending, no trial clock.</p>
          <p :if={@host}>SMTP submission: <span class="host">{@host}:587</span></p>
        </div>
      </div>
    </footer>
    """
  end

  @doc """
  The one-line footer, for the console.

  A signed-in person working through their domains does not need the marketing
  footer under every form.
  """
  def compact_footer(assigns) do
    assigns = assign(assigns, contact: @contact, source: @source)

    ~H"""
    <footer class="console-footer">
      <a href={@source}>Source</a>
      · <a href="/llms.txt">API</a>
      · <a href="/mcp">MCP</a>
      · <a href={"mailto:#{@contact}"}>{@contact}</a>
    </footer>
    """
  end
end
