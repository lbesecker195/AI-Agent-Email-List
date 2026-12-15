defmodule EmailProvider.Retention do
  @moduledoc """
  Drops the bodies of old outbound mail, so the send log stops growing.

  Every message sent through here keeps its full MIME, and a sender with a
  rich creative makes that expensive: one customer's weekday newsletter is
  477 KB a message across 17,000 messages a week, which is 8.4 GB a week in
  one table. `messages` is 1,828 MB of an 1,855 MB database. Nothing read
  it after delivery and nothing pruned it, so the only question was which
  month the disk filled in.

  Three decisions worth stating, because each is a thing not done:

  * **Inbound is never touched.** Outbound is a log of what we sent; inbound
    is somebody's mailbox. Deleting the second to save space is deleting
    their mail, so retention is scoped to `direction == "outbound"` and
    there is deliberately no setting that widens it.

  * **Rows are kept, bodies are dropped.** Recipients, subject, status,
    tags and timestamps are what reporting and support actually read, and
    they cost nothing. `body_text` stays too: 20 MB against 1,650 MB of
    MIME, so a readable record of every send survives for one percent of
    the price. Only `mime_raw` and `body_html` go.

  * **Only finished mail.** A queued or scheduled message still needs its
    MIME to be sent at all. The terminal statuses are listed rather than
    the live ones excluded, so a status added later is left alone until
    somebody decides it is safe to prune.

  Postgres will not hand the freed space back to the filesystem without a
  `VACUUM FULL` and the exclusive lock that comes with it. Autovacuum does
  reclaim the dead TOAST tuples for reuse, which is what stops the growth;
  shrinking the file is a separate, deliberate piece of maintenance.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias EmailProvider.Mail.Message
  alias EmailProvider.Repo

  @default_days 30
  @default_batch 2_000
  # Terminal states. A queued or scheduled message still needs its bytes.
  @prunable ~w(sent failed rejected)

  @sweep_every :timer.hours(6)
  # Not at boot: a release restart should serve requests before it starts
  # rewriting a 1.8 GB table.
  @first_sweep :timer.minutes(5)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Prune now, returning what was done.

  `%{messages: n, bytes: n, cutoff: naive_datetime, batches: n, dry_run: bool}`
  where `bytes` is the MIME and HTML length that stopped being stored.

  Options: `:days`, `:batch`, `:dry_run`.
  """
  def prune(opts \\ []) do
    days = Keyword.get(opts, :days, days())
    batch = Keyword.get(opts, :batch, config(:batch, @default_batch))
    dry_run? = Keyword.get(opts, :dry_run, false)
    cutoff = cutoff(days)

    summary = %{
      messages: 0,
      bytes: 0,
      batches: 0,
      cutoff: cutoff,
      days: days,
      dry_run: dry_run?
    }

    if dry_run? do
      {count, bytes} = weigh(cutoff, batch)
      %{summary | messages: count, bytes: bytes, batches: 0}
    else
      sweep(cutoff, batch, summary)
    end
  end

  @doc "What pruning would reclaim, touching nothing."
  def dry_run(opts \\ []), do: prune(Keyword.put(opts, :dry_run, true))

  @doc "Days of outbound bodies kept. Configured, or #{@default_days}."
  def days, do: config(:days, @default_days)

  @doc "Whether the periodic sweep runs. Pruning by hand always works."
  def enabled?, do: config(:enabled, true)

  # -- the sweep ----------------------------------------------------------

  defp sweep(cutoff, batch, summary) do
    case prune_batch(cutoff, batch) do
      {0, _bytes} ->
        summary

      {count, bytes} ->
        sweep(cutoff, batch, %{
          summary
          | messages: summary.messages + count,
            bytes: summary.bytes + bytes,
            batches: summary.batches + 1
        })
    end
  end

  defp prune_batch(cutoff, batch) do
    ids = Repo.all(from m in prunable(cutoff), select: m.id, limit: ^batch)

    case ids do
      [] ->
        {0, 0}

      ids ->
        bytes =
          Repo.one(
            from m in Message,
              where: m.id in ^ids,
              select:
                fragment(
                  "coalesce(sum(length(coalesce(?, '')) + length(coalesce(?, ''))), 0)",
                  m.mime_raw,
                  m.body_html
                )
          ) || 0

        {count, _} =
          Repo.update_all(
            from(m in Message, where: m.id in ^ids),
            set: [mime_raw: nil, body_html: nil]
          )

        {count, bytes}
    end
  end

  defp weigh(cutoff, _batch) do
    row =
      Repo.one(
        from m in prunable(cutoff),
          select: %{
            count: count(m.id),
            bytes:
              fragment(
                "coalesce(sum(length(coalesce(?, '')) + length(coalesce(?, ''))), 0)",
                m.mime_raw,
                m.body_html
              )
          }
      )

    {row[:count] || 0, row[:bytes] || 0}
  end

  # Outbound only, finished only, and only rows that still hold something.
  defp prunable(cutoff) do
    from m in Message,
      where: m.direction == "outbound",
      where: m.status in @prunable,
      where: fragment("coalesce(?, ?)", m.sent_at, m.inserted_at) < ^cutoff,
      where:
        fragment("coalesce(?, '') <> ''", m.mime_raw) or
          fragment("coalesce(?, '') <> ''", m.body_html)
  end

  defp cutoff(days) do
    DateTime.utc_now()
    |> DateTime.add(-days * 86_400, :second)
    |> DateTime.to_naive()
    |> NaiveDateTime.truncate(:second)
  end

  # -- the periodic runner -------------------------------------------------

  @impl true
  def init(_opts) do
    schedule(@first_sweep)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    if enabled?() do
      run_and_log()
    end

    schedule(@sweep_every)
    {:noreply, state}
  end

  @impl true
  def handle_info(_other, state), do: {:noreply, state}

  defp run_and_log do
    case prune() do
      %{messages: 0} ->
        :ok

      %{messages: count, bytes: bytes, days: days} ->
        Logger.info(
          "retention: dropped bodies from #{count} outbound messages " <>
            "older than #{days} days, #{div(bytes, 1024 * 1024)} MB"
        )
    end
  rescue
    error ->
      # A failed sweep is not worth taking the node down for: the disk has
      # whatever slack it had an hour ago and the next sweep tries again.
      Logger.error("retention sweep failed: #{Exception.message(error)}")
  end

  defp schedule(after_ms), do: Process.send_after(self(), :sweep, after_ms)

  defp config(key, default) do
    :email_provider
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end
end
