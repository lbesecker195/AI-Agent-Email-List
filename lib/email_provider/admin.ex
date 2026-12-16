defmodule EmailProvider.Admin do
  @moduledoc """
  Service-wide counts for the operator's dashboard.

  Every figure here spans all accounts, which is the whole point and also the
  reason this module is only ever reached through the admin token. Nothing in
  here is scoped to a customer.

  Counts are gathered with aggregate queries using `FILTER`, so each group is a
  single pass over the table rather than one query per number. The tables that
  grow without limit are `messages` and `events`, and both are indexed on
  `(domain_id, inserted_at)`; when a full count of those starts to hurt, the
  answer is a periodically refreshed summary table rather than a slower query.
  """

  import Ecto.Query, warn: false

  alias EmailProvider.Repo
  alias EmailProvider.Accounts.{ApiKey, User}
  alias EmailProvider.Domains.Domain
  alias EmailProvider.Mail.{Event, Message}
  alias EmailProvider.Profiles.Profile
  alias EmailProvider.Suppressions.Suppression

  @doc "Everything the dashboard shows, in one call."
  def overview do
    %{
      generated_at: DateTime.utc_now(),
      accounts: accounts(),
      domains: domains(),
      messages: messages(),
      suppressions: suppressions(),
      moderation: moderation(),
      warmup: warmup(),
      events: events(),
      busiest_domains: busiest_domains(),
      recent_accounts: recent_accounts()
    }
  end

  defp ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

  def accounts do
    week = ago(7)
    month = ago(30)

    Repo.one(
      from u in User,
        select: %{
          total: count(u.id),
          active: filter(count(u.id), u.status == "active"),
          suspended: filter(count(u.id), u.status == "suspended"),
          new_this_week: filter(count(u.id), u.inserted_at >= ^week),
          new_this_month: filter(count(u.id), u.inserted_at >= ^month)
        }
    )
    |> Map.put(:api_keys, Repo.one(from k in ApiKey, where: k.kind == "api", select: count(k.id)))
    |> Map.put(
      :with_profiles,
      Repo.one(from p in Profile, where: p.version > 0, select: count(p.id))
    )
  end

  def domains do
    week = ago(7)

    Repo.one(
      from d in Domain,
        select: %{
          total: count(d.id),
          active: filter(count(d.id), d.state == "active"),
          unverified: filter(count(d.id), d.state == "unverified"),
          disabled: filter(count(d.id), d.state == "disabled"),
          new_this_week: filter(count(d.id), d.inserted_at >= ^week),
          # A domain that has sent at least once, which is a better measure of
          # adoption than one that was merely added.
          has_sent: filter(count(d.id), d.lifetime_sent > 0)
        }
    )
  end

  def messages do
    day = hours_ago(24)
    week = ago(7)

    Repo.one(
      from m in Message,
        select: %{
          total: count(m.id),
          outbound: filter(count(m.id), m.direction == "outbound"),
          inbound: filter(count(m.id), m.direction == "inbound"),
          queued: filter(count(m.id), m.status == "queued"),
          scheduled: filter(count(m.id), m.status == "scheduled"),
          sent: filter(count(m.id), m.status == "sent"),
          delivered: filter(count(m.id), not is_nil(m.delivered_at)),
          failed: filter(count(m.id), m.status == "failed"),
          test_mode: filter(count(m.id), m.test_mode == true),
          last_24h: filter(count(m.id), m.inserted_at >= ^day),
          last_7d: filter(count(m.id), m.inserted_at >= ^week),
          inbox: filter(count(m.id), m.folder == "inbox"),
          spam: filter(count(m.id), m.folder == "spam")
        }
    )
  end

  def suppressions do
    Repo.one(
      from s in Suppression,
        select: %{
          total: count(s.id),
          bounces: filter(count(s.id), s.type == "bounce"),
          unsubscribes: filter(count(s.id), s.type == "unsubscribe"),
          complaints: filter(count(s.id), s.type == "complaint")
        }
    )
  end

  @doc """
  What content screening has done.

  Note what is missing: outbound messages refused by screening are not counted,
  because they are never stored. `Mail.send_message/3` returns the refusal before
  it persists anything, so a blocked message leaves no row and no event. That
  makes "how much are we refusing" unanswerable, which for a moderation
  dashboard is the most interesting question of the lot.
  """
  def moderation do
    Repo.one(
      from m in Message,
        select: %{
          screened: filter(count(m.id), not is_nil(m.moderation_checked_at)),
          unscreened: filter(count(m.id), is_nil(m.moderation_checked_at)),
          flagged: filter(count(m.id), m.moderation_flagged == true),
          filed_spam: filter(count(m.id), m.moderation_action == "filed_spam")
        }
    )
    |> Map.put(:outbound_refusals_recorded, false)
  end

  @doc "How domains are spread across the warmup ladder."
  def warmup do
    Repo.all(from d in Domain, where: d.state == "active")
    |> Enum.group_by(fn domain ->
      {index, stage} = EmailProvider.Warmup.current_stage(domain)
      {index, stage.daily_limit}
    end)
    |> Enum.map(fn {{index, limit}, domains} ->
      %{
        stage: index,
        daily_limit: if(limit == :unlimited, do: "unlimited", else: limit),
        domains: length(domains)
      }
    end)
    |> Enum.sort_by(& &1.stage)
  end

  def events do
    from(e in Event, group_by: e.type, select: {e.type, count(e.id)})
    |> Repo.all()
    |> Map.new()
  end

  @doc "The domains moving the most mail, which is where any problem will show first."
  def busiest_domains(limit \\ 10) do
    Repo.all(
      from d in Domain,
        left_join: m in Message,
        on: m.domain_id == d.id,
        group_by: [d.id, d.name, d.state, d.lifetime_sent],
        order_by: [desc: count(m.id)],
        limit: ^limit,
        select: %{
          name: d.name,
          state: d.state,
          lifetime_sent: d.lifetime_sent,
          messages: count(m.id),
          inbound: filter(count(m.id), m.direction == "inbound")
        }
    )
  end

  @doc """
  Every registered domain, with the mail it has moved, its daily average and
  how much of that mail was opened and clicked.

  "Sent" is outbound messages accepted for delivery, test mode excluded: a
  test-mode message runs the pipeline but never leaves, so counting it would
  flatter a domain that has only ever been tried out. One message to several
  recipients counts once — this is a count of messages, not of envelopes,
  which is what the warmup ladder's `lifetime_sent` measures instead.

  The averages are over every calendar day since the domain was added, the day
  it was added included, so a domain added today divides by one rather than by
  zero, and a domain that went quiet a month ago drifts down rather than
  holding its old rate.

  Open and click rates are against *delivered* mail, not against everything
  accepted: a message the receiver never took cannot be opened, and dividing by
  it would read as an engagement problem when the real problem is delivery.
  Both are `nil` rather than `0.0` for a domain with nothing delivered, because
  no opens out of no mail is not a nought per cent open rate.

  They divide by delivered mail **that carried the instrument**, which is
  narrower still: `Tracking` writes no pixel into a message sent without
  `tracking_opens` and rewrites no links without `tracking_clicks`, so that
  mail could never have been measured and counting it only drags the rate
  down. A domain that sent everything untracked therefore shows no rate at
  all, where it used to show nought per cent and read as mail nobody wanted.

  One grouped pass over `messages`, like `busiest_domains/1`, and unbounded on
  purpose: the point of this view is that nothing is left off it.
  """
  def domain_activity(today \\ Date.utc_today()) do
    engaged = engagement()

    Repo.all(
      from d in Domain,
        join: u in User,
        on: u.id == d.user_id,
        left_join: m in Message,
        on: m.domain_id == d.id,
        group_by: [d.id, u.id],
        order_by: [desc: count(m.id), asc: d.name],
        select: %{
          id: d.id,
          name: d.name,
          state: d.state,
          owner: u.email,
          added: d.inserted_at,
          sent: filter(count(m.id), m.direction == "outbound" and m.test_mode == false),
          delivered:
            filter(
              count(m.id),
              m.direction == "outbound" and m.test_mode == false and not is_nil(m.delivered_at)
            ),
          opens_measured:
            filter(
              count(m.id),
              m.direction == "outbound" and m.test_mode == false and
                not is_nil(m.delivered_at) and m.tracking_opens == true
            ),
          clicks_measured:
            filter(
              count(m.id),
              m.direction == "outbound" and m.test_mode == false and
                not is_nil(m.delivered_at) and m.tracking_clicks == true
            ),
          received: filter(count(m.id), m.direction == "inbound"),
          test_mode: filter(count(m.id), m.test_mode == true),
          last_message_at: max(m.inserted_at)
        }
    )
    |> Enum.map(fn row ->
      days = max(Date.diff(today, DateTime.to_date(row.added)) + 1, 1)
      %{opened: opened, clicked: clicked} = Map.get(engaged, row.id, %{opened: 0, clicked: 0})

      Map.merge(row, %{
        days: days,
        sent_per_day: Float.round(row.sent / days, 2),
        received_per_day: Float.round(row.received / days, 2),
        opened: opened,
        clicked: clicked,
        open_rate: rate(opened, row.opens_measured),
        click_rate: rate(clicked, row.clicks_measured)
      })
    end)
  end

  # Opens and clicks are counted in their own pass rather than joined into the
  # one above: an event join multiplies the message rows, and every count on
  # the row would silently inflate by however many events each message has.
  #
  # Counted by distinct message, so a recipient who opens the same mail six
  # times is one open. A rate is the share of mail that was opened, and if
  # repeat opens counted it could pass 100% and stop being a rate at all.
  #
  # Joined back to `messages` so the numerator and the denominator describe the
  # same mail: an event against a test-mode or inbound message cannot count
  # toward a rate whose denominator is outbound mail that was delivered.
  defp engagement do
    Repo.all(
      from e in Event,
        join: m in Message,
        on: m.id == e.message_id,
        where:
          e.type in ["opened", "clicked"] and m.direction == "outbound" and
            m.test_mode == false,
        group_by: e.domain_id,
        select: %{
          domain_id: e.domain_id,
          opened: filter(count(e.message_id, :distinct), e.type == "opened"),
          clicked: filter(count(e.message_id, :distinct), e.type == "clicked")
        }
    )
    |> Map.new(&{&1.domain_id, &1})
  end

  # Unknown, not nought: a domain with nothing delivered has no rate to report,
  # and the dashboard shows a dash for it rather than a flat 0% that reads as
  # mail nobody opened.
  defp rate(_count, 0), do: nil
  defp rate(count, delivered), do: Float.round(count * 100 / delivered, 1)

  @doc "Newest accounts, with what they have actually done."
  def recent_accounts(limit \\ 15) do
    Repo.all(
      from u in User,
        left_join: d in Domain,
        on: d.user_id == u.id,
        group_by: [u.id, u.email, u.status, u.inserted_at],
        order_by: [desc: u.inserted_at],
        limit: ^limit,
        select: %{
          email: u.email,
          status: u.status,
          joined: u.inserted_at,
          domains: count(d.id)
        }
    )
  end
end
