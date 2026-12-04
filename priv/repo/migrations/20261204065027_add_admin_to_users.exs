defmodule EmailProvider.Repo.Migrations.AddAdminToUsers do
  use Ecto.Migration

  # Whether an account may open the operator dashboard. False for everyone,
  # including every existing account: admin is granted one account at a time
  # with `EmailProvider.Release.grant_admin/1`, never inferred.
  def change do
    alter table(:users) do
      add :admin, :boolean, null: false, default: false
    end
  end
end
