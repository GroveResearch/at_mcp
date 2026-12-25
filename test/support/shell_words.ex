defmodule AtMcp.Test.ShellWords do
  @moduledoc "What a real shell makes of a command at_mcp printed."

  @doc """
  The words `sh` reads after `flag` in `text`, up to `until`, where the
  sentence goes on.
  """
  def after_flag(text, flag, until) do
    [_, rest] = String.split(text, flag <> " ", parts: 2)
    [printed, _] = String.split(rest, until, parts: 2)

    {out, 0} =
      System.cmd("sh", ["-c", "for w in #{printed}; do printf '%s\\n' \"$w\"; done"])

    String.split(out, "\n", trim: true)
  end

  @doc "The words `sh` makes of the whole of `command`, running what it would."
  def all(command) do
    {out, 0} = System.cmd("sh", ["-c", "set -- #{command}\nprintf '%s\\n' \"$@\""])
    String.split(out, "\n", trim: true)
  end
end
