defmodule EmailProvider.Repo.Migrations.TrackOpensAndClicksByDefault do
  use Ecto.Migration

  @moduledoc """
  Tracking becomes the default a domain is created with, and every domain that
  exists is switched on.

  Switching existing domains is deliberate, not a side effect. Until now there
  was no way to turn tracking on at all — no console control and a `false`
  default — so no domain is off because somebody chose off. Leaving them as
  they are would mean the rate a customer can now see on their own domain page
  reads nought forever, which looks like a broken statistic rather than an
  unused feature.

  It is reversible per domain: the console has a switch, and
  `PUT /v3/domains/:domain` takes `tracking_opens` and `tracking_clicks`.
  """

  def up do
    alter table(:domains) do
      modify :tracking_opens, :boolean, null: false, default: true
      modify :tracking_clicks, :boolean, null: false, default: true
    end

    execute "UPDATE domains SET tracking_opens = true, tracking_clicks = true"
  end

  def down do
    alter table(:domains) do
      modify :tracking_opens, :boolean, null: false, default: false
      modify :tracking_clicks, :boolean, null: false, default: false
    end

    # Deliberately not switching domains back off: by the time this runs, a
    # customer may have chosen tracking for themselves, and a rollback of a
    # default should not overwrite a choice.
  end
end
