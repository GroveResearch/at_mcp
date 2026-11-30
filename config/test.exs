import Config

# The accounts file is the only way an installation is configured, and its
# default path is the operator's own. A test run must never read, log in to,
# or rewrite that file, so point the whole test environment — including the
# boots tests start as child processes — at a path that does not exist.
#
# Both live under one folder named for this OS process, and that folder is
# emptied here, before the application starts. A run leaves the files it wrote
# behind (the grants file beside the accounts file, durable disconnects and
# seen events in the state folder), and an OS reuses process ids, so without
# this a later run whose test VM gets a reused id starts on an earlier run's
# state. A child boot that loads this file gets its own process id, so it never
# empties its parent's folder.
test_root = Path.join(System.tmp_dir!(), "at_mcp-test-#{System.pid()}")
File.rm_rf!(test_root)

config :at_mcp,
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
  # No link card is looked up from Bluesky's card service, which is past this
  # machine. The tests of `AtMcp.LinkCards` name one on localhost.
  card_service: nil

config :logger, level: :warning

# The application's Spaces helper stays off in tests, so what a test sees
# doesn't depend on whether this checkout has the helper built; a test that
# needs one starts its own (test/support/fake_spaces_helper.mjs).
config :at_mcp, spaces_enabled: false
