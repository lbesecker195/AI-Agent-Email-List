defmodule EmailProvider.Delivery.Automated do
  @fast_seconds 30

  @moduledoc """
  Whether a tracking hit came from a person or from a machine on their behalf.

  Most mail to a business address is fetched twice: once by the security
  gateway in front of the mailbox, which follows every link and loads every
  image to decide whether the message is safe, and later by the recipient, if
  they open it at all. Both fetches hit the same pixel with the same token. A
  sender who is not told the difference reads the gateway's diligence as
  interest: the measured open rate on a cold campaign through corporate
  mailboxes can be several times the real one, and the links the gateway
  followed look like a reader working through the message.

  So each hit is classified when it is recorded, and the verdict is stored
  beside the evidence it was drawn from. Classification is deliberately not
  destructive: the user agent and the timing stay on the event, so a line
  drawn wrongly here can be redrawn later with `EmailProvider.Release.reclassify_tracking/0`
  rather than relitigated against data we no longer hold.

  ## The signals, in the order they are tried

    * **No user agent.** Every mail client and every browser sends one. A hit
      without one is something hand-rolled.

    * **Not a mail client.** A real client's user agent begins `Mozilla/`,
      an inheritance nothing has been willing to break for thirty years. A
      string that does not is a library: `curl`, `okhttp`, `Go-http-client`,
      our own campaign runner.

    * **A display-time image proxy, which is a reader.** Gmail and Yahoo
      do not let a sender's server see the recipient: they fetch every
      image themselves, through `ggpht.com GoogleImageProxy` or
      `YahooMailProxy`, and serve a cached copy. The fetch happens when the
      message is *displayed*, so it is the recipient opening their mail,
      one step removed. It was on the bot list below, which meant no open
      from Gmail or Google Workspace could ever be a reader's - and on a
      business list that is most of them. The caching means we see it once
      however often they reopen, which costs nothing: the rate counts
      distinct messages.

      This is checked before the bot list, and the timing rule below still
      applies to it, so a proxy fetch inside the window is still a machine.

    * **A declared bot.** Some fetchers announce themselves inside an
      otherwise browser-shaped string - Microsoft's link checkers, the
      mail-security vendors, the crawlers. Matching on the name is exact
      and cheap, and the ones that bother to say so deserve to be
      believed.

    * **An incoherent user agent.** A string that contradicts itself: two
      `Mozilla/` tokens in one string, or a legacy `Edge/` token beside a
      modern `Chrome/`, when Edge moved to Chromium - and to the `Edg/`
      token - at version 79. Seen in the wild as
      `Chrome/125.0.6422.60 ... Edge/12.246`. Also two `Mozilla/` tokens, or a
      bare `Mozilla/5.0` with no platform at all. No shipping browser emits
      either. Both are what a scanner's string-concatenation looks like.

    * **Instant, and only for an open.** A pixel fetched within
      #{@fast_seconds} seconds of delivery was fetched by the gateway, not by
      a person who was notified, looked and decided. This catches the fleets
      that pretend to be a current browser, and it is the only signal that
      does.

      It is deliberately not applied to a click, which is the correction
      this module most needed. A click is a deliberate act, and people
      perform it promptly: measured against 274 clicks, the ones arriving
      inside two minutes came from 86 recipients at 1.7 clicks each, on 14
      different Chrome builds, and *from the same egress addresses as the
      gateway that had prefetched the images* - which is where the recipient
      sits. The ones arriving an hour later came from 14 recipients at 8.4
      clicks each, under 34 different user agents, from addresses with no
      relation to the recipient's network at all.

      So for clicks the timing says close to the opposite of what it says
      for opens: fast is a person at their desk, slow is a sandbox working
      through every link. Treating a quick click as machine traffic
      discarded most of the real ones.

  The window is a judgment and the first thing to revisit if these numbers
  ever look wrong. Measured against 496 hits on a live campaign, image
  prefetch arrives in 2 to 6 seconds, which is what thirty seconds is drawn
  around. A wider window was tried and withdrawn: at two minutes it swept up
  the clicks of 86 real recipients, which is how the mistake was found.

  Timing cannot catch the machines that wait. A sandbox detonating links an
  hour after delivery looks, in time alone, exactly like somebody reading
  their mail after lunch; what gives it away is its user agent, how many
  links it follows, and that it reaches us from a network with no relation
  to the recipient's. The first of those is checked above. The other two are
  aggregates rather than properties of one hit, so they belong in a report
  and not in this function - and until they exist, this module undercounts
  the slow machines and says so rather than pretending otherwise.
  """

  # Fetched when the recipient displays the message, not when it arrives, so
  # the hit is a person's. Checked ahead of @bots, which would otherwise
  # condemn all of them on the bare word `proxy`.
  @display_proxies ~w(googleimageproxy ggpht yahoomailproxy)

  @bots ~w(
    bot crawler spider scanner preview proxy fetcher validator monitor
    safelinks urldefense
    mimecast proofpoint barracuda forcepoint fireeye trendmicro symantec
    messagelabs sophos cloudmark spamtitan virustotal appengine-google
    curl wget okhttp headlesschrome phantomjs
    python-requests python-urllib go-http-client apache-httpclient java/
  )

  @type reason ::
          :no_user_agent
          | :not_a_mail_client
          | :declared_bot
          | :malformed_user_agent
          | :instant

  @doc """
  `:reader`, or `{:automated, reason}`.

  `latency` is seconds between delivery and the hit, or nil when the message
  has no delivery time yet - an open can beat its own delivery confirmation,
  and an unknown latency is not a fast one.
  """
  @spec classify(String.t() | nil, number() | nil, :open | :click) ::
          :reader | {:automated, reason()}
  def classify(user_agent, latency \\ nil, kind \\ :open)

  def classify(user_agent, latency, kind) do
    cond do
      blank?(user_agent) -> {:automated, :no_user_agent}
      not browser_shaped?(user_agent) -> {:automated, :not_a_mail_client}
      display_proxy?(user_agent) -> on_timing(latency, kind)
      declared_bot?(user_agent) -> {:automated, :declared_bot}
      malformed?(user_agent) -> {:automated, :malformed_user_agent}
      true -> on_timing(latency, kind)
    end
  end

  defp on_timing(latency, :open) do
    if instant?(latency), do: {:automated, :instant}, else: :reader
  end

  defp on_timing(_latency, :click), do: :reader

  @doc "True when the hit was not a person's."
  @spec automated?(String.t() | nil, number() | nil, :open | :click) :: boolean()
  def automated?(user_agent, latency \\ nil, kind \\ :open) do
    match?({:automated, _}, classify(user_agent, latency, kind))
  end

  @doc "The window inside which a hit cannot have been a person's, in seconds."
  @spec fast_seconds() :: pos_integer()
  def fast_seconds, do: @fast_seconds

  @doc """
  The two payload keys a classified hit carries.

  `automated` is what every consumer reads, the webhook receivers included.
  `automated-reason` is for us, when a number needs explaining.
  """
  @spec payload(String.t() | nil, number() | nil, :open | :click) :: map()
  def payload(user_agent, latency \\ nil, kind \\ :open) do
    case classify(user_agent, latency, kind) do
      :reader -> %{"automated" => false}
      {:automated, reason} -> %{"automated" => true, "automated-reason" => to_string(reason)}
    end
  end

  defp blank?(nil), do: true
  defp blank?(ua) when is_binary(ua), do: String.trim(ua) == ""

  defp browser_shaped?(ua), do: String.starts_with?(ua, "Mozilla/")

  defp display_proxy?(ua) do
    down = String.downcase(ua)
    Enum.any?(@display_proxies, &String.contains?(down, &1))
  end

  defp declared_bot?(ua) do
    down = String.downcase(ua)

    # `(+http://...)` is the convention a crawler uses to say where to
    # complain about it. Anything polite enough to carry one is telling us
    # exactly what it is.
    String.contains?(down, "(+http") or Enum.any?(@bots, &String.contains?(down, &1))
  end

  defp malformed?(ua) do
    String.trim(ua) == "Mozilla/5.0" or count_tokens(ua, "Mozilla/") > 1 or
      legacy_edge_with_chromium?(ua)
  end

  # Edge became Chromium at 79 and took the `Edg/` token with it, so a legacy
  # `Edge/` beside a Chrome newer than that is a string no browser has ever
  # emitted.
  defp legacy_edge_with_chromium?(ua) do
    with [_, edge] <- Regex.run(~r{Edge/(\d+)}, ua),
         [_, chrome] <- Regex.run(~r{Chrome/(\d+)}, ua) do
      String.to_integer(edge) < 79 and String.to_integer(chrome) >= 79
    else
      _ -> false
    end
  end

  defp count_tokens(ua, token), do: length(String.split(ua, token)) - 1

  defp instant?(nil), do: false
  defp instant?(latency) when is_number(latency), do: latency >= 0 and latency <= @fast_seconds
end
