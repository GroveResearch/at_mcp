defmodule AtMcp.GrantsTest do
  use ExUnit.Case, async: true
  alias AtMcp.Grants
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{opts: [path: Path.join(dir, "accounts.grants.json")]}
  end

  test "a request reads the store once: the account and the scope come from the same row", ctx do
    {:ok, grant} = Grants.issue("alice", [scope: :write] ++ ctx.opts)

    assert {:ok, "alice", :write} = Grants.authorize(grant.token, ctx.opts)

    # A token the store does not name is refused before an account is chosen.
    assert Grants.authorize("at_mcp-nothing", ctx.opts) == {:error, :unknown_grant}
  end

  test "a grant may carry the format its reads answer in, read in the same lookup", ctx do
    {:ok, json} = Grants.issue("alice", [scope: :read, format: "json"] ++ ctx.opts)
    {:ok, plain} = Grants.issue("alice", ctx.opts)

    assert json.format == "json"

    assert {:ok, %{account: "alice", scope: :read, format: "json"}} =
             Grants.request(json.token, ctx.opts)

    assert {:ok, %{format: nil}} = Grants.request(plain.token, ctx.opts)
    assert {:ok, [%{format: "json"}, %{format: nil}]} = Grants.list(ctx.opts)

    assert Grants.issue("alice", [format: "yaml"] ++ ctx.opts) == {:error, :invalid_format}
  end

  # A grant id is base64url, so one in 64 would begin with `-`, which a
  # command line reads as a switch: new ids never do, and one issued before
  # still revokes, by `revoke ID` or `revoke -- ID` (#455).
  test "a grant id never begins with '-', and one that does still revokes from the command line",
       ctx do
    ids =
      for _ <- 1..300 do
        {:ok, %{id: id}} = AtMcp.Grants.issue("alice", ctx.opts)
        id
      end

    refute Enum.any?(ids, &String.starts_with?(&1, "-"))

    file = Keyword.fetch!(ctx.opts, :path)
    accounts = Path.join(Path.dirname(file), "accounts.json")

    for {old, args} <- [
          {"-dashedA", fn id -> ["--file", accounts, "revoke", id] end},
          {"-dashedB", fn id -> ["revoke", "--", id, "--file", accounts] end}
        ] do
      %{"grants" => [first | rest]} = stored = Jason.decode!(File.read!(file))
      File.write!(file, Jason.encode!(%{stored | "grants" => [%{first | "id" => old} | rest]}))

      assert {:ok, %{grant: ^old, revoked: true}} = AtMcp.AccountSetup.execute(args.(old))
      {:ok, left} = AtMcp.Grants.list(ctx.opts)
      refute Enum.any?(left, &(&1.id == old))
    end
  end

  test "a new grant's token starts with at_mcp-", ctx do
    {:ok, grant} = Grants.issue("alice", ctx.opts)
    assert "at_mcp-" <> rest = grant.token
    assert byte_size(rest) > 32
  end

  # Some grants that operators hold have tokens starting with `kite-`. The
  # store keeps only digests, so a token authorizes whatever its prefix.
  test "a grant issued under the earlier kite- prefix still authorizes", ctx do
    {:ok, _} = Grants.issue("alice", ctx.opts)
    path = ctx.opts[:path]
    old = "kite-" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    row = %{
      "id" => "earlier",
      "account" => "bob",
      "scope" => "read",
      "digest" => :crypto.hash(:sha256, old) |> Base.encode16(case: :lower),
      "issued_at" => "2026-09-11T00:00:00Z"
    }

    store = path |> File.read!() |> Jason.decode!() |> Map.update!("grants", &(&1 ++ [row]))
    File.write!(path, Jason.encode!(store))
    File.chmod!(path, 0o600)

    assert Grants.authorize(old, ctx.opts) == {:ok, "bob", :read}
    assert Grants.resolve(old, ctx.opts) == {:ok, "bob"}
  end

  # An unreadable store is the case where answering "no such grant" says the
  # opposite of what is true, and sends an operator to reissue a credential that
  # already works. The endpoint turns this into 503, not 401.
  test "a store AtMcp cannot read is not a store with no grants in it", ctx do
    {:ok, grant} = Grants.issue("alice", ctx.opts)
    File.chmod!(ctx.opts[:path], 0o000)
    on_exit(fn -> File.chmod(ctx.opts[:path], 0o600) end)

    assert Grants.authorize(grant.token, ctx.opts) == {:error, :grants_unreadable}
    assert Grants.resolve(grant.token, ctx.opts) == {:error, :grants_unreadable}
  end

  test "an operator who no longer holds the token revokes it by the id issue returned", ctx do
    {:ok, one} = Grants.issue("alice", ctx.opts)
    {:ok, two} = Grants.issue("alice", ctx.opts)

    assert :ok = Grants.revoke_id(one.id, ctx.opts)
    assert Grants.authorize(one.token, ctx.opts) == {:error, :unknown_grant}
    assert {:ok, "alice", _} = Grants.authorize(two.token, ctx.opts)

    # Removing what is already gone is not the same as removing what never was:
    # an operator mistyping an id should hear about it.
    assert Grants.revoke_id(one.id, ctx.opts) == {:error, :unknown_grant}
  end

  test "removing an account takes its credentials with it and leaves every other", ctx do
    {:ok, a1} = Grants.issue("alice", ctx.opts)
    {:ok, a2} = Grants.issue("alice", [scope: :read] ++ ctx.opts)
    {:ok, bob} = Grants.issue("bob", ctx.opts)

    assert {:ok, 2} = Grants.revoke_account("alice", ctx.opts)

    for removed <- [a1, a2] do
      assert Grants.authorize(removed.token, ctx.opts) == {:error, :unknown_grant}
    end

    assert {:ok, "bob", _} = Grants.authorize(bob.token, ctx.opts)
  end

  test "listing grants hands back nothing that reconstructs or confirms a token", ctx do
    {:ok, grant} = Grants.issue("alice", [scope: :read] ++ ctx.opts)
    {:ok, [listed]} = Grants.list(ctx.opts)

    assert listed.account == "alice"
    assert listed.scope == :read
    assert listed.id == grant.id
    refute Map.has_key?(listed, :digest)
    refute Map.has_key?(listed, :token)

    # The stored digest is not the token, so a reader of the file cannot present it.
    refute File.read!(ctx.opts[:path]) =~ grant.token
  end

  # For an endpoint a proxy exposes to a hosted agent: a grant can end.
  test "a grant issued with a lifetime names nothing once it is past", ctx do
    {:ok, lasting} = Grants.issue("alice", [expires_in_days: 30] ++ ctx.opts)
    {:ok, forever} = Grants.issue("alice", ctx.opts)

    assert {:ok, at, _} = DateTime.from_iso8601(lasting.expires_at)
    assert DateTime.diff(at, DateTime.utc_now(), :day) in 29..30
    assert forever.expires_at == nil
    assert {:ok, "alice", _} = Grants.authorize(lasting.token, ctx.opts)

    # Past its time (the file edited as a clock passing would leave it).
    path = Keyword.fetch!(ctx.opts, :path)
    past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    data = path |> File.read!() |> Jason.decode!()

    data =
      update_in(data["grants"], fn rows ->
        Enum.map(rows, &if(&1["expires_at"], do: Map.put(&1, "expires_at", past), else: &1))
      end)

    File.write!(path, Jason.encode!(data))
    assert Grants.authorize(lasting.token, ctx.opts) == {:error, :expired_grant}
    assert {:ok, "alice", _} = Grants.authorize(forever.token, ctx.opts)

    assert Grants.issue("alice", [expires_in_days: 0] ++ ctx.opts) ==
             {:error, :invalid_grant_lifetime}
  end

  test "the installation's lifetime applies to every new grant", ctx do
    Application.put_env(:at_mcp, :grant_lifetime_days, 7)
    on_exit(fn -> Application.delete_env(:at_mcp, :grant_lifetime_days) end)
    {:ok, grant} = Grants.issue("alice", ctx.opts)
    assert {:ok, at, _} = DateTime.from_iso8601(grant.expires_at)
    assert DateTime.diff(at, DateTime.utc_now(), :day) in 6..7
  end

  test "a grant keeps the DID of the entry it is issued for, by every way that issues one", ctx do
    file = Path.join(Path.dirname(ctx.opts[:path]), "accounts.json")

    entry = %{
      "id" => "alice",
      "handle" => "alice.test",
      "did" => "did:plc:alice",
      "password" => "p",
      "service" => "https://pds.example"
    }

    {:ok, _} = AtMcp.AccountConfig.add(file, entry)

    # `connection`, which `setup` ends with too.
    assert {:ok, %{grant: %{id: from_cli}}} =
             AtMcp.AccountSetup.execute(["--file", file, "connection", "alice"], [])

    assert {:ok, %{headers: headers}} =
             AtMcp.AccountConfig.descriptor(entry, "http", path: ctx.opts[:path])

    "Bearer " <> token = Enum.find(headers, &(&1.name == "authorization")).value
    assert {:ok, %{did: "did:plc:alice"}} = Grants.request(token, ctx.opts)

    rows = ctx.opts[:path] |> File.read!() |> Jason.decode!() |> Map.fetch!("grants")
    assert Enum.map(rows, & &1["did"]) == ["did:plc:alice", "did:plc:alice"]
    assert hd(rows)["id"] == from_cli

    # One issued with no entry says that it has none.
    {:ok, bare} = Grants.issue("carol", ctx.opts)
    assert {:ok, %{did: nil}} = Grants.request(bare.token, ctx.opts)
    assert {:error, :invalid_account} = Grants.issue("carol", [did: "carol.test"] ++ ctx.opts)
  end

  test "saving an account under a free name removes the grants of another, and only those", ctx do
    {:ok, mine} = Grants.issue("alice", [did: "did:plc:new"] ++ ctx.opts)
    {:ok, others} = Grants.issue("alice", [did: "did:plc:old"] ++ ctx.opts)
    {:ok, early} = Grants.issue("alice", ctx.opts)
    {:ok, older} = Grants.issue("alice", ctx.opts)
    {:ok, bob} = Grants.issue("bob", [did: "did:plc:old"] ++ ctx.opts)

    # As a version before DIDs wrote it: no `did` at all.
    data = ctx.opts[:path] |> File.read!() |> Jason.decode!()

    rows =
      Enum.map(data["grants"], &if(&1["id"] == older.id, do: Map.delete(&1, "did"), else: &1))

    File.write!(ctx.opts[:path], Jason.encode!(%{data | "grants" => rows}))

    save = fn -> {:ok, :saved} end
    assert {:ok, :saved} = Grants.forget_others("alice", "did:plc:new", [then: save] ++ ctx.opts)
    {:ok, left} = Grants.list(ctx.opts)
    assert Enum.map(left, & &1.id) == [mine.id, early.id, bob.id]
    assert Grants.authorize(others.token, ctx.opts) == {:error, :unknown_grant}
    assert Grants.authorize(older.token, ctx.opts) == {:error, :unknown_grant}

    # What the save answers is the answer, and no file is made for it.
    none = [path: ctx.opts[:path] <> ".none", then: fn -> {:error, :duplicate_did} end]
    assert {:error, :duplicate_did} = Grants.forget_others("alice", "did:plc:new", none)
    refute File.exists?(none[:path])
  end
end
