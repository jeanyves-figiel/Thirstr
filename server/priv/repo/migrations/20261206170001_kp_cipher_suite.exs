defmodule Thirstr.Repo.Migrations.KpCipherSuite do
  use Ecto.Migration

  # EN-24 PQ-01 (#359): MLS key packages carry their ciphersuite (1 = X25519, 0xF00D = X-Wing).
  # Existing rows were all made by suite-1 apps. Expand-only.
  def change do
    alter table(:mls_key_packages) do
      add :cipher_suite, :integer, null: false, default: 1
    end

    create index(:mls_key_packages, [:profile_id, :device_id, :cipher_suite, :last_resort])
  end
end
