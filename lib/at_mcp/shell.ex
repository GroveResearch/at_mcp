defmodule AtMcp.Shell do
  @moduledoc """
  A value as one word of a command at_mcp prints for someone to run.

  The key folder is under `~/Library/Application Support` on a Mac, so a path
  printed as it is comes apart at the space when it is pasted.
  """

  @doc """
  `value` for a POSIX shell: as it is when no character of it means anything
  there, else in single quotes, with each `'` in it closed, escaped and
  opened again.
  """
  def quote(value) when is_binary(value) do
    if value =~ ~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/,
      do: value,
      else: "'" <> String.replace(value, "'", "'\\''") <> "'"
  end
end
