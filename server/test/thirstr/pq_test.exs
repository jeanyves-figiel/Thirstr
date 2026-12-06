defmodule Thirstr.PQTest do
  use ExUnit.Case, async: true

  # EN-24 PQ-05: the CI / release toolchain (OTP 28, OpenSSL 3.5) must have ML-DSA and ML-KEM.
  test "runtime has ML-DSA-65 and ML-KEM-768" do
    assert Thirstr.PQ.available?(),
           "OTP crypto lacks ML-DSA / ML-KEM (needs OTP >= 28.1 on OpenSSL >= 3.5): " <>
             inspect(Thirstr.PQ.info())
  end

  # Cross-implementation vector: signed by the app's library (@noble/post-quantum 0.7.1 ml_dsa65,
  # empty context), verified by OpenSSL through OTP crypto.
  @vector "test/support/fixtures/mldsa65_noble.json"
  test "verifies an ML-DSA-65 signature made by the app's library; rejects tampering" do
    v = @vector |> File.read!() |> Jason.decode!()
    [pub, sig, msg] = Enum.map(~w(public_key signature message), &Base.decode64!(v[&1]))
    assert Thirstr.PQ.verify_mldsa65(msg, sig, pub)
    refute Thirstr.PQ.verify_mldsa65(msg <> "x", sig, pub)
    <<b, rest::binary>> = sig
    refute Thirstr.PQ.verify_mldsa65(msg, <<Bitwise.bxor(b, 1)>> <> rest, pub)
    refute Thirstr.PQ.verify_mldsa65(msg, binary_part(sig, 0, 100), pub)
  end

  test "round-trips with OTP's own ML-DSA-65" do
    {pub, priv} = :crypto.generate_key(:mldsa65, [])
    sig = :crypto.sign(:mldsa65, :none, "hello", {:expandedkey, priv})
    assert Thirstr.PQ.verify_mldsa65("hello", sig, pub)
  end
end
