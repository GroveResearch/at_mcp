defmodule AtMcp.MCP.PrincipalNameTest do
  use ExUnit.Case, async: true

  alias AtMcp.MCP.PrincipalName

  # A principal's DID document is whatever their host serves: a malformed
  # one gives no name, never a crash of the reply that wanted it.
  test "a malformed DID document gives no handle, and the caller lives on" do
    for doc <- [%{"alsoKnownAs" => "x"}, %{"alsoKnownAs" => [nil, 3]}, "not a map"] do
      assert PrincipalName.lookup("did:plc:principalfixture", fn _url -> {:ok, doc} end) == nil
    end

    assert PrincipalName.lookup("did:plc:principalfixture", fn _url -> raise "boom" end) == nil
    assert PrincipalName.lookup("did:web:bad%zzhost", fn _url -> {:ok, %{}} end) == nil
    assert Process.alive?(self())
  end

  @doc_with_pds %{
    "alsoKnownAs" => ["https://ident.link/x", "at://maya.test"],
    "service" => [%{"id" => "#atproto_pds", "serviceEndpoint" => "https://pds.test"}]
  }

  test "a handle the principal's PDS resolves back to their DID is named" do
    get = fn
      "https://pds.test/xrpc/com.atproto.identity.resolveHandle?handle=maya.test" ->
        {:ok, %{"did" => "did:plc:principalfixture"}}

      _url ->
        {:ok, @doc_with_pds}
    end

    assert PrincipalName.lookup("did:plc:principalfixture", get) == "maya.test"
  end

  # A DID document can claim any handle: one that doesn't resolve back to
  # the principal is not named.
  test "a claimed handle that resolves to someone else, or to nothing, isn't named" do
    for answer <- [{:ok, %{"did" => "did:plc:someoneelse"}}, {:error, {:http, 400}}] do
      get = fn
        "https://pds.test/xrpc/com.atproto.identity.resolveHandle?" <> _ -> answer
        _url -> {:ok, @doc_with_pds}
      end

      assert PrincipalName.lookup("did:plc:principalfixture", get) == nil
    end
  end
end
