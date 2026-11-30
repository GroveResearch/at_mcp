defmodule AtMcp.LegacyDidKeyTest do
  # A DID document's signing key in the legacy forms some PLC directories
  # serve: the bare point, uncompressed, under its curve's 2019 type. Read
  # as the did:key the same directory gives for it in its /data.
  use ExUnit.Case, async: true

  @fixture "test/fixtures/legacy_did_keys.json" |> File.read!() |> Jason.decode!()

  test "a legacy secp256k1 key is read as its did:key" do
    %{"method" => method, "did_key" => did_key} = @fixture["secp256k1"]
    assert AtMcp.Spaces.signing_did_key(method) == {:ok, did_key}
  end

  test "a legacy P-256 key is read as its did:key" do
    %{"method" => method, "did_key" => did_key} = @fixture["p256"]
    assert AtMcp.Spaces.signing_did_key(method) == {:ok, did_key}
  end

  # The same key, as some servers write it under the legacy type: already
  # compressed, with or without its multicodec.
  test "a legacy-typed key already compressed, with its multicodec or without, is read as its did:key" do
    for curve <- ["secp256k1", "p256"] do
      %{"method" => method, "did_key" => did_key} = @fixture[curve]
      "did:key:z" <> multikey = did_key
      <<codec::binary-2, compressed::binary-33>> = base58_decode(multikey)

      for bytes <- [codec <> compressed, compressed] do
        legacy = %{method | "publicKeyMultibase" => "z" <> base58_encode(bytes)}

        assert AtMcp.Spaces.signing_did_key(legacy) == {:ok, did_key},
               "#{curve} #{byte_size(bytes)}"
      end
    end
  end

  test "a Multikey is taken as it is" do
    multibase = "zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"

    assert AtMcp.Spaces.signing_did_key(%{
             "type" => "Multikey",
             "publicKeyMultibase" => multibase
           }) ==
             {:ok, "did:key:" <> multibase}
  end

  test "a point that isn't on its curve is unreadable, in either form" do
    legacy = @fixture["secp256k1"]["method"]
    "z" <> encoded = legacy["publicKeyMultibase"]
    <<0x04, x::binary-32, y::binary-32>> = base58_decode(encoded)
    # The same x with y moved by one: not on the curve.
    <<yi::unsigned-256>> = y
    off = "z" <> base58_encode(<<0x04>> <> x <> <<yi + 1::unsigned-256>>)

    assert AtMcp.Spaces.signing_did_key(%{legacy | "publicKeyMultibase" => off}) ==
             {:error, :key_unreadable}

    # A Multikey: its multicodec and a compressed point whose x has no y on
    # the curve, a codec at_mcp doesn't read, and too few bytes.
    "did:key:z" <> multikey = @fixture["secp256k1"]["did_key"]
    <<codec::binary-2, _prefix, _x::binary-32>> = base58_decode(multikey)
    no_y = find_x_without_y(codec)

    for bad <- [
          "z" <> base58_encode(codec <> <<0x02>> <> no_y),
          "z" <> base58_encode(<<0xED, 0x01>> <> :binary.copy(<<1>>, 32)),
          "z" <> base58_encode(codec <> <<0x02, 1, 2, 3>>)
        ] do
      assert AtMcp.Spaces.signing_did_key(%{"type" => "Multikey", "publicKeyMultibase" => bad}) ==
               {:error, :key_unreadable},
             bad
    end
  end

  # secp256k1: y² = x³ + 7 (mod p). An x whose x³ + 7 isn't a square has no
  # point on the curve.
  defp find_x_without_y(<<0xE7, 0x01>>) do
    p = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F

    Enum.find_value(1..100, fn x ->
      rhs = Integer.mod(x * x * x + 7, p)
      # Euler's criterion: a square has rhs^((p-1)/2) = 1.
      if pow_mod(rhs, div(p - 1, 2), p) != 1,
        do: <<x::unsigned-256>>
    end)
  end

  defp pow_mod(_b, 0, _m), do: 1

  defp pow_mod(b, e, m) do
    half = pow_mod(Integer.mod(b * b, m), div(e, 2), m)
    if rem(e, 2) == 1, do: Integer.mod(half * b, m), else: half
  end

  @alphabet ~c"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

  defp base58_decode(s) do
    n =
      s
      |> String.to_charlist()
      |> Enum.reduce(0, &(&2 * 58 + Enum.find_index(@alphabet, fn c -> c == &1 end)))

    :binary.encode_unsigned(n)
  end

  defp base58_encode(bytes), do: digits(:binary.decode_unsigned(bytes), [])
  defp digits(0, acc), do: List.to_string(acc)
  defp digits(n, acc), do: digits(div(n, 58), [Enum.at(@alphabet, rem(n, 58)) | acc])

  test "a key in a form at_mcp doesn't read is unreadable, never a key" do
    legacy = @fixture["secp256k1"]["method"]

    for method <- [
          %{legacy | "type" => "Ed25519VerificationKey2020"},
          %{"type" => "JsonWebKey2020", "publicKeyJwk" => %{"kty" => "EC"}},
          # Not base58btc.
          %{legacy | "publicKeyMultibase" => "z0OIl"},
          # A point of the wrong length.
          %{
            legacy
            | "publicKeyMultibase" => "z" <> String.slice(legacy["publicKeyMultibase"], 1, 20)
          },
          Map.delete(legacy, "publicKeyMultibase")
        ] do
      assert AtMcp.Spaces.signing_did_key(method) == {:error, :key_unreadable}, inspect(method)
    end
  end
end
