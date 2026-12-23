defmodule AtMcp.ShellTest do
  use ExUnit.Case, async: true

  alias AtMcp.Test.ShellWords

  test "a value is one word to a shell, whatever is in it" do
    for value <- [
          "/plain/path-1.json",
          "/Users/a b/Library/Application Support/at_mcp/keys/login.json",
          "/it's/here",
          "'",
          "/a'b'c d",
          "$(id) `id` $HOME \\ \" ; & | * ? # ~",
          "~/x"
        ] do
      assert ShellWords.after_flag("run --f #{AtMcp.Shell.quote(value)} END", "--f", " END") ==
               [value]
    end

    assert AtMcp.Shell.quote("/plain/path-1.json") == "/plain/path-1.json"
  end
end
