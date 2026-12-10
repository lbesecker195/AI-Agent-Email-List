defmodule EmailProvider.Repo.Migrations.CreateMessageAttachments do
  use Ecto.Migration

  @moduledoc """
  What a sent message carried.

  A separate table rather than a column on `messages` for one reason: size.
  These rows hold whole files, and `messages` is read on every inbox page and
  every delivery attempt. Keeping bytes out of that row means listing a
  hundred messages does not drag a hundred PDFs out of the database.

  Received mail is not stored here. Its parts are read back out of
  `messages.mime_raw`, which is the message exactly as it arrived and is
  already a faithful copy — a second one would only be able to disagree
  with it.
  """

  def change do
    create table(:message_attachments, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false

      # Where it goes in the message, so the wire copy and the console agree
      # on an order and a download URL can name one.
      add :position, :integer, null: false

      add :filename, :string, null: false
      add :content_type, :string, null: false

      # "attachment" or "inline". An inline part is referenced from the body
      # by its content id and is not offered as a separate file.
      add :disposition, :string, null: false, default: "attachment"
      add :content_id, :string

      add :size, :integer, null: false
      add :data, :binary, null: false

      timestamps(updated_at: false)
    end

    create index(:message_attachments, [:message_id])
    create unique_index(:message_attachments, [:message_id, :position])
  end
end
