defmodule AtMcp.SignupTest do
  @moduledoc """
  `at_mcp-accounts signup`: an agent signs itself up on a Welcome Mat
  service with its own key and the entry URL it was handed
  (delvetown-atproto#447), and re-consents to new terms with the same key.
  The Spaces helper is a function; what it does is tested in
  `spaces_helper/test/welcome.test.ts`.
  """
  use ExUnit.Case, async: false

  alias AtMcp.AccountSetup

  @did "did:plc:selfsignedupxxxxxxxxxxxx"
  @hash String.duplicate("h", 43)
  @ref "https://pds.delve.town/welcome?agent_of=did:plc:bossxxxxxxxxxxxxxxxxxxxx#invite-1"

  setup do
    previous = Application.fetch_env(:at_mcp, :keys_dir)
    dir = Path.join(System.tmp_dir!(), "signup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:at_mcp, :keys_dir, Path.join(dir, "keys"))

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:at_mcp, :keys_dir, v)
        :error -> Application.delete_env(:at_mcp, :keys_dir)
      end

      File.rm_rf!(dir)
    end)

    %{accounts: Path.join(dir, "accounts.json")}
  end

  # The helper: a key file where asked; signup answers `answer`, and every
  # call is told to the test.
  defp deps(answer, owner \\ self()) do
    helper = fn
      "key.generate", %{keyFile: file} = p ->
        send(owner, {:helper, "key.generate", p})
        File.write!(file, "{}")
        {:ok, %{"didKey" => "did:key:zDnaeSelf"}}

      "welcome.signup", p ->
        send(owner, {:helper, "welcome.signup", p})
        answer.(p)
    end

    [
      node_check: fn -> :ok end,
      pairing: %{helper: helper, get_json: fn _ -> {:error, :unused} end},
      key_login: fn did, key_file ->
        send(owner, {:key_login, did, key_file})
        {:ok, %{did: did}}
      end
    ]
  end

  defp signed(_p), do: {:ok, %{"did" => @did, "handle" => "scout.delve.town", "tosHash" => @hash}}

  test "signs up with a key made here and the entry URL verbatim, and saves the account with no password",
       ctx do
    assert {:ok, result} =
             AccountSetup.execute(
               [
                 "--file",
                 ctx.accounts,
                 "signup",
                 "scout",
                 "--ref",
                 @ref,
                 "--handle",
                 "scout.delve.town"
               ],
               deps(&signed/1)
             )

    pending = Path.join(AtMcp.Spaces.keys_dir(), "signup-scout.json")
    assert_received {:helper, "key.generate", %{keyFile: ^pending}}

    assert_received {:helper, "welcome.signup",
                     %{
                       origin: "https://pds.delve.town",
                       keyFile: ^pending,
                       ref: @ref,
                       handle: "scout.delve.town",
                       reconsent: false
                     }}

    key_file = AtMcp.Spaces.key_path(@did)
    assert result.key_file == key_file
    assert File.exists?(key_file)
    refute File.exists?(pending)
    assert_received {:key_login, @did, ^key_file}
    assert result.signs_in_with_key
    assert result.tos_hash == @hash

    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)

    assert saved == %{
             "id" => "scout",
             "did" => @did,
             "handle" => "scout.delve.town",
             "service" => "https://pds.delve.town",
             "key_file" => key_file,
             "tos_hash" => @hash
           }

    assert result.message =~ "root credential"
    assert result.message =~ "no password and no email"
    assert result.message =~ "signup scout --reconsent"
    # The principal the entry URL names: unconfirmed until it endorses.
    assert result.message =~ "endorse_agent with #{@did}"
  end

  test "a try whose outcome isn't known keeps its key, and the retry signs with the same one",
       ctx do
    owner = self()

    lost = fn _ ->
      {:error,
       AtMcp.Effects.Failure.new(:indeterminate, detail: "UpstreamTimeout", message: "plc")}
    end

    assert {:error, %AtMcp.Effects.Failure{kind: :indeterminate}} =
             AccountSetup.execute(
               ["--file", ctx.accounts, "signup", "scout", "--ref", @ref],
               deps(lost, owner)
             )

    pending = Path.join(AtMcp.Spaces.keys_dir(), "signup-scout.json")
    assert File.exists?(pending)
    assert_received {:helper, "key.generate", _}

    assert {:ok, _} =
             AccountSetup.execute(
               ["--file", ctx.accounts, "signup", "scout", "--ref", @ref],
               deps(&signed/1, owner)
             )

    refute_received {:helper, "key.generate", _}
    assert_received {:helper, "welcome.signup", %{keyFile: ^pending}}
  end

  test "re-consent signs with the saved key at the saved service and records the new terms",
       ctx do
    {:ok, _} =
      AccountSetup.execute(
        ["--file", ctx.accounts, "signup", "scout", "--ref", @ref],
        deps(&signed/1)
      )

    new_hash = String.duplicate("n", 43)
    key_file = AtMcp.Spaces.key_path(@did)

    assert {:ok, result} =
             AccountSetup.execute(
               ["--file", ctx.accounts, "signup", "scout", "--reconsent"],
               deps(fn _ ->
                 {:ok, %{"did" => @did, "handle" => "scout.delve.town", "tosHash" => new_hash}}
               end)
             )

    assert_received {:helper, "welcome.signup",
                     %{origin: "https://pds.delve.town", keyFile: ^key_file, reconsent: true}}

    assert result.message =~ "Consented to https://pds.delve.town's current terms"
    {:ok, [saved]} = AtMcp.AccountConfig.load(ctx.accounts)
    assert saved["tos_hash"] == new_hash

    # The service answering for another account: nothing is saved.
    assert {:error, :account_identity_changed} =
             AccountSetup.execute(
               ["--file", ctx.accounts, "signup", "scout", "--reconsent"],
               deps(fn _ ->
                 {:ok, %{"did" => "did:plc:other", "handle" => "x", "tosHash" => @hash}}
               end)
             )
  end

  test "needs the entry URL, a free name, and an account to re-consent", ctx do
    assert {:error, :signup_ref_required = r} =
             AccountSetup.execute(["--file", ctx.accounts, "signup", "scout"], deps(&signed/1))

    assert AccountSetup.said(r) =~ "--ref URL"

    assert {:error, :not_found} =
             AccountSetup.execute(
               ["--file", ctx.accounts, "signup", "scout", "--reconsent"],
               deps(&signed/1)
             )

    {:ok, _} =
      AccountSetup.execute(
        ["--file", ctx.accounts, "signup", "scout", "--ref", @ref],
        deps(&signed/1)
      )

    assert {:error, :duplicate_id} =
             AccountSetup.execute(
               ["--file", ctx.accounts, "signup", "scout", "--ref", @ref],
               deps(&signed/1)
             )
  end

  test "an account's consented terms are kept and validated" do
    base = %{
      "id" => "scout",
      "did" => @did,
      "handle" => "scout.delve.town",
      "service" => "https://pds.delve.town",
      "key_file" => "/k/key.json"
    }

    assert :ok = AtMcp.AccountConfig.validate(Map.put(base, "tos_hash", @hash))

    assert {:error, :invalid_account} =
             AtMcp.AccountConfig.validate(Map.put(base, "tos_hash", "short"))
  end
end
