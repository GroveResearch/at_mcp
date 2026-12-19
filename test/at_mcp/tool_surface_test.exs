defmodule AtMcp.ToolSurfaceTest do
  @moduledoc """
  AtMcp's MCP tool names and argument shapes are a public boundary: agents and
  hosts call them by name, and an upgrade must not break a caller that worked
  the day before.

  `test/support/tool_surface.json` is what has been published: each tool, the
  type of each argument, and which arguments are required. The rules:

    * a published tool or argument stays served;
    * an argument's type does not change, and no argument becomes required;
    * a rename declares the new name and keeps the old one, both served; the
      old one's entry in the file gains `"remove_after": "YYYY-MM-DD"`, and its
      description in `AtMcp.MCP.Server` says what replaced it and that date;
    * after that date the old entry and the old declaration are deleted
      together, and this test says so until they are;
    * a new tool or argument is added to the file when it is added to the
      server, which is how it becomes published.

  `docs/tools.md` lists the served tools for readers. `mix at_mcp.tools_doc`
  writes it, and the last test here fails until it is rewritten after a change.

  A removal date gives callers at least one release cycle to move; ninety days
  from the rename is the default.
  """
  use ExUnit.Case, async: true

  @published "test/support/tool_surface.json"

  defp served do
    {:ok, tools, nil, :state} = AtMcp.MCP.Server.handle_list_tools(nil, :state)

    Map.new(tools, fn tool ->
      props = tool.inputSchema[:properties] || %{}

      {tool.name,
       %{
         "description" => tool.description,
         "arguments" => Map.new(props, fn {k, v} -> {to_string(k), v[:type]} end),
         "required" => Enum.map(tool.inputSchema[:required] || [], &to_string/1)
       }}
    end)
  end

  defp published, do: @published |> File.read!() |> Jason.decode!() |> Map.fetch!("tools")

  defp expired?(%{"remove_after" => date}),
    do: Date.compare(Date.utc_today(), Date.from_iso8601!(date)) == :gt

  defp expired?(_), do: false

  test "every published tool and argument is still served, with its type, and nothing new is required" do
    served = served()

    for {name, tool} <- published(), not expired?(tool) do
      assert %{} = now = served[name],
             "#{name} is published and no longer served; see #{@published}"

      for {arg, type} <- tool["arguments"] do
        assert Map.has_key?(now["arguments"], arg),
               "#{name}(#{arg}) is published and no longer accepted"

        assert now["arguments"][arg] == type,
               "#{name}(#{arg}) was published as #{type} and is now #{now["arguments"][arg]}"
      end

      newly_required = now["required"] -- tool["required"]

      assert newly_required == [],
             "#{name} now requires #{inspect(newly_required)}, which callers do not send"
    end
  end

  test "everything served is published, so the next change is held to it" do
    published = published()

    for {name, tool} <- served() do
      assert %{"arguments" => args} = published[name],
             "#{name} is served and not in #{@published}"

      for {arg, _} <- tool["arguments"] do
        assert Map.has_key?(args, arg), "#{name}(#{arg}) is served and not in #{@published}"
      end
    end
  end

  test "an old name says what replaced it and when it goes, and goes on that date" do
    served = served()

    for {name, tool} <- published(), Map.has_key?(tool, "remove_after") do
      date = tool["remove_after"]

      if expired?(tool) do
        flunk(
          "#{name} was to be removed after #{date}: delete its declaration and its entry in #{@published}"
        )
      else
        assert served[name]["description"] =~ date,
               "#{name}'s description must name its removal date, #{date}"
      end
    end
  end

  test "docs/contract.md is what `mix at_mcp.contract_doc` writes from the declared tools" do
    path = Path.join(File.cwd!(), Mix.Tasks.AtMcp.ContractDoc.path())

    assert File.read!(path) == Mix.Tasks.AtMcp.ContractDoc.render(),
           "docs/contract.md is out of date: run mix at_mcp.contract_doc"
  end

  # The counts docs/settings.md gives are written by hand in its sentences,
  # so they are checked against the tools the server declares
  # (docs/tools.md's are generated). The README leaves counts to tools.md.
  test "docs/settings.md gives the tool counts the server declares, and the README none" do
    %{networks: %{delve: d, bluesky: b}} = AtMcp.MCP.ToolSet.counts()

    settings = File.read!("docs/settings.md") |> String.replace(~r/\s+/, " ")

    refute File.read!("README.md") =~ ~r/\b\d+ (of them|tools)\b/,
           "README.md gives a tool count: leave counts to docs/tools.md, which is generated"

    for {doc, text, phrases} <- [
          {"docs/settings.md", settings,
           [
             "`default`, #{d.default} tools (",
             "#{b.default} on Bluesky; on Delvetown with the Spaces helper running, #{d.with_spaces},",
             "(#{d.full} on Delvetown, #{b.full} on Bluesky)"
           ]}
        ],
        phrase <- phrases do
      assert text =~ phrase, "#{doc} should say \"#{phrase}\": its tool counts are out of date"
    end
  end

  test "report and report_in_group disclose who can read a report before submission" do
    served = served()

    for name <- ["report", "report_in_group"] do
      description = served[name]["description"]

      assert description =~ "moderators see the report and which account sent it",
             "#{name} must say that moderators see the report and which account sent it"

      assert description =~ "not public", "#{name} must say the report is not public"

      assert description =~ "record in your repository",
             "#{name} must say the report is not a record in the repository"

      assert description =~ "visible on your profile",
             "#{name} must say the report is not visible on the profile"

      assert description =~ ~r/agent's client.*at_mcp installation.*read/i,
             "#{name} must disclose that client and at_mcp installation operators may read it"

      assert description =~ "cannot be withdrawn",
             "#{name} must say the report cannot be withdrawn"
    end

    report = served["report"]["description"]
    assert report =~ "The service's moderators"
    assert report =~ "at_mcp does not send it to the reported account"
    assert report =~ "What the service discloses is up to that service"

    group_report = served["report_in_group"]["description"]
    assert group_report =~ "The group's moderators"
    assert group_report =~ "The reported member does not see who sent it"
  end

  test "docs/tools.md is what `mix at_mcp.tools_doc` writes from the served tools" do
    path = Mix.Tasks.AtMcp.ToolsDoc.path()

    assert File.read!(path) == Mix.Tasks.AtMcp.ToolsDoc.render(),
           "#{path} is out of date: run `mix at_mcp.tools_doc` and commit the result"
  end
end
