defmodule Thirstr.PQ do
  @moduledoc """
  Post-quantum primitives from OTP `crypto` (EN-24, docs/spec/post-quantum.md).

  Needs OTP ≥ 28.1 built against OpenSSL ≥ 3.5 (release image: Debian trixie, PQ-05). Every
  function answers `false` / `{:error, :unsupported}` instead of raising when the runtime lacks
  them, so a wrong base image fails closed (sign-in refused), never open.
  """

  @doc "True when this runtime has ML-DSA-65 (signatures) and ML-KEM-768 (key exchange)."
  def available?, do: :mldsa65 in supports(:public_keys) and :mlkem768 in supports(:kems)

  @doc "What OTP crypto reports (for the health check and test failures)."
  def info,
    do: %{lib: :crypto.info_lib(), public_keys: supports(:public_keys), kems: supports(:kems)}

  # `kems` exists from OTP 28.1 on; older runtimes raise
  defp supports(kind) do
    :crypto.supports(kind)
  rescue
    _ -> []
  end

  @mldsa65_pub 1952
  @mldsa65_sig 3309

  @doc "Sizes of a raw ML-DSA-65 public key and signature (FIPS 204)."
  def mldsa65_sizes, do: %{public_key: @mldsa65_pub, signature: @mldsa65_sig}

  @doc "Verifies a pure ML-DSA-65 signature (FIPS 204, empty context) over `msg`."
  def verify_mldsa65(msg, sig, pub)
      when is_binary(msg) and byte_size(sig) == @mldsa65_sig and byte_size(pub) == @mldsa65_pub do
    available?() and :crypto.verify(:mldsa65, :none, msg, sig, pub)
  rescue
    _ -> false
  end

  def verify_mldsa65(_, _, _), do: false
end
