defmodule KuiperCoordinatorWeb.Admin.MetricsLive do
  @moduledoc """
  Fleet metrics (parity UI6, #67; Rust admin/metrics_routes.rs + metrics.html). The hosts' CPU,
  memory and storage, CI timings at P50 or P95 and a sortable comparison of the agents (resources
  as they are now, timings over the range), then the runner provisioning detail:
  header stats, outcome/provision/step/wait charts (Chart.js via the `MetricsCharts` hook, data
  in an escaped attribute), per-agent and per-image tables, runner installs and the job wait
  breakdown. Provider, range (unknown -> 7d), percentile and sort are in the URL.
  """
  use KuiperCoordinatorWeb, :live_view

  import KuiperCoordinatorWeb.MetricsComponents

  alias KuiperCoordinator.Admin.{Dashboard, Fleet}
  alias KuiperCoordinator.{Agents, HostMetrics, RunHistory}
  alias KuiperCoordinator.RunHistory.Summary

  @resources ~w(cpu memory storage)
  @sorts ~w(agent jobs queue runner runtime) ++ @resources

  defdelegate success_status(pct), to: KuiperCoordinatorWeb.MetricsComponents

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, page_title: "Fleet metrics")}

  @impl true
  def handle_params(params, _uri, socket) do
    range = Summary.parse_range(params["range"])
    now = System.system_time(:millisecond)
    since = now - Summary.range_ms(range)
    all_runs = RunHistory.runs_since(since)
    registered = Agents.list_agents()

    # an agent with no runs in the range still has a host to show
    providers =
      (all_runs ++ registered)
      |> Enum.map(& &1.agent_type)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    provider = if params["provider"] in providers, do: params["provider"], else: ""

    host_ids =
      if provider == "",
        do: :all,
        else: for(a <- registered, a.agent_type == provider, do: a.agent_id)

    hosts = HostMetrics.current(host_ids)
    of_provider = fn runs -> Enum.filter(runs, &(provider == "" or &1.agent_type == provider)) end

    runs = of_provider.(all_runs)
    jobs = jobs_of(RunHistory.jobs_since(since), runs, provider)
    finished = of_provider.(RunHistory.runs_finished_since(since))
    finished_jobs = RunHistory.jobs_of(finished)

    agents = Summary.by_agent(runs)
    steps = Summary.step_names(runs)
    pct = if params["pct"] == "p95", do: :p95, else: :p50
    sort = if params["sort"] in @sorts, do: params["sort"], else: "jobs"
    dir = if params["dir"] in ~w(asc desc), do: params["dir"], else: default_dir(sort)

    {:noreply,
     assign(socket,
       range: range,
       provider: provider,
       providers: Enum.sort(providers),
       pct: pct,
       sort: sort,
       dir: dir,
       runs: runs,
       host: HostMetrics.total(Map.values(hosts)),
       host_series: HostMetrics.series(since, now, host_ids),
       perf: Summary.performance(finished, finished_jobs, since, now),
       compare:
         finished
         |> Summary.performance_by_agent(finished_jobs, since)
         |> with_hosts(hosts, registered)
         |> sorted(sort, dir, pct),
       states: Map.new(Dashboard.build().agents, &{&1.agent_id, Fleet.state(&1)}),
       all: Summary.total(runs),
       agents: agents,
       images: Summary.by_image(runs),
       installs: Summary.by_install(runs),
       jobs: Summary.jobs(jobs, runs),
       steps: steps,
       charts: Jason.encode!(Summary.charts(runs, jobs, agents, steps, range, now))
     )}
  end

  # jobs have no provider, so with one chosen they're the jobs its runners were made for
  defp jobs_of(jobs, _runs, ""), do: jobs

  defp jobs_of(jobs, runs, _provider) do
    keys = for r <- runs, r.job_key, into: MapSet.new(), do: r.job_key
    Enum.filter(jobs, &(&1.job_key in keys))
  end

  # each row gets its host's current figures, and a host with no finished runs gets a row too
  defp with_hosts(rows, hosts, registered) do
    have = MapSet.new(rows, & &1.agent_id)
    none = Summary.stat([])

    idle =
      for a <- registered, is_map_key(hosts, a.agent_id), a.agent_id not in have do
        %{
          agent_id: a.agent_id,
          hostname: a.hostname,
          agent_type: a.agent_type,
          jobs: 0,
          queue: none,
          runner: none,
          runtime: none
        }
      end

    Enum.map(rows ++ idle, &Map.put(&1, :host, hosts[&1.agent_id]))
  end

  defp default_dir("agent"), do: "asc"
  defp default_dir(_), do: "desc"

  @doc "The comparison rows by `sort`, rows with no value for it last whatever the direction."
  def sorted(rows, sort, dir, pct) do
    value = fn row ->
      case sort do
        "agent" -> String.downcase(row.hostname || row.agent_id)
        "jobs" -> row.jobs
        kind when kind in @resources -> HostMetrics.pct(row[:host], String.to_existing_atom(kind))
        key -> row |> Map.fetch!(String.to_existing_atom(key)) |> Map.fetch!(pct)
      end
    end

    {known, unknown} = Enum.split_with(rows, &(value.(&1) != nil))
    Enum.sort_by(known, value, if(dir == "asc", do: :asc, else: :desc)) ++ unknown
  end

  @impl true
  def handle_event("filter", params, socket) do
    opts = [range: Summary.parse_range(params["range"]), provider: params["provider"] || ""]
    {:noreply, push_patch(socket, to: page_path(socket.assigns, opts))}
  end

  # the page's URL with `changes` over what it shows now, defaults left out
  defp page_path(assigns, changes) do
    now = [
      range: assigns.range,
      provider: assigns.provider,
      pct: to_string(assigns.pct),
      sort: assigns.sort,
      dir: assigns.dir
    ]

    opts = for {key, v} <- now, do: {key, Keyword.get(changes, key, v)}

    query =
      Enum.reject(opts, fn {key, v} ->
        v in [nil, ""] or {key, v} in [range: "7d", pct: "p50", sort: "jobs"] or
          (key == :dir and v == default_dir(opts[:sort]))
      end)

    ~p"/admin/metrics?#{query}"
  end

  # a second click on the sorted column turns it around
  defp sort_path(assigns, sort) do
    dir =
      cond do
        assigns.sort != sort -> default_dir(sort)
        assigns.dir == "asc" -> "desc"
        true -> "asc"
      end

    page_path(assigns, sort: sort, dir: dir)
  end

  # the agent page has the same ranges and percentiles, so the drill-in keeps them
  defp agent_path(assigns, agent_id) do
    query =
      Enum.reject([range: assigns.range, pct: to_string(assigns.pct)], fn pair ->
        pair in [range: "24h", pct: "p50"]
      end)

    ~p"/admin/agents/#{agent_id}?#{query}"
  end

  attr :page, :map, required: true
  attr :key, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block, required: true

  defp sort_head(assigns) do
    ~H"""
    <th
      class={@class}
      aria-sort={
        cond do
          @page.sort != @key -> "none"
          @page.dir == "asc" -> "ascending"
          true -> "descending"
        end
      }
    >
      <.link
        patch={sort_path(@page, @key)}
        id={"sort-#{@key}"}
        class="inline-flex items-center gap-1 hover:text-white"
      >
        {render_slot(@inner_block)}
        <.icon
          :if={@page.sort == @key}
          name={if @page.dir == "asc", do: "hero-chevron-up-micro", else: "hero-chevron-down-micro"}
          class="size-4 text-primary"
        />
      </.link>
    </th>
    """
  end

  defp state_dot(:online), do: "bg-success"
  defp state_dot(:paused), do: "bg-warning"
  defp state_dot(:offline), do: "bg-error"
  defp state_dot(_gone), do: "bg-secondary"

  # an agent that left the fleet still has runs in the history
  defp state_title(nil), do: "No longer registered"
  defp state_title(state), do: Fleet.state_label(state)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:metrics}
    >
      <.page_header>
        Fleet metrics
        <:actions>
          <form id="metrics-filter" phx-change="filter" class="flex flex-wrap items-center gap-2.5">
            <.pick
              name="provider"
              value={@provider}
              label="Provider"
              options={[{"", "All providers"} | Enum.map(@providers, &{&1, &1})]}
            />
            <.pick name="range" value={@range} label="Time range" options={Fleet.ranges()} />
          </form>
        </:actions>
      </.page_header>

      <.host_resources now={@host} series={@host_series}>
        <:aside>
          <span id="host-reporting">
            {@host.reporting} agent{if @host.reporting != 1, do: "s"} reporting
          </span>
        </:aside>
      </.host_resources>

      <.performance
        perf={@perf}
        pct={to_string(@pct)}
        pct_path={&page_path(assigns, pct: &1)}
      />

      <section id="comparison" class="grid gap-3.5">
        <.section_header count={length(@compare)}>
          Agent comparison
          <:aside>
            Resources now, {String.upcase(to_string(@pct))} over the {String.downcase(
              Fleet.range_label(@range)
            )}
          </:aside>
        </.section_header>
        <div class="panel overflow-x-auto">
          <.empty :if={@compare == []} id="comparison-empty" icon="hero-chart-bar">
            No runs finished in this range.
          </.empty>
          <table :if={@compare != []} class="table min-w-[940px]" id="compare">
            <thead>
              <tr>
                <.sort_head page={assigns} key="agent" class="sticky left-0 z-10">Agent</.sort_head>
                <.sort_head page={assigns} key="cpu" class="text-right">CPU</.sort_head>
                <.sort_head page={assigns} key="memory" class="text-right">Memory</.sort_head>
                <.sort_head page={assigns} key="storage" class="text-right">Storage</.sort_head>
                <.sort_head page={assigns} key="jobs" class="text-right">Finished runs</.sort_head>
                <.sort_head page={assigns} key="queue" class="text-right">Queue wait</.sort_head>
                <.sort_head page={assigns} key="runner" class="text-right">
                  Time to runner
                </.sort_head>
                <.sort_head page={assigns} key="runtime" class="text-right">Runtime</.sort_head>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @compare} id={"compare-#{row.agent_id}"}>
                <td class="sticky left-0 z-10 !bg-base-100">
                  <span class="flex items-center gap-2.5">
                    <i
                      class={["size-1.5 shrink-0 rounded-full", state_dot(@states[row.agent_id])]}
                      title={state_title(@states[row.agent_id])}
                    ></i>
                    <.link
                      navigate={agent_path(assigns, row.agent_id)}
                      class="font-bold hover:text-primary"
                    >
                      {row.hostname || row.agent_id}
                    </.link>
                  </span>
                </td>
                <td
                  :for={kind <- HostMetrics.kinds()}
                  data-resource={kind}
                  class={["text-right", nearly_full?(HostMetrics.pct(row.host, kind)) && "text-error"]}
                >
                  <code>{HostMetrics.fmt_pct(HostMetrics.pct(row.host, kind))}</code>
                </td>
                <td class="text-right"><code>{row.jobs}</code></td>
                <td :for={key <- [:queue, :runner, :runtime]} data-metric={key} class="text-right">
                  <code title={"from #{Map.fetch!(row, key).count} runs"}>
                    {Summary.fmt_short(Map.fetch!(Map.fetch!(row, key), @pct))}
                  </code>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <.section_header class="mt-2">
        Runner provisioning
        <:aside>Attempts by when they were requested</:aside>
      </.section_header>

      <section :if={@runs == []} class="panel">
        <.empty id="metrics-empty" icon="hero-chart-bar">
          No runners in the {String.downcase(Fleet.range_label(@range))}. History starts from when this coordinator was deployed.
        </.empty>
      </section>

      <div :if={@runs != []} class="grid grid-cols-2 gap-4 lg:grid-cols-4">
        <.tile label="Runner attempts" id="stat-runs" class="!bg-base-100">
          {@all.runs}
          <:sub>
            across {length(@agents)} agent{if length(@agents) != 1, do: "s"}<span :if={
              @all.running > 0
            }>, {@all.running} still running</span>
          </:sub>
        </.tile>
        <.tile
          label="Success rate"
          id="stat-success"
          class="!bg-base-100"
          title="completed / (completed + failed, lost or no answer)"
        >
          {pct(@all.success_pct)}
          <:sub>{@all.failures} failed</:sub>
        </.tile>
        <.tile
          label="Time to runner up, p95"
          id="stat-provision"
          class="!bg-base-100"
          title="CreateRunner sent until the runner is up"
        >
          {Summary.fmt_ms(@all.provision.p95)}
          <:sub>p50 {Summary.fmt_ms(@all.provision.p50)}</:sub>
        </.tile>
        <.tile
          label="Forge queue wait, p50"
          id="stat-wait"
          class="!bg-base-100"
          title="queued on the forge until a runner took it"
        >
          {Summary.fmt_ms(@jobs.wait.p50)}
          <:sub>
            {if @jobs.wait.count == 0,
              do: "needs GitHub or Forgejo webhooks",
              else: "p95 " <> Summary.fmt_ms(@jobs.wait.p95)}
          </:sub>
        </.tile>
      </div>

      <div
        :if={@runs != [] or @jobs.jobs > 0}
        id={"metrics-charts-#{@range}-#{@provider}"}
        phx-hook="MetricsCharts"
        phx-update="ignore"
        data-charts={@charts}
        class="grid gap-4 lg:grid-cols-2"
      >
        <section :if={@runs != []} class="panel lg:col-span-2">
          <.panel_header>
            Runner outcomes
            <:subtitle>Attempts by when they were requested, UTC</:subtitle>
          </.panel_header>
          <div class="relative h-64 px-[22px] pb-4"><canvas data-chart="outcomes"></canvas></div>
        </section>
        <section :if={@runs != []} class="panel">
          <.panel_header>
            Time to runner up, p95
            <:subtitle>CreateRunner sent until the runner is up, busiest agents</:subtitle>
          </.panel_header>
          <div class="relative h-64 px-[22px] pb-4"><canvas data-chart="provision"></canvas></div>
        </section>
        <section :if={@runs != []} class="panel">
          <.panel_header>
            Steps to runner up, p50
            <:subtitle>
              Reported by the agent; skipped steps count as 0. Older agents leave this blank
            </:subtitle>
          </.panel_header>
          <div class="relative h-64 px-[22px] pb-4"><canvas data-chart="phases"></canvas></div>
        </section>
        <section :if={@jobs.wait.count > 0} class="panel lg:col-span-2">
          <.panel_header>
            Forge queue wait
            <:subtitle>Queued on the forge until a runner took it, UTC</:subtitle>
          </.panel_header>
          <div class="relative h-64 px-[22px] pb-4"><canvas data-chart="wait"></canvas></div>
        </section>
      </div>

      <section :if={@runs != []} class="panel">
        <.panel_header>
          Provisioning by agent
          <:subtitle>
            p50, with p95 below. Step times come from the agent's clock. Select an agent to open it.
          </:subtitle>
        </.panel_header>
        <.group_table id="agents" groups={@agents} steps={@steps} first="Agent" link />
      </section>

      <div class="grid grid-cols-1 items-start gap-4 lg:grid-cols-2">
        <div class="grid gap-4">
          <section :if={@runs != []} class="panel">
            <.panel_header>
              Images
              <:subtitle>
                Agents that don't report their image are grouped by the runner's labels
              </:subtitle>
            </.panel_header>
            <.group_table id="images" groups={@images} first="Image" compact />
          </section>
          <section :if={@jobs.jobs > 0} class="panel" id="jobs">
            <.panel_header>
              Jobs
              <:subtitle>
                {@jobs.jobs} jobs, {if @jobs.mean_attempts,
                  do: :erlang.float_to_binary(@jobs.mean_attempts, decimals: 2),
                  else: "-"} runners each on average
              </:subtitle>
            </.panel_header>
            <div class="space-y-3.5 px-[22px] pb-5">
              <p :if={@jobs.wait.count == 0} class="text-secondary">
                Queue wait needs the forge to say when a job starts, which only webhook mode does
                (GitHub, or Forgejo 17+).
              </p>
              <div :for={
                {label, hint, s, color} <- [
                  {"Forge to coordinator", "webhook delivery or the next poll", @jobs.to_coordinator,
                   "bg-info"},
                  {"Waiting for an agent", "no capacity, and earlier failed runners", @jobs.dispatch,
                   "bg-primary"},
                  {"Runner starting", "clone, boot, install and setup", @jobs.provision,
                   "bg-warning"},
                  {"Runner taking the job", "the forge giving it the queued job", @jobs.pickup,
                   "bg-success"}
                ]
              }>
                <div class="flex items-baseline justify-between gap-3">
                  <span class="font-bold">{label}</span>
                  <code class="whitespace-nowrap text-secondary">
                    <span class="text-base-content">{Summary.fmt_ms(s.p50)}</span>
                    · p95 {Summary.fmt_ms(s.p95)}
                  </code>
                </div>
                <div class="text-[13px] text-secondary">{hint}</div>
                <div class="mt-1.5 h-1.5 overflow-hidden rounded-full bg-[#33373e]" aria-hidden="true">
                  <div
                    class={["h-full rounded-full", color]}
                    style={"width: #{share(s, @jobs.wait)}%"}
                  >
                  </div>
                </div>
              </div>
              <div class="flex items-baseline justify-between gap-3 border-t border-base-300 pt-3 font-bold">
                <span>Total wait</span>
                <code class="whitespace-nowrap">
                  {Summary.fmt_ms(@jobs.wait.p50)} · p95 {Summary.fmt_ms(@jobs.wait.p95)}
                </code>
              </div>
              <p class="text-[13px] text-secondary">
                {@jobs.ran} ran, {@jobs.pending} pending, {@jobs.abandoned} abandoned, {@jobs.cancelled} cancelled, {@jobs.gone} taken elsewhere or gone
              </p>
            </div>
          </section>
        </div>
        <section :if={@installs != []} class="panel">
          <.panel_header>
            Runner installs
            <:subtitle>
              Where each image's runner came from and how long getting it onto the VM took
            </:subtitle>
          </.panel_header>
          <div class="overflow-x-auto">
            <table class="table" id="installs">
              <thead>
                <tr>
                  <th>Image</th>
                  <th>Source</th>
                  <th>Runs</th>
                  <th>Install</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={i <- @installs}>
                  <td><code class="break-all">{i.image}</code></td>
                  <td title={elem(install_source_view(i.source), 1)}>
                    <.pill tone={source_tone(i.source)}>
                      {elem(install_source_view(i.source), 0)}
                    </.pill>
                  </td>
                  <td><code>{i.runs}</code></td>
                  <td class="whitespace-nowrap"><.stat s={i.install} /></td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.admin>
    """
  end
end
