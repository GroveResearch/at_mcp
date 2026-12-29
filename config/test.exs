import Config

# The accounts file is the only way an installation is configured, and its
# default path is the operator's own. A test run must never read, log in to,
# or rewrite that file, so point the whole test environment — including the
# boots tests start as child processes — at a path that does not exist.
#
# Both live under one folder of this run's own, emptied here before the
# application starts. A run leaves the files it wrote behind (the grants file
# beside the accounts file, durable disconnects and seen events in the state
# folder). The OS process id alone doesn't name a run: ids are reused, and
# containers sharing one /tmp each count their own. So the name adds random
# bytes, chosen once per VM (kept in a persistent term, so a second read of
# this file in the same VM names the same folder). A child boot that loads
# this file is another VM and gets a folder of its own, never its parent's;
# a child that must share state is given its paths explicitly.
test_root =
  with nil <- :persistent_term.get({:at_mcp, :test_root}, nil) do
    run = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    root = Path.join(System.tmp_dir!(), "at_mcp-test-#{System.pid()}-#{run}")
    File.rm_rf!(root)
    :persistent_term.put({:at_mcp, :test_root}, root)
    root
  end

config :at_mcp,
  # An agent's own space, as on a PDS that has them (`AtMcp.Spaces.AgentSpace.managed?/1`);
  # the tests of the switch itself set `:detect` or `:old`.
  agent_space_switch: :own,
  # No describeServer read for the upgrade notice at sign-in, so other tests'
  # requests stay as they are; `AtMcp.UpgradeNoticeTest` turns it on.
  upgrade_notice: false,
  accounts_file: Path.join(test_root, "accounts.json"),
  inbound_state_dir: Path.join(test_root, "inbound"),
  jetstream_enabled: false,
  notifications_enabled: false,
  # The one MCP endpoint, on a port the OS picks. Tests reach it through
  # `:ranch.get_port(:at_mcp_http)`, as they already do for the control
  # listener, so nothing binds a port an operator might be using.
  start_mcp: true,
  mcp_port: 0,
  control_port: 0,
  # A raw string reaching a reading's text fails the test that reaches it
  # (`AtMcp.Reading.Text`); elsewhere it is quoted.
  strict_reading: true,
  # The stand-in PDS the Spaces tests sign in at (describeServer answers
  # did:web:pds.test) is the town PDS, as Delvetown's is in production, so
  # its accounts ask for the town's own scopes; a test of an account hosted
  # elsewhere names another town PDS.
  town_pds_did: "did:web:pds.test",
  # Delvetown's group host is never asked by a test that names none.
  group_host: "https://groups.invalid",
  # No link card is looked up from Bluesky's card service, which is past this
  # machine. The tests of `AtMcp.LinkCards` name one on localhost.
  card_service: nil,
  # Tests sign in far more often than a real address may (the helper's
  # SignInBudget has tests of its own).
  spaces_sign_in_budget: %{max: 100_000, dayMax: 100_000}

config :logger, level: :warning

# The application's Spaces helper stays off in tests, so what a test sees
# doesn't depend on whether this checkout has the helper built; a test that
# needs one starts its own (test/support/fake_spaces_helper.mjs).
config :at_mcp, spaces_enabled: false

# The network is set, as AT_MCP_NETWORK sets it: the tests of the detection
# that runs without it (AtMcp.Network.Detect) unset it themselves.
config :at_mcp, network: :bluesky

# The up-front check for Node.js 22 (at_mcp-accounts and the server's start,
# AtMcp.Spaces.Helper.node_check/1) is asked by the tests that are about it,
# with the node they give; the rest run wherever the suite does.
config :at_mcp, node_preflight: false

# Tests never look a principal's handle up on the network in the background
# (AtMcp.MCP.PrincipalName.warm/2): their DIDs would go to the real PLC
# directory.
config :at_mcp, principal_name_warm: false
