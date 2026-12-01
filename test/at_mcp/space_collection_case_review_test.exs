defmodule AtMcp.SpaceCollectionCaseReviewTest do
  @moduledoc "Review of #353 (42b3844): the space-collection refusal and NSID case."
  use ExUnit.Case, async: true

  # An NSID's domain authority is case-insensitive, and put_record's NSID
  # check accepts capitals, so a note's collection spelled with capitals in
  # its authority is the same name to a reader and still a public record.
  test "put_record refuses a space collection whatever the case of its authority" do
    for collection <-
          ~w(Town.delve.notes.note TOWN.DELVE.notes.note town.Delve.space.agent Org.atgrp.membership) do
      assert {:error, {:space_collection, _}} =
               AtMcp.Effects.put_record(nil, collection, "3kabc", %{"text" => "private"}),
             collection
    end
  end
end
