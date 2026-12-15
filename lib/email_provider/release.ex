defmodule EmailProvider.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  @app :email_provider

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Let an existing account open the operator dashboard by signing in.

  Run on the server against the built release:

      bin/email_provider eval 'EmailProvider.Release.grant_admin("you@example.com")'

  The account has to exist already. Granting by email to an address nobody has
  registered yet would hand the dashboard to whoever signs up with it first, so
  that is refused rather than remembered for later.
  """
  def grant_admin(email), do: set_admin(email, true)

  @doc "Take the dashboard away from an account. The shared token is unaffected."
  def revoke_admin(email), do: set_admin(email, false)

  defp set_admin(email, admin?) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(EmailProvider.Repo, fn _repo ->
        EmailProvider.Accounts.set_admin_by_email(email, admin?)
      end)

    case result do
      {:ok, user} ->
        IO.puts("#{user.email}: admin #{if user.admin, do: "granted", else: "revoked"}")
        {:ok, user}

      {:error, :not_found} ->
        IO.puts(:stderr, "No account with that email. Sign up first, then grant.")
        {:error, :not_found}
    end
  end

  @doc """
  Decide, for every tracking hit already recorded, whether it was a person's.

  Run on the server against the built release:

      bin/email_provider eval 'EmailProvider.Release.reclassify_tracking()'

  Classification happens when a hit is recorded, so this is for the two cases
  where that is not enough: hits from before it existed, and hits whose
  verdict was drawn by a version of `EmailProvider.Delivery.Automated` that
  has since been improved. Every signal it reads - the user agent, and how
  long after delivery the hit arrived - is still on the event, which is why
  the verdict can be redrawn at all.

  Re-runnable, and only rewrites a verdict that actually changed, so running
  it twice is free. Prints what moved.
  """
  def reclassify_tracking do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(EmailProvider.Repo, fn _repo ->
        EmailProvider.Mail.reclassify_tracking_events()
      end)

    %{examined: examined, changed: changed, readers: readers, automated: automated} = result

    IO.puts("examined #{examined} hits, rewrote #{changed}")
    IO.puts("now: #{readers} from readers, #{automated} from machines")
    result
  end

  @doc """
  Say what retention would drop, without dropping any of it.

      bin/email_provider eval 'EmailProvider.Release.retention_dry_run()'

  Takes an optional age in days, so a different window can be weighed up
  before it is configured.
  """
  def retention_dry_run(days \\ nil) do
    report(&EmailProvider.Retention.dry_run/1, days, "would drop")
  end

  @doc """
  Drop the bodies of old outbound mail now, rather than waiting for the sweep.

      bin/email_provider eval 'EmailProvider.Release.prune_bodies()'

  Inbound mail is never touched. Rows survive with their recipients, subject,
  status, tags and `body_text`; `mime_raw` and `body_html` are what go.
  """
  def prune_bodies(days \\ nil) do
    report(&EmailProvider.Retention.prune/1, days, "dropped")
  end

  defp report(run, days, verb) do
    load_app()

    opts = if is_integer(days), do: [days: days], else: []

    {:ok, summary, _} =
      Ecto.Migrator.with_repo(EmailProvider.Repo, fn _repo -> run.(opts) end)

    IO.puts(
      "#{verb} bodies from #{summary.messages} outbound messages older than " <>
        "#{summary.days} days (before #{summary.cutoff})"
    )

    IO.puts("#{Float.round(summary.bytes / 1_048_576, 1)} MB of MIME and HTML")
    summary
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
