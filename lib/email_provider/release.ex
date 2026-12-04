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

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
