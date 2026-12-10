defmodule EmailProvider.Mail.Attachment do
  @moduledoc """
  A file a message was sent with.

  Only outbound mail has these rows. What a *received* message carried is read
  back out of `messages.mime_raw` by `EmailProvider.Mail.Attachments`, which is
  the arriving message itself and therefore cannot disagree with what the
  sender actually sent.

  The bytes live here rather than on `messages` because `messages` is read on
  every inbox page and every delivery attempt, and whole files have no business
  in a row that hot.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "message_attachments" do
    field :position, :integer
    field :filename, :string
    field :content_type, :string
    field :disposition, :string, default: "attachment"
    field :content_id, :string
    field :size, :integer
    field :data, :binary

    belongs_to :message, EmailProvider.Mail.Message

    timestamps(updated_at: false)
  end

  @doc false
  def changeset(struct, attrs) do
    struct
    |> cast(attrs, [
      :message_id,
      :position,
      :filename,
      :content_type,
      :disposition,
      :content_id,
      :size,
      :data
    ])
    |> validate_required([:message_id, :position, :filename, :content_type, :size, :data])
    |> validate_inclusion(:disposition, ["attachment", "inline"])
  end
end
