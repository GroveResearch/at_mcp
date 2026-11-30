defmodule AtMcp.ActorsTest do
  # A DID's form is checked here, with nothing sent.
  use ExUnit.Case, async: true

  alias AtMcp.Effects.Failure

  # The syntax every method shares is `AtMcp.WebLink.did?/1`'s; a did:plc's
  # own form is checked beyond it.
  test "a well-formed DID passes" do
    for did <- [
          "did:plc:wdpfqovkl235swh5daqv2bdd",
          "did:web:example.com",
          "did:web:localhost%3A8080",
          "did:web:example.com:users:alice",
          "did:key:zQ3shYaZhQnzB1vfSe2N7ww848jpAxCuEspvES9evSqDKiz4j"
        ] do
      assert AtMcp.Actors.well_formed(did) == :ok, did
    end
  end

  test "a malformed DID is refused as an argument, naming the form it needs" do
    for {did, form} <- [
          {"did:plc:zz", "24 characters"},
          # Base32 has no 0, 1, 8 or 9, and no capitals.
          {"did:plc:wdpfqovkl235swh5daqv2bd0", "24 characters"},
          {"did:plc:WDPFQOVKL235SWH5DAQV2BDD", "24 characters"},
          {"did:plc:wdpfqovkl235swh5daqv2bddx", "24 characters"},
          {"did:web:", "its method"},
          {"did:web:exa mple.com", "its method"},
          {"did:", "its method"},
          {"did:x:", "its method"}
        ] do
      assert {:error, %Failure{kind: :refused, detail: :invalid_argument, message: m}} =
               AtMcp.Actors.well_formed(did)

      assert m =~ "isn't a well-formed DID", did
      assert m =~ form, did
    end
  end
end
