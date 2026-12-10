defmodule EmailProvider.Delivery.Tracking do
  @moduledoc """
  Open and click tracking: the token scheme, and the rewrite that puts it into
  an outbound message on its way to the wire.

  ## Nothing is tracked unless it was asked for

  `tracking_opens` and `tracking_clicks` are false on a new domain and false on
  a message that says nothing about them, and every function here is a no-op
  for a message whose flag is not `true`. There is no deployment switch that
  turns tracking on for everybody, which is the point: an operator cannot
  decide to start watching a customer's recipients on that customer's behalf.

  Four more things are never tracked, whatever the flags say:

    * **A message with no HTML part.** A pixel needs somewhere to live and a
      link needs an anchor around it; rewriting text/plain would mean editing
      prose, and a bare tracking URL pasted into someone's signature is both
      ugly and obvious.
    * ~~A raw-MIME send.~~ No longer an exception, and the reason it was one
      is worth keeping: `/messages.mime` hands us bytes the caller composed
      and DKIM signs exactly what we emit. A customer who turned tracking on
      for their domain, though, got `delivered` and nothing else for every
      message sent that way - the flags were honoured on one path and
      silently ignored on the other, which is worse than either answer.
      `EmailProvider.Delivery.RawMime` resolves it by replacing one leaf
      part: the HTML body comes back base64 with its
      `Content-Transfer-Encoding` set to match, and every other byte,
      boundary, part and header is the caller's own.
    * **Inbound mail.** Checked explicitly on `direction` rather than left to
      the fact that only the send path renders MIME, because that fact is a
      property of today's call graph and this is a property we want to hold.
    * **The stored message.** The rewrite happens in `Mime.parts/2` at render
      time and the row in `messages` keeps the sender's original HTML. So the
      console shows the real links, and the pixel the console would otherwise
      load is one that was never written into anything the console can read.

  That last one squares this with the console's own stance. The message view
  sandboxes a body and sends no referrer precisely so that *other* people's
  tracking pixels learn nothing when a customer reads their mail here. Our
  pixel exists only in the copy that went out, so reading a tracked message in
  our own console cannot report an open — which is the behaviour that stance
  implies, not an exception to it.

  ## Tokens

  A token is `Plug.Crypto.encrypt/4` over the message id — the raw sixteen
  bytes, not the hyphenated string — keyed with the deployment's
  `secret_key_base`, the same key `EmailProvider.Analytics` hashes its
  identifiers with. So a token is AES-GCM ciphertext: opaque, tamper-evident,
  meaningless in any other deployment, and unguessable without the key.

  A stored token column was the alternative. Encryption won because the token
  needs no row of its own, cannot drift out of step with the message, and
  costs one key derivation per process rather than an index lookup per hit —
  and because a column would have to be generated for every message ever sent,
  including the overwhelming majority that are not tracked at all.

  The price is that rotating `SECRET_KEY_BASE` invalidates every token already
  in somebody's inbox. Links in mail already sent stop working, and opens stop
  being counted for it. That is the right trade for a key rotation, which is a
  deliberate act, but it is worth knowing before doing one.

  Click tokens carry a position rather than a URL: the Nth http(s) link of the
  message as stored. The destination is resolved by running `links/1` over
  `body_html` again at redirect time, which keeps tokens short and means the
  destination is always the link that was actually in the mail. Nothing about
  the destination comes from the request, so this endpoint cannot be aimed:
  it is not an open redirect, it is a redirect to a link the sender wrote.

  ## What a hit records

  The event payload is deliberately thin — see `EmailProviderWeb.TrackingController`.
  No recipient address goes in a tracking URL; a URL is written into the logs
  of every proxy between the reader and us, and the token is the whole point.
  """

  alias EmailProvider.Delivery.RawMime

  # Separate salts, so an open token cannot be replayed at the click endpoint
  # or the other way about.
  @open_salt "mail.tracking.open"
  @click_salt "mail.tracking.click"

  # A 1x1 transparent GIF, 43 bytes. GIF rather than PNG because every mail
  # client that renders an image at all renders this one.
  @pixel Base.decode64!("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")

  # Any anchor tag, and the href inside one. Two passes rather than one
  # expression, so the offset arithmetic stays readable.
  @anchor ~r/<a\b[^>]*>/i
  @href ~r/\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i
  @body_close ~r/<\/body\s*>/i

  @doc "The pixel bytes the open endpoint serves."
  def pixel, do: @pixel

  @doc """
  Apply tracking to an outbound HTML body, honouring the message's own flags.

  Returns the body unchanged unless a flag is `true`, and unchanged for
  anything in the "never tracked" list above. Links are rewritten before the
  pixel goes in, so the positions a click token refers to are positions in the
  sender's original HTML and not in anything we added.
  """
  def apply_to(html, message)

  def apply_to(html, message) when is_binary(html) and html != "" do
    if outbound?(message) do
      html
      |> rewrite_links(message)
      |> inject_pixel(message)
    else
      html
    end
  end

  def apply_to(html, _message), do: html

  defp outbound?(message), do: Map.get(message, :direction) == "outbound"

  @doc """
  The http(s) anchors of an HTML body, in document order.

  Each entry carries the href exactly as it appears, where it appears, and the
  tag it came from. `:index` is the position a click token stores, so this has
  to stay a pure function of the body: the render path numbers the links and
  the redirect path resolves one by re-running this over the stored message,
  and the two must agree. Anchors without an href are skipped and do not
  consume a position.
  """
  def links(html) when is_binary(html) do
    @anchor
    |> Regex.scan(html, return: :index)
    |> Enum.flat_map(fn [{tag_at, tag_length}] ->
      tag = binary_part(html, tag_at, tag_length)

      case href_span(tag) do
        nil ->
          []

        {at, length} ->
          [%{url: binary_part(tag, at, length), at: tag_at + at, length: length, tag: tag}]
      end
    end)
    |> Enum.with_index()
    |> Enum.map(fn {link, index} -> Map.put(link, :index, index) end)
  end

  def links(_html), do: []

  # With return: :index an alternation branch that did not participate comes
  # back as {-1, 0}; the one that matched is the first with a real offset.
  defp href_span(tag) do
    case Regex.run(@href, tag, return: :index) do
      nil -> nil
      [_whole | groups] -> Enum.find(groups, fn {at, _length} -> at >= 0 end)
    end
  end

  @doc """
  Where a click token points: the link at that position in the message as
  stored, re-checked against the same rules that decided to rewrite it.

  Re-checking matters because the rules can change. A link that today's code
  would not have rewritten is not one we are willing to send a reader to on
  the strength of a token minted by an older version of these rules.
  """
  def destination(message, index) when is_integer(index) and index >= 0 do
    case message |> html_of() |> links() |> Enum.at(index) do
      nil ->
        :error

      link ->
        url = unescape(link.url)

        if trackable?(link) and http?(url), do: {:ok, url}, else: :error
    end
  end

  def destination(_message, _index), do: :error

  @doc """
  Whether instrumenting this message would do anything: outbound, with at
  least one flag on.

  Exposed because the raw-MIME path has to decide whether taking a message
  apart is worth it before it starts, rather than parsing half a megabyte to
  discover that every rewrite below is a no-op.
  """
  def wanted?(message) do
    outbound?(message) and
      (Map.get(message, :tracking_clicks) == true or
         Map.get(message, :tracking_opens) == true)
  end

  # The body the rewrite ran over, whichever way the message was sent. A raw
  # send keeps its bytes in `mime_raw` and leaves `body_html` empty, and a
  # click token carries nothing but a position, so this has to answer with the
  # same string the render path numbered or every click resolves to the wrong
  # link.
  defp html_of(%{body_html: html}) when is_binary(html) and html != "", do: html

  defp html_of(%{mime_raw: raw}) when is_binary(raw) and raw != "" do
    case RawMime.html(raw) do
      {:ok, html} -> html
      :error -> nil
    end
  end

  defp html_of(_message), do: nil

  @doc "Mint the open token for a message."
  def open_token(%{id: id}), do: mint(@open_salt, Ecto.UUID.dump!(id))

  @doc "Mint the click token for the link at `index` of a message."
  def click_token(%{id: id}, index), do: mint(@click_salt, {Ecto.UUID.dump!(id), index})

  @doc "The absolute URL of a message's open pixel."
  def open_url(message), do: base_url() <> "/o/" <> open_token(message)

  @doc "The absolute URL that stands in for the link at `index` of a message."
  def click_url(message, index), do: base_url() <> "/c/" <> click_token(message, index)

  @doc """
  The message id an open token carries, or `:error` for anything that does not
  decrypt — forged, truncated, minted for the click endpoint, or signed with a
  secret this deployment no longer holds.
  """
  def verify_open(token) do
    with {:ok, raw} <- decrypt(@open_salt, token),
         {:ok, id} <- load_uuid(raw) do
      {:ok, id}
    else
      _ -> :error
    end
  end

  @doc "The message id and link position a click token carries, or `:error`."
  def verify_click(token) do
    with {:ok, {raw, index}} <- decrypt(@click_salt, token),
         true <- is_integer(index),
         {:ok, id} <- load_uuid(raw) do
      {:ok, id, index}
    else
      _ -> :error
    end
  end

  @doc """
  A keyed hash of a client address, or nil.

  Hashed rather than stored for the same reason `Analytics` hashes what it
  reports: it answers "was this the same reader coming back" without us, or a
  customer's webhook receiver, ever holding somebody's address.
  """
  def client_hash(address) when is_binary(address) and address != "" do
    :hmac
    |> :crypto.mac(:sha256, secret(), "tracking:" <> address)
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  def client_hash(_address), do: nil

  # -- internals -------------------------------------------------------------

  defp rewrite_links(html, %{tracking_clicks: true} = message) do
    html
    |> links()
    |> Enum.filter(&trackable?/1)
    # From the end backwards, so an earlier replacement cannot move the offsets
    # of the ones still to come.
    |> Enum.reverse()
    |> Enum.reduce(html, fn link, acc ->
      splice(acc, link.at, link.length, click_url(message, link.index))
    end)
  end

  defp rewrite_links(html, _message), do: html

  defp inject_pixel(html, %{tracking_opens: true} = message) do
    # No display:none. A hidden image is the first thing an image blocker
    # declines to fetch, and an image that is never fetched records nothing.
    tag =
      ~s(<img src="#{open_url(message)}" alt="" width="1" height="1" ) <>
        ~s(style="border:0;width:1px;height:1px" />)

    case Regex.run(@body_close, html, return: :index) do
      [{at, _length} | _] -> splice(html, at, 0, tag)
      _ -> html <> tag
    end
  end

  defp inject_pixel(html, _message), do: html

  # Every http(s) link is rewritten once the sender has asked for click
  # tracking, with two exceptions:
  #
  #   * an anchor carrying `data-no-track`, the per-link escape hatch;
  #   * anything that looks like an unsubscribe link. Breaking one of those is
  #     a compliance problem rather than a missing statistic, and a token that
  #     stops verifying after a key rotation would break exactly the link a
  #     recipient is least able to work around.
  #
  # mailto:, tel:, cid:, data: and in-document anchors fall out of the http(s)
  # test rather than being listed.
  defp trackable?(%{url: url, tag: tag}) do
    http?(url) and not String.contains?(String.downcase(tag), "data-no-track") and
      not String.contains?(String.downcase(url), "unsubscribe")
  end

  defp http?(url) do
    down = String.downcase(url)
    String.starts_with?(down, "http://") or String.starts_with?(down, "https://")
  end

  defp splice(binary, at, length, value) do
    tail_at = at + length

    binary_part(binary, 0, at) <>
      value <> binary_part(binary, tail_at, byte_size(binary) - tail_at)
  end

  # An href lives in an attribute, so its ampersands arrive escaped and a
  # Location header needs them back. `&amp;` goes last: undoing it first would
  # turn `&amp;lt;` into a `<`.
  defp unescape(url) do
    url
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
  end

  defp mint(salt, payload) do
    # No expiry. A link in a message somebody kept has to keep working, and an
    # open counted late is still an open; the only thing that retires a token
    # is rotating the key it was minted with.
    Plug.Crypto.encrypt(secret(), salt, payload, max_age: :infinity)
  end

  defp decrypt(salt, token) when is_binary(token) and token != "" do
    Plug.Crypto.decrypt(secret(), salt, token)
  end

  defp decrypt(_salt, _token), do: :error

  defp load_uuid(raw) when is_binary(raw), do: Ecto.UUID.load(raw)
  defp load_uuid(_raw), do: :error

  defp secret do
    Application.get_env(:email_provider, EmailProviderWeb.Endpoint)[:secret_key_base] || ""
  end

  defp base_url do
    case Application.get_env(:email_provider, :public_base_url) do
      url when is_binary(url) -> String.trim_trailing(url, "/")
      _ -> EmailProviderWeb.Endpoint.url()
    end
  end
end
