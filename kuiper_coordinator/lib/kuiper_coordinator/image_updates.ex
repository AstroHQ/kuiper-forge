defmodule KuiperCoordinator.ImageUpdates do
  @moduledoc """
  Coordinator-managed VM image updates (#47): per-agent schedules, and sending an
  UpdateImagesCommand to an agent now or when its schedule comes due. The agent refreshes only
  images its own config names (D1); the coordinator just says when.
  """
  import Ecto.Query
  require Logger

  alias Cirunner.Agent.{AgentStatus, CommandAck, CommandResult, UpdateImagesCommand}
  alias KuiperCoordinator.AgentRegistry
  alias KuiperCoordinator.ImageUpdates.Schedule
  alias KuiperCoordinator.Repo

  @ack_timeout 15_000

  @doc "The agent's schedule, or nil when it has none."
  def get_schedule(agent_id), do: Repo.get(Schedule, agent_id)

  @doc """
  Creates or changes the agent's schedule. The next run is an interval from now whenever the
  interval changes or the schedule is switched on; switching off clears it.
  """
  def put_schedule(agent_id, attrs, now \\ DateTime.utc_now()) do
    current = get_schedule(agent_id) || %Schedule{agent_id: agent_id}
    changeset = Schedule.changeset(current, attrs)

    changeset =
      cond do
        not changeset.valid? ->
          changeset

        not Ecto.Changeset.get_field(changeset, :enabled) ->
          Ecto.Changeset.put_change(changeset, :next_run_at, nil)

        changeset.changes != %{} or is_nil(current.next_run_at) ->
          hours = Ecto.Changeset.get_field(changeset, :interval_hours)
          Ecto.Changeset.put_change(changeset, :next_run_at, DateTime.add(now, hours, :hour))

        true ->
          changeset
      end

    Repo.insert_or_update(changeset)
  end

  @doc "Enabled schedules whose next run is at or before `now`."
  def due(now \\ DateTime.utc_now()) do
    Repo.all(
      from s in Schedule,
        where: s.enabled and not is_nil(s.next_run_at) and s.next_run_at <= ^now,
        order_by: s.next_run_at
    )
  end

  @doc """
  Marks a run at `now` and moves the next one an interval on, so a coordinator that was down
  runs a missed schedule once, not once per missed interval.
  """
  def mark_run(%Schedule{} = s, now \\ DateTime.utc_now()) do
    s
    |> Ecto.Changeset.change(
      last_run_at: now,
      next_run_at: DateTime.add(now, s.interval_hours, :hour)
    )
    |> Repo.update()
  end

  @doc "The images in the agent's last AgentStatus ([] when it isn't connected)."
  def images(agent_id) do
    case AgentRegistry.lookup(agent_id) do
      %{status: %AgentStatus{images: images}} -> images
      _ -> []
    end
  end

  @doc "True when the connected agent reports supports_image_updates."
  def supported?(agent_id) do
    match?(%{status: %AgentStatus{supports_image_updates: true}}, AgentRegistry.lookup(agent_id))
  end

  @doc """
  True when the connected agent reports supports_image_checks. An agent that updates images
  but predates check_only ignores that field and would run a check as a full update.
  """
  def checks_supported?(agent_id) do
    match?(%{status: %AgentStatus{supports_image_checks: true}}, AgentRegistry.lookup(agent_id))
  end

  @doc """
  Sends an UpdateImagesCommand for `names` (empty = every image the agent can update) to a
  connected agent that reports supports_image_updates, and waits for its ack. The pull itself
  runs on the agent; its UpdateImagesResult arrives later as an `{:agent_event, id, {:result, _}}`
  broadcast. An agent already updating refuses ("already running"): `{:error, :busy}`, which callers treat
  as not run rather than failed.
  """
  def send_update(agent_id, names \\ []) do
    case send_command(agent_id, names, false) do
      {:ok, _command_id} -> :ok
      error -> error
    end
  end

  @doc """
  Asks the agent to check its images' digests without pulling anything (UpdateImagesCommand with
  check_only). Only sent to agents that report supports_image_checks, since an older agent would
  run it as a full update (`{:error, :unsupported}` otherwise). Refuses like `send_update/2`; on an accepted ack returns `{:ok, command_id}`, so
  the caller can tell the check's UpdateImagesResult from an update's. What the check finds
  arrives in the agent's next AgentStatus (ImageInfo.update_available and the digests).
  Every page following the agent hears `{:agent_event, id, {:image_check_sent, command_id}}`
  first, so they all tell the check's result from an update's.
  """
  def send_check(agent_id, names \\ []), do: send_command(agent_id, names, true)

  defp send_command(agent_id, names, check_only) do
    case AgentRegistry.lookup(agent_id) do
      nil ->
        {:error, :not_connected}

      # an agent without supports_image_checks would ignore check_only and pull
      %{status: %AgentStatus{supports_image_checks: false}} when check_only ->
        {:error, :unsupported}

      %{status: %AgentStatus{supports_image_updates: true}} ->
        command_id = Ecto.UUID.generate()
        cmd = %UpdateImagesCommand{command_id: command_id, images: names, check_only: check_only}
        # Tell every open page about a check before it's sent, so whichever page sees its
        # result reports it as a check, not as images updated
        if check_only,
          do: AgentRegistry.broadcast({:agent_event, agent_id, {:image_check_sent, command_id}})

        verb = if check_only, do: "check", else: "update"
        Logger.info("image #{verb} sent to #{agent_id} (#{describe(names)})")

        agent_id
        |> AgentRegistry.send_command(command_id, {:update_images, cmd}, @ack_timeout)
        |> reply()
        |> case do
          :ok -> {:ok, command_id}
          error -> error
        end

      _ ->
        {:error, :unsupported}
    end
  end

  defp reply({:ok, %CommandAck{accepted: true}}), do: :ok
  defp reply({:ok, %CommandResult{success: true}}), do: :ok
  defp reply({:ok, %{error: error}}), do: refusal(error)
  defp reply({:error, _} = error), do: error

  defp refusal(error) when error in [nil, ""], do: {:error, :refused}

  defp refusal(error) do
    if String.contains?(String.downcase(error), ["busy", "already running"]),
      do: {:error, :busy},
      else: {:error, error}
  end

  defp describe([]), do: "all images"
  defp describe(names), do: Enum.join(names, ", ")
end
