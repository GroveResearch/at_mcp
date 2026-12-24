defmodule AtMcp.Accounts.Operation do
  @moduledoc false
  alias AtMcp.Inbound.Store

  # Runtime work may block on supervision or a PDS. Policy mutations always
  # return to Accounts, which rejects an obsolete operation before committing.
  def run(owner, token, command) do
    context = {owner, token}

    try do
      execute(context, command)
    rescue
      _ -> {:error, :invalid_configuration}
    catch
      :throw, :superseded -> :superseded
      :exit, _ -> {:error, :account_runtime_unavailable}
    end
  end

  defp execute(ctx, {:start, id, opts, replace?}) do
    if replace?, do: stop(ctx, id)
    prepare(ctx, id, opts, false, true)
  end

  defp execute(ctx, {:stop, ids}) do
    Enum.each(ids, &stop(ctx, &1))
    :ok
  end

  defp execute(ctx, {:cleanup, ids}) do
    Enum.each(ids, &stop(ctx, &1))
    {:error, :account_runtime_unavailable}
  end

  defp execute(ctx, {:reconnect, id, opts, configs, ids}) do
    Enum.each(ids, &stop(ctx, &1))

    if Enum.all?(ids, &is_nil(AtMcp.Identity.whereis(&1))),
      do: reconnect_group(ctx, id, opts, configs),
      else: {:error, :account_runtime_unavailable}
  end

  defp execute(ctx, {:recover, id, opts}) do
    live = AtMcp.Identity.whereis(id)

    cond do
      disconnected?(id) ->
        stop(ctx, id)

      is_pid(live) and id not in AtMcp.Identities.list_ids() ->
        {:error, :account_runtime_unavailable}

      Store.ready(id) == :ok ->
        {:ok, live}

      # at_mcp's own retry of a failed start, on a timer: no operator asked,
      # so its sign-in waits like any other (no priority).
      opts ->
        prepare(ctx, id, opts, false, false)

      is_pid(live) ->
        prepare_existing(ctx, id)

      true ->
        {:error, :configuration_required}
    end
  end

  defp execute(ctx, {:reload, plan}) do
    stop_failed =
      Enum.reduce(plan.stop, MapSet.new(), fn id, failed ->
        stop(ctx, id)
        if is_nil(AtMcp.Identity.whereis(id)), do: failed, else: MapSet.put(failed, id)
      end)

    for id <- plan.forget, not MapSet.member?(stop_failed, id) do
      :ok = account(ctx, {:forget, id})
      AtMcp.Accounts.Unavailable.clear(id)
    end

    results =
      Enum.map(Enum.sort(plan.changed), fn id ->
        result =
          cond do
            MapSet.member?(stop_failed, id) -> {:error, :account_runtime_unavailable}
            plan.previously_disconnected[id] -> {:error, :account_disconnected}
            disconnected?(id) -> reconnect_group(ctx, id, plan.configs[id], plan.configs)
            true -> prepare(ctx, id, plan.configs[id], false, true)
          end

        case result do
          {:ok, _} ->
            %{id: id, status: "ready"}

          {:error, :account_disconnected} ->
            %{id: id, status: "disconnected"}

          error ->
            # Why, so a rate limit or a refusal isn't a bare "unavailable"
            # (AtMcp.Accounts.Unavailable keeps no credential).
            Map.merge(%{id: id, status: "unavailable"}, AtMcp.Accounts.Unavailable.reason(error))
        end
      end)

    {:ok,
     %{
       accounts: Enum.sort_by(results ++ reused(plan.reused, stop_failed), & &1.id),
       stop_failed: Enum.sort(stop_failed),
       removed: Enum.sort(plan.removed),
       changed_fields: plan.changed_fields,
       unchanged: plan.unchanged,
       # Nothing to apply for these, and they don't run: unchanged alone
       # would read as running (#652).
       not_running: not_running(Map.keys(plan.configs) -- plan.changed),
       dids: Map.get(plan, :dids, %{})
     }}
  end

  # Refused, each by itself: its name already belongs to another account.
  defp reused(reused, stop_failed) do
    for {id, %{was: was, did: did, ran?: ran?}} <- reused do
      old =
        cond do
          MapSet.member?(stop_failed, id) ->
            "The old account still runs under this name, because it couldn't be stopped: restart the service. "

          ran? ->
            "The old account still ran under this name, and this reload stopped it. "

          true ->
            ""
        end

      %{
        id: id,
        status: "unavailable",
        reason: "account_identity_changed",
        retried: false,
        message:
          "Not started: the name #{id} belonged to another account here (#{was}), and a name keeps its account. #{old}" <>
            "Save #{did} under another name. If it is an agent that still waits for its principal, first wait until they have endorsed it (at_mcp-accounts setup #{id} --resume says whether they have). Then run at_mcp-accounts remove #{id}, and add-agent OTHER_NAME --did #{AtMcp.Shell.quote(did)} --key-file FILE for an account with a login key (remove leaves the file), or add OTHER_NAME for one with an app password. Give it its own wake, delivery and write limit again if it had any, since remove drops them. Then reload, and give its client a new connection, with the same scope and other options as before. " <>
            "If #{id} is still #{was}, and its DID was only mistyped in the accounts file, correct it there instead, then run at_mcp-accounts reload and at_mcp-accounts reconnect #{id}."
      }
    end
  end

  defp not_running(ids) do
    for id <- Enum.sort(ids), Store.ready(id) != :ok do
      if disconnected?(id),
        do: %{id: id, status: "disconnected"},
        else:
          Map.merge(
            %{id: id, status: "unavailable"},
            # Being started: no reason yet.
            AtMcp.Accounts.Unavailable.get(id) ||
              %{reason: "starting", retried: true, message: "It is starting."}
          )
    end
  end

  defp reconnect_group(ctx, id, opts, configs) do
    with {:ok, _} <- prepare(ctx, id, opts, true, true) do
      records = Store.accounts()
      did = records[id].did
      ids = for {other, r} <- records, other == id or (is_binary(did) and r.did == did), do: other
      claim(ctx, ids)
      available = Enum.filter(ids, &Map.has_key?(configs, &1))

      result =
        Enum.reduce_while(available, {:ok, []}, fn other, {:ok, started} ->
          case prepare(ctx, other, Map.fetch!(configs, other), true, true) do
            {:ok, pid} -> {:cont, {:ok, [{other, pid} | started]}}
            error -> {:halt, error}
          end
        end)

      result =
        with {:ok, ready} <- result, :ok <- account(ctx, {:enable, ids, ready}), do: {:ok, ready}

      case result do
        {:ok, ready} ->
          {_, pid} = List.keyfind(ready, id, 0)
          {:ok, pid}

        error ->
          {:ok, disconnected_ids} = account(ctx, {:disconnect, id})
          Enum.each(Enum.uniq(disconnected_ids ++ available), &stop(ctx, &1))
          error
      end
    end
  end

  defp prepare_existing(ctx, id) do
    pid = AtMcp.Identity.whereis(id)
    effects = GenServer.whereis(AtMcp.Identity.effects_name(id))

    result =
      with :ok <- authenticate(effects, true, false),
           :ok <- bind(ctx, id, AtMcp.Effects.session_did(effects), true) do
        account(ctx, {:enable, [id], [{id, pid}]})
      end

    if result == {:error, {:authentication_failed, :not_connected}}, do: stop(ctx, id)
    result
  end

  # `priority?`: the account's operator asked for this (start, reload,
  # reconnect), not at_mcp's own retry.
  defp prepare(ctx, id, opts, reconnect?, priority?) do
    claim(ctx, [id])
    :ok = account(ctx, {:starting, id, true})

    result =
      with {:ok, pid} <- AtMcp.Identities.start_identity_runtime(opts),
           effects when is_pid(effects) <- GenServer.whereis(AtMcp.Identity.effects_name(id)),
           :ok <- authenticate(effects, reconnect?, priority?),
           :ok <- bind(ctx, id, AtMcp.Effects.session_did(effects), reconnect?) do
        if reconnect? do
          {:ok, pid}
        else
          if disconnected?(id) do
            {:error, :account_disconnected}
          else
            with :ok <- account(ctx, {:enable, [id], [{id, pid}]}), do: {:ok, pid}
          end
        end
      else
        {:error, _} = error -> error
        _ -> {:error, :account_runtime_unavailable}
      end

    :ok = account(ctx, {:starting, id, false})

    case result do
      {:ok, _} ->
        AtMcp.Accounts.Unavailable.clear(id)

      error ->
        AtMcp.Accounts.Unavailable.put(id, AtMcp.Join.pending_said(error, opts))
        stop(ctx, id)
    end

    result
  end

  defp authenticate(effects, required?, priority?) do
    case AtMcp.Effects.authenticate(effects, priority: priority?) do
      {:ok, _} -> :ok
      {:error, :not_connected} when not required? -> :ok
      {:error, reason} -> {:error, {:authentication_failed, reason}}
    end
  end

  defp bind(ctx, id, did, reconnect?) do
    previous = get_in(Store.accounts(), [id, :did])

    if reconnect? and is_binary(previous) and previous != did,
      do: {:error, :account_identity_changed},
      else: account(ctx, {:bind, id, did})
  end

  defp stop(ctx, id) do
    claim(ctx, [id])
    # Barrier: an interrupted worker may already have queued start_child. Wait
    # for that request before resolving the exact runtime to stop.
    _ = DynamicSupervisor.which_children(AtMcp.Identities)
    claim(ctx, [id])
    AtMcp.Identities.stop_identity(id)
  end

  defp disconnected?(id) do
    records = Store.accounts()
    r = records[id]

    is_nil(r) or r.disabled or
      (is_binary(r.did) and
         Enum.any?(records, fn {_, other} ->
           other.did == r.did and other.disabled
         end))
  end

  defp claim(ctx, ids), do: request(ctx, {:claim, ids})
  defp account(ctx, action), do: request(ctx, {:account, action})

  defp request({owner, token}, command) do
    case GenServer.call(owner, {:operation, token, command}, :infinity) do
      :superseded -> throw(:superseded)
      result -> result
    end
  end
end
