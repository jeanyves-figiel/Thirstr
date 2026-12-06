defmodule Thirstr.Recovery do
  @moduledoc """
  F-01 R-01.7 recovery phrase + sealed backup (#25).

  The phone turns 12 BIP-39 words into an Ed25519 sign-in key and an AES vault key. We store only
  the Ed25519 public key and the vault ciphertext; we never see the words or either secret key.
  Sign-in = Ed25519 signature over `"thirstr-recovery:" <> challenge` (single use, 120 s).

  EN-24 PQ-08 (D-28 Q4): hybrid. The phone also derives an ML-DSA-65 key (from the vault key, so
  phones with the words on already can add it without asking for them) and we store its public
  key. Once an account has one, sign-in needs **both** signatures over the same message: safe while
  either Ed25519 or ML-DSA holds, so a future quantum computer that forges Ed25519 is not enough.
  """
  import Ecto.Query
  alias Thirstr.{Accounts, Repo, Valkey}
  alias Thirstr.Accounts.{Account, Device}

  @ttl 120
  @vault_max 1_048_576
  @prefix "thirstr-recovery:"

  defmodule Key do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:account_id, :binary_id, autogenerate: false}
    @timestamps_opts [type: :utc_datetime_usec]

    schema "account_recovery" do
      field :public_key, :binary
      field :pq_public_key, :binary
      field :vault, :binary
      field :vault_updated_at, :utc_datetime_usec
      timestamps()
    end
  end

  def status(%Account{id: id}) do
    case Repo.get(Key, id) do
      nil -> %{on: false, since: nil, backup_at: nil, pq: false}
      k -> %{on: true, since: k.inserted_at, backup_at: k.vault_updated_at, pq: !!k.pq_public_key}
    end
  end

  @doc "Turn on or make new words: replaces the key and drops the old backup."
  def put_key(%Account{id: id} = a, %{"public_key" => pk} = p) do
    case {unb64(pk), pq_key(p["pq_public_key"])} do
      {_, :error} ->
        {:error, {:validation, %{pq_public_key: ["must be 1952 bytes"]}}}

      {{:ok, <<_::binary-32>> = pub}, {:ok, pq}} ->
        # R-01.15: the chat backup was sealed with the old words; the phone uploads a new one.
        Thirstr.ChatBackup.delete(a)

        Repo.insert!(%Key{account_id: id, public_key: pub, pq_public_key: pq},
          on_conflict: [
            set: [
              public_key: pub,
              pq_public_key: pq,
              vault: nil,
              vault_updated_at: nil,
              inserted_at: DateTime.utc_now(),
              updated_at: DateTime.utc_now()
            ]
          ],
          conflict_target: :account_id
        )

        {:ok, status(a)}

      {{:ok, _}, _} ->
        {:error, {:validation, %{public_key: ["must be 32 bytes"]}}}

      _ ->
        {:error, {:validation, %{public_key: ["invalid"]}}}
    end
  rescue
    Ecto.ConstraintError -> {:error, {:conflict_code, "key_in_use", "Make new words"}}
  end

  def put_key(_, _), do: {:error, {:validation, %{public_key: ["required"]}}}

  @doc """
  PQ-08 upgrade: adds the ML-DSA-65 public key to recovery that is already on (no new words, the
  backup stays). Only once: a key that already has one is changed by "Make new words" (put_key).
  """
  def put_pq_key(%Account{id: id} = a, %{"pq_public_key" => v}) do
    with {:ok, pq} when is_binary(pq) <- pq_key(v),
         {1, _} <-
           Repo.update_all(
             from(k in Key, where: k.account_id == ^id and is_nil(k.pq_public_key)),
             set: [pq_public_key: pq, updated_at: DateTime.utc_now()]
           ) do
      {:ok, status(a)}
    else
      {0, _} ->
        case Repo.get(Key, id) do
          nil -> {:error, {:conflict_code, "recovery_off", "Turn on the recovery phrase first"}}
          _ -> {:error, {:conflict_code, "pq_key_set", "Make new words to change it"}}
        end

      _ ->
        {:error, {:validation, %{pq_public_key: ["must be 1952 bytes"]}}}
    end
  end

  def put_pq_key(_, _), do: {:error, {:validation, %{pq_public_key: ["required"]}}}

  # nil → {:ok, nil} (Ed25519-only key, older app); 1952 raw bytes → {:ok, key}; else :error
  defp pq_key(nil), do: {:ok, nil}

  defp pq_key(v) do
    size = Thirstr.PQ.mldsa65_sizes().public_key

    case unb64(v) do
      {:ok, <<_::binary-size(size)>> = k} -> {:ok, k}
      _ -> :error
    end
  end

  def delete(%Account{id: id} = a) do
    Thirstr.ChatBackup.delete(a)
    Repo.delete_all(from(k in Key, where: k.account_id == ^id))
    :ok
  end

  def put_vault(%Account{id: id} = a, %{"vault" => v}) do
    with {:ok, bin} <- unb64(v),
         true <- byte_size(bin) <= @vault_max || {:error, :too_big},
         {1, _} <-
           Repo.update_all(from(k in Key, where: k.account_id == ^id),
             set: [vault: bin, vault_updated_at: DateTime.utc_now()]
           ) do
      {:ok, status(a)}
    else
      {0, _} -> {:error, {:conflict_code, "recovery_off", "Turn on the recovery phrase first"}}
      {:error, :too_big} -> {:error, {:validation, %{vault: ["max 1 MB"]}}}
      _ -> {:error, {:validation, %{vault: ["invalid"]}}}
    end
  end

  def put_vault(_, _), do: {:error, {:validation, %{vault: ["required"]}}}

  def get_vault(%Account{id: id}) do
    case Repo.get(Key, id) do
      %Key{vault: v, vault_updated_at: at} when is_binary(v) ->
        {:ok, %{vault: Base.encode64(v), updated_at: at}}

      _ ->
        {:error, :not_found}
    end
  end

  # --- sign-in

  def options do
    c = :crypto.strong_rand_bytes(32)
    id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    Valkey.put_term("recov:" <> id, c, @ttl)
    {:ok, %{challenge_id: id, challenge: Base.url_encode64(c, padding: false), expires_in: @ttl}}
  end

  @doc "Verifies the signature; returns the account. Every failure is the same error."
  def verify(%{"challenge_id" => cid, "public_key" => pk, "signature" => sig} = p)
      when is_binary(cid) do
    with c when is_binary(c) <- Valkey.take_term("recov:" <> cid),
         msg = @prefix <> Base.url_encode64(c, padding: false),
         {:ok, <<_::binary-32>> = pub} <- unb64(pk),
         {:ok, <<_::binary-64>> = s} <- unb64(sig),
         %Key{account_id: aid} = key <- Repo.get_by(Key, public_key: pub),
         true <- :crypto.verify(:eddsa, :none, msg, s, [pub, :ed25519]),
         true <- pq_ok?(key, msg, p["pq_signature"]),
         %Account{} = a <- Accounts.get_account(aid) do
      {:ok, a}
    else
      _ -> {:error, :recovery_invalid}
    end
  end

  def verify(_), do: {:error, :recovery_invalid}

  # PQ-08: a key with an ML-DSA half needs its signature too (hybrid AND); Ed25519-only keys don't.
  defp pq_ok?(%Key{pq_public_key: nil}, _msg, _sig), do: true

  defp pq_ok?(%Key{pq_public_key: pq}, msg, sig) when is_binary(sig) do
    case unb64(sig) do
      {:ok, s} -> Thirstr.PQ.verify_mldsa65(msg, s, pq)
      _ -> false
    end
  end

  defp pq_ok?(_, _, _), do: false

  @doc "After a recovery sign-in: every other device of the account is signed out (lost or stolen)."
  def sign_out_others(%Account{id: aid}, keep_device_id) do
    Repo.delete_all(from(d in Device, where: d.account_id == ^aid and d.id != ^keep_device_id))
    :ok
  end

  defp unb64(s) when is_binary(s) do
    s = s |> String.replace("+", "-") |> String.replace("/", "_") |> String.trim_trailing("=")

    case Base.url_decode64(s, padding: false) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, :malformed}
    end
  end

  defp unb64(_), do: {:error, :malformed}
end
