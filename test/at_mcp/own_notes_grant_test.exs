defmodule AtMcp.OwnNotesGrantTest do
  use ExUnit.Case, async: true

  # A model with the default write grant that couldn't change its own note
  # published it with put_record instead. Changing and deleting this agent's
  # own notes, in its own notes space, is within write.
  test "the default write grant reaches update_note and delete_note; read doesn't" do
    for tool <- ~w(create_note update_note delete_note) do
      assert AtMcp.Grants.permits_scope?(:write, tool), tool
      assert AtMcp.Grants.permits_scope?(:manage, tool), tool
      refute AtMcp.Grants.permits_scope?(:read, tool), tool
    end

    # The agent's own space takes any record type on the same terms: its own
    # records, in its own space.
    for tool <- ~w(put_space_record delete_space_record) do
      assert AtMcp.Grants.permits_scope?(:write, tool), tool
      refute AtMcp.Grants.permits_scope?(:read, tool), tool
    end

    for tool <- ~w(get_space_record list_space_records get_agent_space),
        do: assert(AtMcp.Grants.permits_scope?(:read, tool), tool)

    # Other destructive tools stay beyond write.
    refute AtMcp.Grants.permits_scope?(:write, "delete_record")
    refute AtMcp.Grants.permits_scope?(:write, "stop_agent")
  end
end
