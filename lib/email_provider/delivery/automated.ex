defmodule EmailProvider.Delivery.Automated do
  @fast_seconds 120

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

    * **A declared bot.** Some fetchers announce themselves inside an
      otherwise browser-shaped string - Google's image proxy, Microsoft's
      link checkers, the mail-security vendors. Matching on the name is
      exact and cheap, and the ones that bother to say so deserve to be
      believed.

    * **An incoherent user agent.** A string that contradicts itself: two
      `Mozilla/` tokens in one string, or a legacy `Edge/` token beside a
      modern `Chrome/`, when Edge moved to Chromium - and to the `Edg/`
      token - at version 79. Seen in the wild as
      `Chrome/125.0.6422.60 ... Edge/12.246`. Also two `Mozilla/` tokens, or a
      bare `Mozilla/5.0` with no platform at all. No shipping browser emits
      either. Both are what a scanner's string-concatenation looks like.

    * **Instant.** A hit within #{@fast_seconds} seconds of the message being
      delivered. A person cannot be notified, look, decide and have their
      client fetch the pixel that fast, and certainly not for every message
      in a campaign. This is the signal that catches the fleets which
      pretend to be a current browser, and the only one that does.

  The threshold is a judgment and the first thing to revisit if these numbers
  ever look wrong. Measured against 415 hits on a live campaign: the machine
  clusters sit at 2-6 seconds (image prefetch), 31-93 seconds (link
  detonation) and a tight band around an hour (a second scanning pass), each
  one hit per recipient from dozens of addresses. The hits that look like
  people - diverse clients, several per message, no clustering - run from
  1,867 to 9,353 seconds. Nothing arrived between 93 and 1,867, so two
  minutes sits in open ground rather than on a line.

  The hour-late scanners are caught by their user agents instead, which is
  why that list and this window have to work together: neither is sufficient,
  and a machine that waits an hour cannot be told from a person by timing at
  all.

  It will still misread the rare person who opens within two minutes - and
  their client, previewing a message they have not read, is arguably not an
  opener either.
  """

  @bots ~w(
    bot crawler spider scanner preview proxy fetcher validator monitor
    googleimageproxy yahoomailproxy safelinks urldefense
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
  @spec classify(String.t() | nil, number() | nil) :: :reader | {:automated, reason()}
  def classify(user_agent, latency \\ nil)

  def classify(user_agent, latency) do
    cond do
      blank?(user_agent) -> {:automated, :no_user_agent}
      not browser_shaped?(user_agent) -> {:automated, :not_a_mail_client}
      declared_bot?(user_agent) -> {:automated, :declared_bot}
      malformed?(user_agent) -> {:automated, :malformed_user_agent}
      instant?(latency) -> {:automated, :instant}
      true -> :reader
    end
  end

  @doc "True when the hit was not a person's."
  @spec automated?(String.t() | nil, number() | nil) :: boolean()
  def automated?(user_agent, latency \\ nil) do
    match?({:automated, _}, classify(user_agent, latency))
  end

  @doc "The window inside which a hit cannot have been a person's, in seconds."
  @spec fast_seconds() :: pos_integer()
  def fast_seconds, do: @fast_seconds

  @doc """
  The two payload keys a classified hit carries.

  `automated` is what every consumer reads, the webhook receivers included.
  `automated-reason` is for us, when a number needs explaining.
  """
  @spec payload(String.t() | nil, number() | nil) :: map()
  def payload(user_agent, latency \\ nil) do
    case classify(user_agent, latency) do
      :reader -> %{"automated" => false}
      {:automated, reason} -> %{"automated" => true, "automated-reason" => to_string(reason)}
    end
  end

  defp blank?(nil), do: true
  defp blank?(ua) when is_binary(ua), do: String.trim(ua) == ""

  defp browser_shaped?(ua), do: String.starts_with?(ua, "Mozilla/")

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
