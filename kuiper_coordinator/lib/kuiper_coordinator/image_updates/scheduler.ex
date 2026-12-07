defmodule KuiperCoordinator.ImageUpdates.Scheduler do
  @moduledoc """
  Checks the image-update schedules every minute and sends an update to each agent that is due.
  A due agent that isn't connected, or doesn't support image updates, is skipped until its next
  interval. A busy agent (already updating) isn't counted as run: it's tried again next tick. The send goes through `:image_update_sender` (a 1-arity fun of the agent id) so tests
  can swap it.
  """
  use GenServer
  require Logger

  alias KuiperCoordinator.ImageUpdates

  @tick :timer.minutes(1)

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
    do: GenServer.call(server, {:tick, now})

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @tick)
    if interval, do: :timer.send_interval(interval, :tick)
    {:ok, %{send: Keyword.get(opts, :send, &ImageUpdates.send_update/1)}}
  end

  @impl true
  def handle_call({:tick, now}, _from, state), do: {:reply, run_due(state, now), state}

  @impl true
  def handle_info(:tick, state) do
    run_due(state, DateTime.utc_now())
    {:noreply, state}
  end

  defp run_due(state, now) do
    for s <- ImageUpdates.due(now) do
      result = state.send.(s.agent_id)

      case result do
        :ok ->
          :ok

        other ->
          Logger.warning("scheduled image update for #{s.agent_id} skipped: #{inspect(other)}")
      end

      if result != {:error, :busy}, do: {:ok, _} = ImageUpdates.mark_run(s, now)
      {s.agent_id, result}
    end
  end
end
