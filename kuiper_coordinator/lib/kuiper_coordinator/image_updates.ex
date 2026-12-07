defmodule KuiperCoordinator.ImageUpdates do
  @moduledoc """
  Coordinator-managed VM image updates (#47): per-agent schedules, and sending an
  UpdateImagesCommand to an agent now or when its schedule comes due. The agent refreshes only
  images its own config names (D1); the coordinator just says when.
  """
  import Ecto.Query

  alias KuiperCoordinator.ImageUpdates.Schedule
  alias KuiperCoordinator.Repo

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

  @doc """
  Sends an UpdateImagesCommand to a connected agent that reports supports_image_updates.
  Placeholder until the proto from #47 lands: nothing can be sent yet.
  """
  def send_update(_agent_id), do: {:error, :unsupported}
end
