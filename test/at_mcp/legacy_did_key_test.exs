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

  test "a Multikey is taken as it is" do
    multibase = "zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"

    assert AtMcp.Spaces.signing_did_key(%{
             "type" => "Multikey",
             "publicKeyMultibase" => multibase
           }) ==
             {:ok, "did:key:" <> multibase}
  end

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
