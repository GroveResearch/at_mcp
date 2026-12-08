defmodule AtMcp.KeyFirstSignInTest do
  @moduledoc """
  An account with its own login key signs in with the key, never a saved
  app password; and a saved app password the PDS refuses, on an account with
  a key here, is dropped and the key used. A stop by its principal ends
  every app password of an agent, never its key, so an agent its principal
  starts again keeps working (story 501, check 6).

  The backend records each sign-in's options; a password sign-in is refused
  as the PDS refuses a password a stop ended (401 AuthenticationRequired,
  "Invalid identifier or password").
  """
  use ExUnit.Case, async: false

  alias AtMcp.Effects.Failure

  @did "did:plc:keyfirstxxxxxxxxxxxxxxxx"

  defmodule Backend do
    @moduledoc false

    def login(opts) do
      test = Application.fetch_env!(:at_mcp, :key_first_test_owner)
      send(test, {:login, Map.new(opts)})

      if is_binary(opts[:password]) do
        {:error,
         Failure.new(:auth_refused,
           status: 401,
           detail: "AuthenticationRequired",
           message: "Invalid identifier or password"
         )}
      else
        if Application.get_env(:at_mcp, :key_first_key_fails),
          do: {:error, Failure.new(:indeterminate, message: "the Spaces helper didn't answer")},
          else: {:ok, %{did: "did:plc:keyfirstxxxxxxxxxxxxxxxx", via: :key}}
      end
    end

    def refresh(session), do: {:ok, session}
    def requires_credentials?, do: true

    def get_profile(session, actor), do: {:ok, %{did: session.did, handle: actor}}
  end

  setup do
    saved =
      for key <- [:keys_dir, :accounts_file, :key_first_test_owner, :key_first_key_fails],
          do: {key, Application.fetch_env(:at_mcp, key)}

    dir = Path.join(System.tmp_dir!(), "key-first-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :keys_dir, Path.join(dir, "keys"))
    Application.put_env(:at_mcp, :accounts_file, Path.join(dir, "accounts.json"))
    Application.put_env(:at_mcp, :key_first_test_owner, self())

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:at_mcp, key, v)
          :error -> Application.delete_env(:at_mcp, key)
        end
      end

      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  defp owner(opts) do
    start_supervised!(
      {AtMcp.Effects,
       [
         backend: Backend,
         write_quota: AtMcp.Test.QuotaFixture.quota(100),
         handle: "keyfirst.delve.town",
         expected_did: @did
       ] ++ opts},
      id: make_ref()
    )
  end

  defp key_at_default_path do
    key = AtMcp.Spaces.key_path(@did)
    File.mkdir_p!(Path.dirname(key))
    File.write!(key, ~s({"private":"fixture"}))
    key
  end

  defp logins(acc \\ []) do
    receive do
      {:login, opts} -> logins([opts | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "an account saved with both an app password and a key signs in with the key", %{dir: dir} do
    key = Path.join(dir, "login.json")
    File.write!(key, ~s({"private":"fixture"}))
    effects = owner(password: "saved-app-password", key_file: key)

    assert AtMcp.Effects.signs_in_with_key?(effects)
    assert {:ok, %{handle: "me"}} = AtMcp.Effects.get_profile(effects, "me")

    assert [only] = logins()
    assert only.key_file == key
    assert only.did == @did
    refute Map.has_key?(only, :password)
  end

  test "a saved app password the PDS refuses is dropped, and the account's key signs it in" do
    key = key_at_default_path()
    effects = owner(password: "saved-app-password")

    refute AtMcp.Effects.signs_in_with_key?(effects)
    assert {:ok, %{handle: "me"}} = AtMcp.Effects.get_profile(effects, "me")

    assert [tried, keyed] = logins()
    assert tried.password == "saved-app-password"
    assert keyed.key_file == key
    assert keyed.did == @did
    refute Map.has_key?(keyed, :password)

    # The password is gone from this account's credentials: it isn't tried
    # again on the next sign-in, and the account says it signs in with its key.
    assert AtMcp.Effects.signs_in_with_key?(effects)
    refute inspect(:sys.get_state(effects).credentials) =~ "saved-app-password"
  end

  test "a refused app password stays dropped when the key's sign-in fails too: the next sign-in tries only the key" do
    key = key_at_default_path()
    Application.put_env(:at_mcp, :key_first_key_fails, true)
    effects = owner(password: "saved-app-password")

    assert {:error, _} = AtMcp.Effects.get_profile(effects, "me")
    assert [tried, keyed] = logins()
    assert tried.password == "saved-app-password"
    assert keyed.key_file == key

    Application.delete_env(:at_mcp, :key_first_key_fails)
    assert {:ok, %{handle: "me"}} = AtMcp.Effects.get_profile(effects, "me")
    assert [again] = logins()
    assert again.key_file == key
    refute Map.has_key?(again, :password)
  end

  test "a refused app password on an account with no key here stays a refusal" do
    effects = owner(password: "saved-app-password")

    assert {:error, reason} = AtMcp.Effects.get_profile(effects, "me")
    assert Failure.kind(reason) == :auth_refused
    assert [tried] = logins()
    assert tried.password == "saved-app-password"
  end
end
