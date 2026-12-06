defmodule Thirstr.Repo.Migrations.ServerKeysAlg do
  use Ecto.Migration

  # EN-24 PQ-06 crypto agility (#359): every server key names its algorithm, and a replaced key is
  # kept (retired_at) until what it signed has lapsed, so an algorithm change is a new row, never a
  # silent swap. Expand-only: nullable columns, existing rows backfilled.
  def change do
    alter table(:server_keys) do
      add :alg, :string
      add :retired_at, :utc_datetime_usec
    end

    execute(
      "UPDATE server_keys SET alg = CASE name WHEN 'verify_rsa' THEN 'rsa-fdh-3072-sha384' WHEN 'vapid' THEN 'es256' END WHERE alg IS NULL",
      ""
    )
  end
end
