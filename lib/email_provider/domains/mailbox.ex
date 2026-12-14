defmodule EmailProvider.Domains.Mailbox do
  @moduledoc """
  One address on a domain, declared by its owner.

  A mailbox is a row of its own rather than a string derived from the mail,
  so that it can later carry things of its own — a sign-in, an API key, a
  forwarding rule — without the mail having to be re-sorted. For now it is
  only a name: which messages belong to it is decided by matching addresses
  at read time, so declaring a mailbox after mail has arrived still finds
  that mail.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias EmailProvider.Domains.Domain

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "mailboxes" do
    field :local_part, :string
    field :label, :string

    belongs_to :domain, Domain

    timestamps(type: :utc_datetime_usec)
  end

  # Deliberately narrower than RFC 5321 allows: no quoted strings, no
  # backslashes. Anything that needs those is not a mailbox somebody types
  # into a form, and allowing them here would mean escaping them everywhere
  # a mailbox address is later compared or displayed.
  @local_part ~r/^[a-z0-9]([a-z0-9._%+-]*[a-z0-9])?$/

  @doc false
  def changeset(mailbox, attrs) do
    mailbox
    |> cast(attrs, [:local_part, :label])
    |> update_change(:local_part, &normalise/1)
    |> validate_required([:local_part])
    |> validate_length(:local_part, max: 64)
    |> validate_length(:label, max: 120)
    |> validate_format(:local_part, @local_part,
      message: "may use letters, digits, and . _ % + - between them, and is stored in lower case"
    )
    |> unique_constraint([:domain_id, :local_part],
      message: "is already a mailbox on this domain"
    )
  end

  defp normalise(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalise(value), do: value

  @doc "The whole address this mailbox receives at."
  def address(%__MODULE__{local_part: local_part, domain: %Domain{name: name}}),
    do: local_part <> "@" <> name

  def address(%__MODULE__{local_part: local_part}, %Domain{name: name}),
    do: local_part <> "@" <> name
end
