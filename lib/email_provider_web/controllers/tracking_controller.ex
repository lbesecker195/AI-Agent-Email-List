defmodule EmailProviderWeb.TrackingController do
  @moduledoc """
  The two endpoints a tracked message points at.

  Unauthenticated, because the caller is a recipient's mail client or the
  image proxy in front of it, and nothing in the URL but an opaque token,
  because a URL ends up in the logs of every proxy between the reader and us.
  See `EmailProvider.Delivery.Tracking` for the token scheme and for what is
  never tracked.

  ## What a hit records

  The payload on an `opened` or `clicked` event, and therefore on the webhook
  that fires for it, is:

    * `user-agent` — the string the fetching client sent. This is the useful
      half of a hit: it is the difference between a mail client rendering the
      message and a proxy prefetching it, and it is the sender's own recipient
      rather than a third party.
    * `client-hash` — a keyed hash of the connecting address, never the
      address. Enough to tell one reader coming back from several readers
      arriving; not enough for us, or for a customer's webhook receiver, to
      hold where somebody was.
    * `url`, on a click — the destination, taken from the stored message.
    * `automated` — whether this hit was a machine's rather than a person's,
      decided by `EmailProvider.Delivery.Automated` from the user agent above
      and, for an open only, how long after delivery the hit arrived. The single most useful
      field on the event for anybody computing a rate, because most business
      mail is fetched by a security gateway before its recipient ever sees
      it.
    * `automated-reason` — which signal decided that, for when a number needs
      explaining. Absent on a reader's hit.

  Deliberately absent: the raw address, and any geolocation derived from it.
  Mailgun sends both. We do not have a source for location that is better
  than a guess, and an address is the one field here that would turn an
  engagement statistic into a record of where a person was reading their mail.

  ## A token that does not verify

  The pixel answers 200 with the GIF regardless, and records nothing. Two
  reasons: a 404 renders as a broken-image icon in a customer's email, which
  is a visible defect in their mail caused by our bookkeeping; and answering
  differently would tell whoever is asking which tokens are real.

  The click endpoint answers 404. The destination lives inside the token, so
  without one that verifies there is nowhere to send the reader, and taking a
  destination from the request instead is how a tracking redirect becomes an
  open redirect. The same 404 covers a token that no longer verifies because
  `SECRET_KEY_BASE` was rotated.

  ## A token in the wrong hands

  Neither endpoint authenticates, so a token somebody lifted out of a message
  is a request we will answer as often as it is made. An open is recorded once
  per message however often the pixel is fetched, which settles that side;
  clicks are capped per message per hour by `Mail.record_click/3`, so one link
  cannot be turned into unbounded POSTs at a customer's webhook endpoint. Past
  the cap the reader is still redirected — only the bookkeeping stops.
  """
  use EmailProviderWeb, :controller

  alias EmailProvider.Delivery.{Automated, Tracking}
  alias EmailProvider.Mail
  alias EmailProviderWeb.Plugs.SignupLimit

  def open(conn, params) do
    with {:ok, id} <- Tracking.verify_open(params["token"]),
         {:ok, message} <- Mail.tracked_message(id) do
      Mail.record_open(message, payload(conn, message, :open))
    end

    conn
    |> put_resp_content_type("image/gif", nil)
    |> no_store()
    |> send_resp(200, Tracking.pixel())
  end

  def click(conn, params) do
    with {:ok, id, index} <- Tracking.verify_click(params["token"]),
         {:ok, message} <- Mail.tracked_message(id),
         {:ok, url} <- Tracking.destination(message, index) do
      Mail.record_click(message, url, payload(conn, message, :click))

      conn
      |> no_store()
      |> redirect(external: url)
    else
      _ -> not_found(conn)
    end
  end

  defp payload(conn, message, kind) do
    user_agent = conn |> get_req_header("user-agent") |> List.first()

    %{
      "user-agent" => user_agent,
      "client-hash" => conn |> SignupLimit.client_ip() |> Tracking.client_hash()
    }
    |> Map.merge(Automated.payload(user_agent, latency(message), kind))
  end

  # Seconds between the message being delivered and this hit. nil when we have
  # no delivery time to measure from, which `Automated` reads as unknown
  # rather than as fast.
  defp latency(%{delivered_at: %DateTime{} = delivered_at}) do
    DateTime.diff(DateTime.utc_now(), delivered_at)
  end

  defp latency(_message), do: nil

  # A cached pixel is a hit we never see and a cached redirect is a click we
  # never see, so neither may be stored anywhere on the way.
  defp no_store(conn) do
    conn
    |> put_resp_header("cache-control", "no-store, no-cache, must-revalidate, private")
    |> put_resp_header("pragma", "no-cache")
  end

  defp not_found(conn) do
    conn
    |> put_resp_content_type("text/plain", nil)
    |> no_store()
    |> send_resp(404, "This link could not be verified.\n")
  end
end
