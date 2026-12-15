defmodule KuiperCoordinatorWeb.JobDrawer do
  @moduledoc """
  A job's details in a panel on the right: where it is, why it waits, the agent, runner and image
  it got, and its times in order. The pages that link to jobs open it with a `job` param, so it
  has a URL and closing it returns to the page under it.
  """
  use KuiperCoordinatorWeb, :html

  alias KuiperCoordinator.{Jobs, RunHistory}
  alias KuiperCoordinator.Admin.{Dashboard, Fleet}

  @doc """
  What the drawer shows for the job `key`: nil without a key, `:not_found` for a job that's in
  neither the history nor the queue. `dash` is a `Dashboard.build/0` the page already has, used
  for a queued job's reason.
  """
  def load(key, dash \\ nil)
  def load(key, _dash) when key in [nil, ""], do: nil

  def load(key, dash) do
    job = RunHistory.get_job(key)
    pending = Jobs.get_pending(key)

    if job || pending do
      view(key, job, pending, dash)
    else
      :not_found
    end
  end

  defp view(key, job, pending, dash) do
    now = System.system_time(:millisecond)
    seen = if job, do: job.seen_at, else: DateTime.to_unix(pending.inserted_at, :millisecond)

    # a runner is requested after the job is seen, the slack covers clocks a little apart
    runs = RunHistory.runs_for_job(key, seen - 60_000)
    last = List.last(runs)

    # rows from before the history kept a job's labels only have the queue's or the runner's
    labels =
      Enum.find(
        [job && job.labels, pending && pending.job_labels, last && last.labels],
        [],
        &(&1 not in [nil, false, []])
      )

    image = last && last.image
    status = if job, do: Fleet.job_status(job), else: {:queued, :warning, "Queued"}

    %{
      key: key,
      forge: key |> String.split(":", parts: 2) |> hd(),
      repository: (job && job.repository) || (pending && pending.repository),
      workflow_name: (job && job.workflow_name) || (pending && pending.workflow_name),
      job_name: (job && job.job_name) || (pending && pending.job_name),
      labels: labels,
      os: Fleet.guest_os(labels, image),
      guest: Fleet.guest(labels, image),
      status: status,
      reason: elem(status, 0) == :queued && pending && reason(key, dash),
      image: image,
      agent_id: last && last.agent_id,
      hostname: last && last.hostname,
      runner_name: (job && job.runner_name) || (last && last.runner_name),
      attempts: length(runs),
      timer: timer(status, job, seen, now),
      events: events(job, runs)
    }
  end

  defp reason(key, dash) do
    dash = dash || Dashboard.build()
    hosts = Map.new(dash.agents, &{&1.agent_id, &1.hostname})

    case Enum.find(dash.pending_jobs, &(&1.job_key == key)) do
      nil -> nil
      pending -> Fleet.queue_reason(pending, hosts)
    end
  end

  defp timer({:queued, _, _}, _job, seen, now), do: {"Waiting", now - seen}
  defp timer({:running, _, _}, job, _seen, now), do: {"Running", now - job.started_at}

  defp timer(_done, %{started_at: from, completed_at: to}, _seen, _now)
       when is_integer(from) and is_integer(to) and to >= from,
       do: {"Duration", to - from}

  defp timer(_done, _job, _seen, _now), do: {"Duration", nil}

  # the job's and its runners' times, oldest first
  defp events(job, runs) do
    forge_start? = not Enum.any?(runs, & &1.job_started_at)

    job_events =
      if job do
        [
          {job.queued_at, "Queued on the forge"},
          {job.seen_at, "Seen by the coordinator"},
          forge_start? && {job.started_at, "Job started"},
          {job.completed_at,
           "Job finished" <> if(job.conclusion, do: ": #{job.conclusion}", else: "")}
        ]
      else
        []
      end

    run_events =
      Enum.flat_map(runs, fn r ->
        [
          {r.requested_at, "Runner #{r.runner_name} requested on #{r.hostname || r.agent_id}"},
          {r.acked_at, "Agent accepted the runner"},
          {r.started_at, "Runner online"},
          {r.job_started_at, "Job started on #{r.runner_name}"},
          {r.finished_at,
           "Runner #{outcome(r.outcome)}" <> if(r.error, do: ": #{r.error}", else: "")}
        ]
      end)

    (job_events ++ run_events)
    |> Enum.filter(&(is_tuple(&1) and is_integer(elem(&1, 0))))
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp outcome("command_failed"), do: "command failed"
  defp outcome(nil), do: "ended"
  defp outcome(other), do: other

  defp stamp(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%b %d %H:%M:%S")

  @doc "What a link that opens the drawer runs on click, so closing it returns the focus there."
  def remember(js \\ %JS{}), do: JS.push_focus(js)

  attr :job, :any, required: true, doc: "from `load/2`"
  attr :close, :string, required: true, doc: "the page's path without the drawer"

  def job_drawer(assigns) do
    assigns = assign(assigns, :shut, JS.patch(assigns.close) |> JS.pop_focus())

    ~H"""
    <div id="job-drawer-shade" class="drawer-shade" phx-click={@shut} aria-hidden="true"></div>
    <aside
      id="job-drawer"
      class="drawer-panel"
      role="dialog"
      aria-modal="true"
      aria-labelledby="job-drawer-title"
      phx-window-keydown={@shut}
      phx-key="Escape"
    >
      <.focus_wrap id="job-drawer-box" phx-mounted={JS.focus(to: "#job-drawer-close")}>
        <div class="sticky top-0 z-10 flex items-start justify-between gap-4 border-b border-base-300 bg-base-100 p-[26px] max-sm:p-[18px]">
          <div class="min-w-0">
            <p :if={is_map(@job) and @job.repository} class="mb-2 truncate text-secondary">
              {@job.repository}
            </p>
            <h2 id="job-drawer-title" class="text-[22px] [overflow-wrap:anywhere]">
              {if is_map(@job),
                do: @job.job_name || @job.workflow_name || "Job",
                else: "Job not found"}
            </h2>
          </div>
          <button
            type="button"
            id="job-drawer-close"
            class="btn btn-square btn-ghost"
            aria-label="Close"
            phx-click={@shut}
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>

        <p :if={@job == :not_found} id="job-drawer-missing" class="p-[26px] text-secondary">
          This job isn't in the queue or the run history. The history keeps {RunHistory.retention_days()} days.
        </p>

        <div :if={is_map(@job)} class="grid gap-6 p-[26px] max-sm:p-[18px]">
          <div class="flex items-center justify-between gap-3">
            <.state tone={elem(@job.status, 1)} id="job-drawer-status">{elem(@job.status, 2)}</.state>
            <code class="truncate text-secondary" title={@job.key}>{@job.key}</code>
          </div>

          <div
            :if={@job.reason}
            id="job-drawer-reason"
            class="alert alert-warning flex-col items-start gap-1"
            role="status"
          >
            <strong>{elem(@job.reason, 1)}</strong>
            <span class="text-secondary">
              Needs an agent whose labels cover {Enum.join(@job.labels, ", ")}.
            </span>
          </div>

          <dl class="grid grid-cols-2 gap-x-6 gap-y-[18px]" id="job-drawer-facts">
            <.fact label="Guest">
              <span class="flex items-center gap-2">
                <.os_icon os={@job.os} /> {@job.guest || "Not in the labels"}
              </span>
            </.fact>
            <.fact label="Agent">
              <.link
                :if={@job.agent_id}
                navigate={~p"/admin/agents/#{@job.agent_id}"}
                class="text-info hover:underline"
              >
                {@job.hostname || @job.agent_id}
              </.link>
              <span :if={!@job.agent_id} class="text-secondary">Awaiting assignment</span>
            </.fact>
            <.fact label="Image">
              <code :if={@job.image} class="[overflow-wrap:anywhere]">{@job.image}</code>
              <span :if={!@job.image} class="text-secondary">&mdash;</span>
            </.fact>
            <.fact label="Runner">
              <code :if={@job.runner_name} class="[overflow-wrap:anywhere]">{@job.runner_name}</code>
              <span :if={!@job.runner_name} class="text-secondary">&mdash;</span>
            </.fact>
            <.fact label={elem(@job.timer, 0)}>
              <code>{KuiperCoordinator.RunHistory.Summary.fmt_short(elem(@job.timer, 1))}</code>
            </.fact>
            <.fact label="Runners made">{@job.attempts}</.fact>
          </dl>

          <div :if={@job.labels != []}>
            <h3 class="mb-2.5">Labels</h3>
            <div class="flex flex-wrap gap-1">
              <code :for={l <- @job.labels} class="badge">{l}</code>
            </div>
          </div>

          <div>
            <h3 class="mb-2.5">
              Lifecycle <span class="ml-1 text-[13px] font-normal text-secondary">UTC</span>
            </h3>
            <ol id="job-drawer-events" class="grid gap-2.5">
              <li :for={{at, text} <- @job.events} class="grid grid-cols-[122px_1fr] gap-3">
                <time class="text-secondary">{stamp(at)}</time>
                <span class="[overflow-wrap:anywhere]">{text}</span>
              </li>
            </ol>
            <p :if={@job.events == []} class="text-secondary">No times recorded for this job.</p>
          </div>
        </div>
      </.focus_wrap>
    </aside>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div class="min-w-0">
      <dt class="mb-1 text-[13px] text-secondary">{@label}</dt>
      <dd>{render_slot(@inner_block)}</dd>
    </div>
    """
  end
end
