defmodule KuiperCoordinator.ImageUpdates.Scheduler do
  @moduledoc """
  Checks the image-update schedules every minute and sends an update to each agent that is due.
  A due agent that doesn't support image updates is skipped until its next interval. One that
  isn't connected, is busy (already updating), or doesn't answer in time isn't counted as run:
  it's tried again each tick, so an agent that reconnects gets its update within a minute.
  Sends run concurrently, each capped at `:send_timeout_ms`, so one silent agent can't hold up
  the others. The send is a 1-arity fun of the agent id (`:send`) so tests can swap it.
  """
  use GenServer
  require Logger

  alias KuiperCoordinator.ImageUpdates

  @tick :timer.minutes(1)
  # ImageUpdates.send_update waits up to 15s for the agent's ack
  @send_timeout 20_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "The supervised scheduler, or nil when `image_update_scheduler: false` (tests)."
  def child do
    if Application.get_env(:kuiper_coordinator, :image_update_scheduler, true),
      do: __MODULE__,
      else: nil
  end

  @doc "Runs one check now (tests, and the first tick)."
  def tick(server \\ __MODULE__, now \\ DateTime.utc_now()),
    do: GenServer.call(server, {:tick, now}, :infinity)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @tick)
    if interval, do: :timer.send_interval(interval, :tick)

    {:ok,
     %{
       send: Keyword.get(opts, :send, &ImageUpdates.send_update/1),
       send_timeout: Keyword.get(opts, :send_timeout_ms, @send_timeout)
     }}
  end

  @impl true
  def handle_call({:tick, now}, _from, state), do: {:reply, run_due(state, now), state}

  @impl true
  def handle_info(:tick, state) do
    run_due(state, DateTime.utc_now())
    {:noreply, state}
  end

  # Not counted as run, so tried again next tick.
  @retry [{:error, :busy}, {:error, :not_connected}, {:error, :timeout}]

  defp run_due(state, now) do
    due = ImageUpdates.due(now)

    due
    |> Task.async_stream(fn s -> state.send.(s.agent_id) end,
      timeout: state.send_timeout,
      on_timeout: :kill_task,
      ordered: true,
      max_concurrency: 16
    )
    |> Enum.zip(due)
    |> Enum.map(fn {res, s} ->
      result =
        case res do
          {:ok, r} -> r
          {:exit, :timeout} -> {:error, :timeout}
          {:exit, reason} -> {:error, {:exit, reason}}
        end

      log_skip(s.agent_id, result)

      if result not in @retry, do: {:ok, _} = ImageUpdates.mark_run(s, now)
      {s.agent_id, result}
    end)
  end

  # A busy agent is retried every tick while a long pull runs; keep that out of warnings.
  defp log_skip(_agent_id, :ok), do: :ok

  defp log_skip(agent_id, {:error, :busy}),
    do: Logger.info("scheduled image update for #{agent_id} waiting: agent is busy")

  defp log_skip(agent_id, result),
    do: Logger.warning("scheduled image update for #{agent_id} skipped: #{inspect(result)}")
end
