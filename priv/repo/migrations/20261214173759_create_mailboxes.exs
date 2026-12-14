defmodule EmailProvider.Repo.Migrations.CreateMailboxes do
  use Ecto.Migration

  def change do
    create table(:mailboxes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :domain_id, references(:domains, type: :binary_id, on_delete: :delete_all), null: false

      # The part before the @. Stored lowercased: a local part is treated as
      # case-insensitive by every mail server worth the name, and two
      # mailboxes differing only in case would be a trap rather than a
      # feature.
      add :local_part, :string, null: false
      add :label, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:mailboxes, [:domain_id])
    create unique_index(:mailboxes, [:domain_id, :local_part])
  end
end
