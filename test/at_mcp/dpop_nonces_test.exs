defmodule AtMcp.DPoPNoncesTest do
  @moduledoc """
  An OAuth session's proof carries the nonce its PDS last gave, so a PDS that
  requires one answers the first try, instead of a `use_dpop_nonce` refusal
  and proto_rune's retry on every call.
  """
  use ExUnit.Case, async: false

  alias AtMcp.DPoPNonces

  defmodule NoncePDS do
    # Takes a proof only with the nonce "n1"; every answer gives "n1".
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/xrpc/com.atproto.server.getSession" do
      [proof] = Plug.Conn.get_req_header(conn, "dpop")
      [_, payload, _] = String.split(proof, ".")
      nonce = payload |> Base.url_decode64!(padding: false) |> JSON.decode!() |> Map.get("nonce")
      send(:persistent_term.get({__MODULE__, :owner}), {:seen, nonce})
      conn = Plug.Conn.put_resp_header(conn, "dpop-nonce", "n1")

      if nonce == "n1" do
        send_resp(conn, 200, ~s({"did":"did:plc:noncetestxxxxxxxxxxxxxxx"}))
      else
        conn
        |> Plug.Conn.put_resp_header("www-authenticate", ~s(DPoP error="use_dpop_nonce"))
        |> Plug.Conn.put_resp_content_type("application/json")
        |> send_resp(401, ~s({"error":"use_dpop_nonce","message":"nonce required"}))
      end
    end
  end

  setup do
    :persistent_term.put({NoncePDS, :owner}, self())
    {:ok, _} = Plug.Cowboy.http(NoncePDS, [], port: 0, ref: :nonce_pds)
    DPoPNonces.clear()

    on_exit(fn ->
      Plug.Cowboy.shutdown(:nonce_pds)
      DPoPNonces.clear()
    end)

    %{url: "http://localhost:#{:ranch.get_port(:nonce_pds)}"}
  end

  defp session(url) do
    {key, jwk} = ProtoRune.Atproto.OAuth.DPoP.generate_key()

    %ProtoRune.Atproto.OAuth.Session{
      did: "did:plc:noncetestxxxxxxxxxxxxxxx",
      handle: "nonce.test",
      access_token: "tok",
      token_type: "DPoP",
      scope: "atproto",
      expires_at: System.system_time(:second) + 3600,
      service_url: url,
      issuer: url,
      dpop_key: key,
      dpop_jwk: jwk
    }
  end

  test "the second call to a PDS sends its nonce from the first try", %{url: url} do
    session = session(url)

    assert {:ok, _} = AtMcp.ATProto.pds_get(session, "com.atproto.server.getSession")
    # The first call: refused without a nonce, then sent with the one given.
    assert_received {:seen, nil}
    assert_received {:seen, "n1"}

    assert {:ok, _} = AtMcp.ATProto.pds_get(session, "com.atproto.server.getSession")
    assert_received {:seen, "n1"}
    refute_received {:seen, _}
  end

  test "another account on the same PDS gets the nonce too", %{url: url} do
    assert {:ok, _} = AtMcp.ATProto.pds_get(session(url), "com.atproto.server.getSession")
    assert_received {:seen, nil}
    assert_received {:seen, "n1"}

    assert {:ok, _} = AtMcp.ATProto.pds_get(session(url), "com.atproto.server.getSession")
    assert_received {:seen, "n1"}
    refute_received {:seen, _}
  end

  test "a stale nonce is refused and the retry with the new one goes through", %{url: url} do
    DPoPNonces.put(url <> "/xrpc/x", "stale")

    assert {:ok, _} = AtMcp.ATProto.pds_get(session(url), "com.atproto.server.getSession")
    assert_received {:seen, "stale"}
    assert_received {:seen, "n1"}
    assert DPoPNonces.get(url <> "/anything") == "n1"
  end

  test "nonces are kept by origin" do
    DPoPNonces.put("https://a.example/xrpc/x", "na")
    assert DPoPNonces.get("https://A.example/xrpc/y") == "na"
    assert DPoPNonces.get("https://b.example/xrpc/x") == nil
    assert DPoPNonces.get("http://a.example/xrpc/x") == nil
    assert DPoPNonces.into(%{not: :oauth}, "https://a.example/x") == %{not: :oauth}
  end
end
