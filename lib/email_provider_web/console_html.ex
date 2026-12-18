defmodule EmailProviderWeb.ConsoleHTML do
  @moduledoc """
  Every page a person sees.

  HEEx rather than strings, because these templates render addresses, domain
  names and subject lines. All of that came from a customer, and `~H` escapes it
  on the way out; string interpolation would put the burden on whoever edits the
  page next to remember.
  """
  use EmailProviderWeb, :html

  # Available to every template here: the message view asks it how to show an
  # attachment, and the answers belong next to the parsing rather than in HEEx.
  alias EmailProvider.Mail.Attachments

  embed_templates "console_html/*"

  @doc """
  A percentage for the page, or a dash when there is no rate to show.

  `nil` means nothing was delivered, which is not a rate of nought: a domain
  that has sent nothing has no open rate, and printing 0.0% to somebody who
  set their domain up an hour ago reads as a fault rather than an absence.
  """
  def rate(nil), do: "—"
  def rate(percentage), do: :erlang.float_to_binary(percentage, decimals: 1) <> "%"

  @doc """
  A row's denominator, beside its total when the two differ.

  A rate divides by the mail that carried the instrument, not by everything
  delivered: a message sent without a pixel can never record an open, and
  counting it only drags the rate down. Where every message was instrumented
  the two numbers are the same and only one is worth printing.
  """
  def measured(same, same), do: Integer.to_string(same)
  def measured(measured, delivered), do: "#{measured} of #{delivered}"

  @doc """
  What became of the mail on a row that did not arrive, or an empty string.

  Three ways a send can miss: screening refused it before it ever reached a
  queue, a delivery attempt failed, or it is still on its way. Only the ones
  that happened are named, because `0 failed · 0 refused · 0 in flight`
  against every row that simply worked is noise obscuring the handful of rows
  where something went wrong.
  """
  def shortfall(row) do
    [{row.failed, "failed"}, {row.rejected, "refused"}, {row.in_flight, "in flight"}]
    |> Enum.filter(fn {count, _word} -> count > 0 end)
    |> Enum.map_join(" · ", fn {count, word} -> "#{count} #{word}" end)
  end

  @doc """
  A link to one box of the inbox, carrying the search term with it.

  Built here rather than in the template because a URL assembled out of
  interpolated fragments in HEEx is where an unescaped query string goes
  wrong; `URI.encode_query/1` is the whole point of this function.
  """
  def box_url(box, query, mailbox \\ ""), do: messages_url(box, query, mailbox, 1)

  @doc "A link to a page of the current box, search and mailbox."
  def page_url(box, query, mailbox, page), do: messages_url(box, query, mailbox, page)

  defp messages_url(box, query, mailbox, page) do
    params =
      [box: box]
      |> then(fn p -> if query in [nil, ""], do: p, else: p ++ [q: query] end)
      |> then(fn p -> if mailbox in [nil, ""], do: p, else: p ++ [mailbox: mailbox] end)
      |> then(fn p -> if page > 1, do: p ++ [page: page], else: p end)

    "/messages?" <> URI.encode_query(params)
  end

  @doc "Names the mailbox being read, for the sentence above the list."
  def scope_suffix({:mailbox, mailbox}), do: " in #{mailbox.local_part}@#{mailbox.domain.name}"
  def scope_suffix({:domain, domain}), do: " on #{domain.name}"

  def scope_suffix({:unclaimed, domain}),
    do: " on #{domain.name} that no mailbox claims"

  def scope_suffix(_none), do: ""

  @doc "Names the box in a sentence, or says nothing when every box is shown."
  def box_suffix("inbox"), do: " in your inbox"
  def box_suffix("sent"), do: " you have sent"
  def box_suffix(_all), do: ""

  @doc """
  The shared chrome.

  The navigation only appears for a signed-in visitor, so the login and signup
  pages are not cluttered with links that would bounce them straight back.
  """
  attr :title, :string, required: true
  attr :current_user, :map, default: nil
  attr :active, :atom, default: nil
  attr :flash, :map, default: %{}
  slot :inner_block, required: true

  def layout(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>{@title} — Agent Email List</title>
        <link rel="preconnect" href="https://fonts.googleapis.com" />
        <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin="" />
        <link
          rel="stylesheet"
          href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500;600&display=swap"
        />
        <link rel="stylesheet" href="/site.css" />
        <link rel="stylesheet" href="/console.css" />
        <EmailProviderWeb.AnalyticsTag.script />
      </head>
      <body>
        <EmailProviderWeb.Chrome.masthead width="text" nav_always>
          <:nav :if={@current_user}>
            <a href="/domains" aria-current={@active == :domains && "page"}>Domains</a>
            <a href="/send" aria-current={@active == :send && "page"}>Send</a>
            <a href="/messages" aria-current={@active == :messages && "page"}>Messages</a>
            <a href="/account" aria-current={@active == :account && "page"}>Account</a>
            <a :if={EmailProvider.Accounts.admin?(@current_user)} href="/admin">Admin</a>
          </:nav>
          <:nav :if={is_nil(@current_user)}>
            <a href="/llms.txt">API</a>
            <a href="/#guides">Guides</a>
          </:nav>
          <:actions>
            <form :if={@current_user} action="/logout" method="post">
              <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
              <button class="link" type="submit">Sign out</button>
            </form>
            <a :if={is_nil(@current_user)} class="btn btn-plain" href="/login">Sign in</a>
            <a :if={is_nil(@current_user)} class="btn" href="/signup">Create an account</a>
          </:actions>
        </EmailProviderWeb.Chrome.masthead>

        <main>
          <p :if={Phoenix.Flash.get(@flash, :error)} class="flash error">
            {Phoenix.Flash.get(@flash, :error)}
          </p>
          <p :if={Phoenix.Flash.get(@flash, :info)} class="flash info">
            {Phoenix.Flash.get(@flash, :info)}
          </p>
          {render_slot(@inner_block)}
        </main>

        <EmailProviderWeb.Chrome.compact_footer />
      </body>
    </html>
    """
  end

  @doc "Where a domain has got to, as a checklist rather than a status word."
  attr :domain, :map, required: true

  def progress(assigns) do
    ~H"""
    <ol class="steps">
      <li class="done">Domain added</li>
      <li class={if @domain.spf_verified_at, do: "done"}>
        SPF record published
      </li>
      <li class={if @domain.dkim_verified_at, do: "done"}>
        DKIM record published
      </li>
      <li class={if @domain.state == "active", do: "done"}>
        Verified, and able to send
      </li>
    </ol>
    """
  end
end
