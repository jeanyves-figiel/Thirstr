defmodule Thirstr.Repo.Migrations.RecoveryPqKey do
  use Ecto.Migration

  # EN-24 PQ-08 (#359, D-28 Q4): hybrid recovery sign-in. ML-DSA-65 public key (1952 B) next to
  # the Ed25519 one; when set, sign-in needs both signatures. Nullable: older keys stay Ed25519-only
  # until the phone adds its ML-DSA key. Expand-only.
  def change do
    alter table(:account_recovery) do
      add :pq_public_key, :binary
    end
  end
end
