defmodule KuiperCoordinatorWeb.Admin.JobsLive do
  @moduledoc """
  The jobs the coordinator saw, from the run history: queued first, then running, then the rest
  newest first, with where each ran or why it waits. Search and the status filter run in the
  database and are kept in the URL, as is the job open in the drawer.
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.{AgentRegistry, RunHistory}
  alias KuiperCoordinator.Admin.{Dashboard, Fleet}
  alias KuiperCoordinatorWeb.JobDrawer

  @refresh_ms 5_000
  @limit 200

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())
      :timer.send_interval(@refresh_ms, :refresh)
    end

    {:ok, assign(socket, page_title: "Jobs")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] in RunHistory.job_statuses(), do: params["status"], else: ""

    {:noreply,
     socket |> assign(q: text(params["q"]), status: status, job_key: params["job"]) |> load()}
  end

  defp text(v) when is_binary(v), do: String.trim(v)
  defp text(_), do: ""

  defp load(socket) do
    dash = Dashboard.build()
    now = System.system_time(:millisecond)

    jobs =
      RunHistory.list_jobs(limit: @limit, status: socket.assigns.status, search: socket.assigns.q)

    oldest = jobs |> Enum.map(& &1.seen_at) |> Enum.min(fn -> now end)
    runs = RunHistory.last_runs_for_jobs(Enum.map(jobs, & &1.job_key), oldest - 60_000)
    pending = Map.new(dash.pending_jobs, &{&1.job_key, &1})

    assign(socket,
      failures_24h: dash.failures_24h,
      hosts: Map.new(dash.agents, &{&1.agent_id, &1.hostname}),
      rows: jobs |> Enum.map(&row(&1, runs, pending, now)) |> Enum.sort_by(& &1.order),
      full?: length(jobs) == @limit,
      job: JobDrawer.load(socket.assigns.job_key, dash)
    )
  end

  defp row(job, runs, pending, now) do
    {status, tone, label} = Fleet.job_status(job)
    run = Map.get(runs, job.job_key)
    at = event_at(status, job)
    waiting = status == :queued && Map.get(pending, job.job_key)

    # jobs recorded before the history kept their labels only have the runner's or the queue's
    labels =
      Enum.find(
        [job.labels, run && run.labels, waiting && waiting.labels],
        [],
        &(&1 not in [nil, false, []])
      )

    %{
      key: job.job_key,
      repository: job.repository,
      job_name: job.job_name,
      workflow_name: job.workflow_name,
      labels: labels,
      os: Fleet.guest_os(labels, run && run.image),
      guest: Fleet.guest(labels, run && run.image),
      status: status,
      tone: tone,
      label: label,
      hostname: run && (run.hostname || run.agent_id),
      pending: waiting,
      at: at,
      ago: Dashboard.format_age(div(now - at, 1000)),
      # queued jobs oldest first, then running, then the rest by their last event
      order:
        case status do
          :queued -> {0, at}
          :running -> {1, -at}
          _ -> {2, -at}
        end
    }
  end

  defp event_at(:queued, job), do: job.seen_at
  defp event_at(:running, job), do: job.started_at
  defp event_at(_done, job), do: job.completed_at || job.started_at || job.seen_at

  defp stamp(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M:%S UTC")

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}
  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}
  def handle_info({:agent_event, _, _}, socket), do: {:noreply, socket}
  def handle_info(_agent_change, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("filter", params, socket) do
    status = if params["status"] in RunHistory.job_statuses(), do: params["status"], else: ""
    {:noreply, push_patch(socket, to: page_path(text(params["q"]), status, nil), replace: true)}
  end

  defp page_path(q, status, job) do
    query = Enum.reject([q: q, status: status, job: job], fn {_, v} -> v in [nil, ""] end)
    ~p"/admin/jobs?#{query}"
  end

  @cols "grid-cols-[1fr_auto] md:grid-cols-[2fr_1fr_1.5fr_.8fr_.8fr]"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :cols, @cols)

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:jobs}
    >
      <.page_header live>Jobs</.page_header>

      <.section_header count={length(@rows)} count_id="job-count">
        Workflow jobs
        <:aside>
          <form
            id="job-filter"
            phx-change="filter"
            phx-submit="filter"
            class="flex max-w-full min-w-0 flex-wrap items-center gap-2.5"
          >
            <label class="input w-56 max-w-full max-sm:w-full">
              <.icon name="hero-magnifying-glass" class="size-4 text-secondary" />
              <input
                name="q"
                value={@q}
                type="search"
                aria-label="Filter jobs"
                placeholder="Filter jobs"
                phx-debounce="200"
              />
            </label>
            <.pick
              name="status"
              value={@status}
              label="Status"
              options={[
                {"", "All jobs"} | Enum.map(RunHistory.job_statuses(), &{&1, String.capitalize(&1)})
              ]}
            />
          </form>
        </:aside>
      </.section_header>

      <div class="panel rows" id="jobs">
        <div class={["rows-head", @cols]}>
          <span>Repository / Job</span>
          <span class="max-md:hidden">Guest</span>
          <span class="max-md:hidden">Agent or queue reason</span>
          <span>Status</span>
          <span class="justify-self-end max-md:hidden">Event time</span>
        </div>
        <.link
          :for={r <- @rows}
          id={"job-#{r.key}"}
          patch={page_path(@q, @status, r.key)}
          phx-click={JobDrawer.remember()}
          class={["gap-y-1", @cols]}
          data-status={r.status}
        >
          <.job_title repository={r.repository} job={r.job_name} fallback={r.workflow_name} />
          <span class="flex min-w-0 items-center gap-2 text-secondary max-md:hidden">
            <.os_icon os={r.os} />
            <span class="truncate">{r.guest || Enum.join(r.labels, ", ")}</span>
          </span>
          <span class="min-w-0 truncate max-md:col-span-full max-md:row-start-2 max-md:text-[13px]">
            <.state :if={r.pending} tone={elem(Fleet.queue_reason(r.pending, @hosts), 0)}>
              {elem(Fleet.queue_reason(r.pending, @hosts), 1)}
            </.state>
            <span :if={!r.pending && r.hostname}>{r.hostname}</span>
            <span :if={!r.pending && !r.hostname} class="text-secondary">&mdash;</span>
          </span>
          <.state tone={r.tone} class="max-md:justify-self-end">{r.label}</.state>
          <time class="justify-self-end text-secondary max-md:hidden" title={stamp(r.at)}>
            {r.ago} ago
          </time>
        </.link>
        <.empty :if={@rows == []} id="jobs-empty" icon="hero-play-circle">
          {if @q == "" and @status == "",
            do: "No jobs yet. They show up here when a forge queues one for this fleet.",
            else: "No jobs match these filters."}
        </.empty>
      </div>
      <p :if={@full?} class="-mt-2 text-[13px] text-secondary" id="jobs-limit">
        Showing the newest {length(@rows)} that match. Filter to find older ones. The history keeps {RunHistory.retention_days()} days.
      </p>

      <JobDrawer.job_drawer :if={@job} job={@job} close={page_path(@q, @status, nil)} />
    </Layouts.admin>
    """
  end
end
