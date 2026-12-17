defmodule AtMcp.MCP.Output do
  @moduledoc """
  Shapes each tool result for its caller.

  MCP leaves it to the host to pick which half of a result to show its model.

    * Claude Code, Codex and VS Code show `structuredContent` whenever a
      result has it.
    * Gemini CLI, Goose and Imp (by default) show `content`.

  A read that returned both halves would put JSON in front of the first group
  of models, at several times the size of the text. A read therefore returns
  only `content` (`AtMcp.Reading`'s text, plus any images). A caller that
  passes `format: "json"`, or holds a grant with a json default, gets the
  summary in both halves, so it gets JSON from either kind of host.

  A write returns its summary as structured content, and a sentence saying
  what it did as its text (`AtMcp.Reading.written/2`), as a read's text
  says what it found; with `format: "json"`, the summary's JSON is the text
  too. `post`, `reply` and `identity_status` keep the JSON text for now
  (`@json_text_writes`): a host depends on their results' shapes, and
  moves to their structured content first.

  `tools/list` lists no output schema for any tool (`AtMcp.MCP.DSL`, #220),
  because MCP requires a tool with a listed schema to return structured
  content. `validate/3` checks the structured content of every result against
  its tool's schema and logs a mismatch.
  """
  require Logger
  alias ExMCP.Content.SchemaPolicy

  @formats ~w(text json)

  @doc "The formats a read can be asked for."
  def formats, do: @formats

  @doc """
  A read's result in `format`: text drops the structured content; json makes
  a result's text the JSON of it, keeping any images, and leaves a refusal
  as it is.
  """
  def shape({:ok, response, state}, format, read?) when read? and is_map(response) do
    structured = Map.get(response, :structuredContent)

    response =
      cond do
        # A listed output schema obliges structured content on every result.
        format != "json" and AtMcp.MCP.DSL.output_schemas?() ->
          response

        format != "json" ->
          Map.delete(response, :structuredContent)

        # A refusal's text is already its message, and its code rides beside.
        is_map(structured) and Map.get(response, :isError) != true ->
          json = Jason.encode!(SchemaPolicy.json_compatible(structured))
          images = Enum.reject(Map.get(response, :content, []), &match?(%{type: "text"}, &1))
          %{response | content: [%{type: "text", text: json} | images]}

        true ->
          response
      end

    {:ok, response, state}
  end

  def shape(result, _format, _read?), do: result

  # Writes whose text stays their JSON until the host that reads them has
  # moved to their structured content.
  # A host reads post's, reply's and identity_status's text as a map until
  # it moves those calls to their structured content.
  @json_text_writes ~w(post reply identity_status)

  # The tools that use the account's OAuth session through the Spaces
  # helper: groups, notes, invites, and the first view of the account.
  @spaces_tools AtMcp.MCP.ToolSet.notes() ++
                  ~w(get_account_context create_group join_group leave_group invite_to_group
                     get_join_requests get_group_members approve_join_request deny_join_request
                     remove_group_member confirm_group_membership preview_group_app
                     approve_group_app add_group_admin report_in_group
                     get_my_group_moderation appeal_group_moderation)

  @doc """
  A Spaces tool's result, with the account's browser sign-in notice
  (`AtMcp.Spaces.SignIns.notice/1`) after its text from two days before the
  sign-in ends: the agent sees it, and can tell its principal.
  """
  def sign_in_notice({:ok, response, state} = result, name, _state)
      when name in @spaces_tools and is_map(response) do
    with effects when not is_nil(effects) <- Map.get(state, :effects),
         did when is_binary(did) <- AtMcp.Effects.session_did(effects),
         text when is_binary(text) <- AtMcp.Spaces.SignIns.notice(did) do
      content = Map.get(response, :content, []) ++ [%{type: "text", text: text}]
      {:ok, Map.put(response, :content, content), state}
    else
      _ -> result
    end
  catch
    :exit, _ -> result
  end

  def sign_in_notice(result, _name, _state), do: result

  @doc """
  Appends the server notices this tool call got and the session hasn't
  shown yet, one text item each (`AtMcp.ServerNotices`).
  """
  def server_notices({:ok, response, state} = result, effects) when is_map(response) do
    case AtMcp.ServerNotices.take(effects) do
      [] ->
        result

      sentences ->
        content =
          Map.get(response, :content, []) ++ for(s <- sentences, do: %{type: "text", text: s})

        {:ok, Map.put(response, :content, content), state}
    end
  end

  def server_notices(result, _effects), do: result

  @doc "The writes (and status tools) whose text stays their JSON."
  def json_text_writes, do: @json_text_writes

  @doc "As `shape/3`, with the tool's name, which a write's sentence needs."
  def shape(result, format, true, _name), do: shape(result, format, true)

  def shape({:ok, response, state} = result, format, false, name) when is_map(response) do
    structured = Map.get(response, :structuredContent)

    cond do
      format == "json" or name in @json_text_writes or Map.get(response, :isError) == true or
          not is_map(structured) ->
        result

      true ->
        data = structured |> SchemaPolicy.json_compatible() |> Jason.encode!() |> Jason.decode!()

        case AtMcp.Reading.written(name, data) do
          text when is_binary(text) ->
            # Only the summary's JSON is replaced; notes added after it (a web
            # link resolved, say) stay.
            {content, _} =
              Enum.map_reduce(Map.get(response, :content, []), false, fn
                %{type: "text"}, false -> {%{type: "text", text: text}, true}
                item, done -> {item, done}
              end)

            {:ok, %{response | content: content}, state}

          nil ->
            result
        end
    end
  end

  def shape(result, _format, _read?, _name), do: result

  # The backend has already acted. A contract check must never turn that
  # result into a claim that it failed, even when the check times out or finds
  # a defect. Log only the category and tool, never account data or validation
  # messages (which can include response contents).
  def validate({:ok, response, _state} = result, name, schemas) do
    data = Map.get(response, :structuredContent) || Map.get(response, "structuredContent")

    if data do
      case SchemaPolicy.validate(SchemaPolicy.json_compatible(data), Map.fetch!(schemas, name)) do
        :ok ->
          :ok

        {:error, {:schema_validation_timeout, _}} ->
          Logger.warning("AtMcp MCP #{name}: returning unvalidated result (validation timeout)")

        {:error, _} ->
          Logger.error("AtMcp MCP #{name}: returning unvalidated result (output schema mismatch)")
      end
    end

    result
  end

  def validate(result, _name, _schemas), do: result
end
