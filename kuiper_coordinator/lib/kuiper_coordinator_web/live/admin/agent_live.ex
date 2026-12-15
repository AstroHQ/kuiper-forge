defmodule KuiperCoordinatorWeb.Admin.AgentLive do
  @moduledoc """
  An agent's page (parity UI4), in tabs. Overview: CI timings over the chosen range, its active
  runners, its last 7 days of runs (#67), registration details and its last 25 failures (#33).
  Runners: every active runner. VM images: its images with Update buttons, an update schedule
  (#47) and each image's digest check with Check now. The header has pause (#40: DB first, then
  scheduling via PubSub; running runners finish) and revoke. Unknown agents are a 404.
  """
  use KuiperCoordinatorWeb, :live_view

  alias Cirunner.Agent.CommandResult

  alias KuiperCoordinator.{
    AgentFailures,
    AgentRegistry,
    Agents,
    HostMetrics,
    ImageUpdates,
    RunHistory,
    Runners
  }

  alias KuiperCoordinator.Admin.{Dashboard, Fleet}
  alias KuiperCoordinator.ImageUpdates.Schedule
  alias KuiperCoordinator.RunHistory.Summary
  alias KuiperCoordinatorWeb.{AgentChrome, AgentImages, JobDrawer}
  alias KuiperCoordinatorWeb.Admin.NotFound

  @refresh_ms 5_000

  @impl true
  def mount(%{"agent_id" => agent_id}, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())
      :timer.send_interval(@refresh_ms, :refresh)
    end

    {:ok, socket |> assign(agent_id: agent_id, checks: MapSet.new()) |> assign_schedule()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       range: Fleet.parse_range(params["range"], "24h"),
       pct: if(params["pct"] == "p95", do: "p95", else: "p50"),
       job_key: params["job"]
     )
     |> load()}
  end

  defp assign_schedule(socket, changeset \\ nil) do
    schedule = current_schedule(socket.assigns.agent_id)
    changeset = changeset || Schedule.changeset(schedule, %{})
    assign(socket, schedule: schedule, schedule_form: to_form(changeset, as: :schedule))
  end

  defp current_schedule(agent_id) do
    ImageUpdates.get_schedule(agent_id) || %Schedule{agent_id: agent_id, enabled: false}
  end

  defp load(socket) do
    agent = Agents.get_agent(socket.assigns.agent_id) || raise NotFound
    connected = Map.new(AgentRegistry.list(), &{&1.agent_id, &1})
    runners = Enum.filter(Runners.list_runners(), &(&1.agent_id == agent.agent_id))
    now = DateTime.utc_now()
    summary = Dashboard.agent_summary(agent, connected, runners)
    runs = RunHistory.runs_named(Enum.map(runners, & &1.runner_name))

    socket
    |> assign(
      page_title: agent.hostname,
      agent: summary,
      runners: Dashboard.runner_views(runners, runs, [summary], now),
      failures_24h: AgentFailures.count_last_day(),
      job: JobDrawer.load(socket.assigns.job_key)
    )
    |> load_tab(socket.assigns.live_action, agent, now)
  end

  defp load_tab(socket, :overview, agent, now) do
    # the charts' window moves a minute at a time: the page reloads far more often, and a chart
    # whose data changed is drawn again, which drops the moment being inspected
    now_ms =
      now |> DateTime.to_unix(:millisecond) |> div(60_000) |> Kernel.+(1) |> Kernel.*(60_000)

    since = now_ms - Fleet.range_ms(socket.assigns.range)
    finished = RunHistory.runs_finished_since(since, agent.agent_id)
    live = AgentRegistry.lookup(agent.agent_id)

    failures =
      for f <- AgentFailures.recent(agent.agent_id, 25),
          do: Map.put(f, :ago, Dashboard.format_age(DateTime.diff(now, f.occurred_at)))

    assign(socket,
      perf: Summary.performance(finished, RunHistory.jobs_of(finished), since, now_ms),
      host: HostMetrics.total([HostMetrics.view(live && live.status && live.status.host)]),
      host_series: HostMetrics.series(since, now_ms, [agent.agent_id]),
      heartbeat: live && max(System.monotonic_time(:millisecond) - live.last_seen, 0),
      failures: failures,
      week: KuiperCoordinatorWeb.MetricsComponents.agent_performance(agent.agent_id)
    )
  end

  defp load_tab(socket, :images, agent, _now) do
    assign(socket,
      images: ImageUpdates.images(agent.agent_id),
      images_supported?: ImageUpdates.supported?(agent.agent_id),
      checks_supported?: ImageUpdates.checks_supported?(agent.agent_id),
      # the schedule's times follow scheduled runs; the form keeps any unsaved edits
      schedule: current_schedule(agent.agent_id)
    )
  end

  defp load_tab(socket, :runners, _agent, _now), do: socket

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}
  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}

  def handle_info(
        {:agent_event, id, {:result, %CommandResult{result: {:update_images, r}} = result}},
        %{assigns: %{agent_id: id}} = socket
      ) do
    if MapSet.member?(socket.assigns.checks, result.command_id) do
      checks = MapSet.delete(socket.assigns.checks, result.command_id)
      flash = AgentImages.check_flash(result, r)
      {:noreply, socket |> assign(checks: checks) |> put_flash(flash) |> load()}
    else
      {:noreply, socket |> put_flash(AgentImages.update_flash(result, r)) |> load()}
    end
  end

  def handle_info(
        {:agent_event, id, {:image_check_sent, command_id}},
        %{assigns: %{agent_id: id}} = socket
      ),
      do: {:noreply, update(socket, :checks, &MapSet.put(&1, command_id))}

  def handle_info({:agent_event, _, _}, socket), do: {:noreply, socket}
  def handle_info(_agent_change, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("set_available", params, socket),
    do: {:noreply, "set_available" |> AgentChrome.handle(params, socket) |> load()}

  def handle_event("revoke", params, socket) do
    socket = AgentChrome.handle("revoke", params, socket)
    {:noreply, if(socket.redirected, do: socket, else: load(socket))}
  end

  def handle_event("range", %{"range" => range}, socket) do
    range = Fleet.parse_range(range, "24h")
    {:noreply, push_patch(socket, to: page_path(socket.assigns, range: range), replace: true)}
  end

  def handle_event("update_images", params, socket) do
    names = if name = params["name"], do: [name], else: []

    socket =
      case ImageUpdates.send_update(socket.assigns.agent_id, names) do
        :ok ->
          put_flash(socket, :info, "Image update sent")

        {:error, :busy} ->
          put_flash(socket, :error, "The agent is already updating its images")

        {:error, reason} ->
          put_flash(socket, :error, "Image update not sent: #{AgentImages.reason(reason)}")
      end

    {:noreply, load(socket)}
  end

  def handle_event("check_images", _params, socket) do
    socket =
      case ImageUpdates.send_check(socket.assigns.agent_id) do
        {:ok, command_id} ->
          # :checks also gets command_id from the :image_check_sent broadcast; adding it here
          # too keeps this page right however the two arrive
          socket
          |> update(:checks, &MapSet.put(&1, command_id))
          |> put_flash(:info, "Image check sent")

        {:error, :busy} ->
          put_flash(socket, :error, "The agent is already updating its images")

        {:error, :unsupported} ->
          put_flash(
            socket,
            :error,
            "Image check not sent: this agent's version can't check images without updating them"
          )

        {:error, reason} ->
          put_flash(socket, :error, "Image check not sent: #{AgentImages.reason(reason)}")
      end

    {:noreply, load(socket)}
  end

  def handle_event("save_schedule", %{"schedule" => params}, socket) do
    case ImageUpdates.put_schedule(socket.assigns.agent_id, params) do
      {:ok, _} ->
        {:noreply, socket |> put_flash(:info, "Schedule saved") |> assign_schedule()}

      {:error, changeset} ->
        {:noreply, assign_schedule(socket, Map.put(changeset, :action, :validate))}
    end
  end

  def handle_event("save_schedule", _params, socket), do: {:noreply, socket}

  defp put_flash(socket, {kind, msg}), do: put_flash(socket, kind, msg)

  # the page's URL for its tab, with `changes` over the range, percentile and open job
  defp page_path(assigns, changes) do
    opts =
      for {key, now} <- [range: assigns.range, pct: assigns.pct, job: nil],
          do: {key, Keyword.get(changes, key, now)}

    query =
      Enum.reject(opts, fn {key, v} ->
        is_nil(v) or (key == :range and v == "24h") or (key == :pct and v == "p50")
      end)

    case assigns.live_action do
      :overview -> ~p"/admin/agents/#{assigns.agent_id}?#{query}"
      :runners -> ~p"/admin/agents/#{assigns.agent_id}/runners?#{query}"
      :images -> ~p"/admin/agents/#{assigns.agent_id}/images?#{query}"
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:agents}
    >
      <AgentChrome.agent_header agent={@agent} tab={@live_action} runners={length(@runners)}>
        <:tools :if={@live_action == :overview}>
          <form id="agent-range" phx-change="range">
            <.pick name="range" value={@range} label="Time range" options={Fleet.ranges()} />
          </form>
        </:tools>
      </AgentChrome.agent_header>

      <.overview :if={@live_action == :overview} {assigns} />

      <section :if={@live_action == :runners} id="runners" class="grid gap-3.5">
        <.section_header count={length(@runners)} count_id="stat-runners">
          Active runners
        </.section_header>
        <.runner_list runners={@runners} page={assigns} />
      </section>

      <AgentImages.images
        :if={@live_action == :images}
        agent={@agent}
        images={@images}
        images_supported?={@images_supported?}
        checks_supported?={@checks_supported?}
        schedule={@schedule}
        schedule_form={@schedule_form}
      />

      <JobDrawer.job_drawer :if={@job} job={@job} close={page_path(assigns, job: nil)} />
    </Layouts.admin>
    """
  end

  attr :runners, :list, required: true
  attr :page, :map, required: true, doc: "the page's assigns, for the job links"

  defp runner_list(assigns) do
    ~H"""
    <div class="panel divide-y divide-base-300">
      <.empty :if={@runners == []} id="runners-empty" icon="hero-moon">
        No runners on this agent.
      </.empty>
      <.runner_row
        :for={r <- @runners}
        runner={r}
        path={r.job_key && page_path(@page, job: r.job_key)}
      />
    </div>
    """
  end

  # the registry hears from a connected agent at least every ping
  defp heartbeat(nil), do: "Offline"
  defp heartbeat(ms) when ms < 5_000, do: "Heartbeat · just now"
  defp heartbeat(ms), do: "Heartbeat · #{Dashboard.format_age(div(ms, 1000))} ago"

  defp overview(assigns) do
    ~H"""
    <.host_resources now={@host} series={@host_series}>
      <:aside><span id="agent-heartbeat">{heartbeat(@heartbeat)}</span></:aside>
    </.host_resources>

    <.performance perf={@perf} pct={@pct} pct_path={&page_path(assigns, pct: &1)} />

    <section id="runners" class="grid gap-3.5">
      <.section_header count={length(@runners)} count_id="stat-runners">
        Active runners
      </.section_header>
      <.runner_list runners={@runners} page={assigns} />
    </section>

    <div class="grid grid-cols-1 items-start gap-4 lg:grid-cols-2">
      <section class="panel" id="agent-details">
        <.panel_header>Agent details</.panel_header>
        <dl class="grid grid-cols-[max-content_1fr] items-baseline gap-x-8 gap-y-3 px-[22px] pb-5">
          <dt class="text-secondary">ID</dt>
          <dd><code class="break-all">{@agent.agent_id}</code></dd>
          <dt class="text-secondary">Hostname</dt>
          <dd class="break-all">{@agent.hostname}</dd>
          <dt class="text-secondary">Type</dt>
          <dd>{Fleet.provider_label(@agent.agent_type)}</dd>
          <dt class="text-secondary">Version</dt>
          <dd>
            <code :if={@agent.version}>{@agent.version}</code>
            <span :if={!@agent.version} class="text-secondary">unknown</span>
          </dd>
          <dt class="text-secondary">Limits</dt>
          <dd id="agent-limits">
            <span :if={@agent.limits == []}>{@agent.max_vms} VMs</span>
            <span :for={l <- @agent.limits} class="mr-4 inline-block">
              {Dashboard.limit_label(l.name)}
              <code>{l.used} / {l.max}</code><span :if={l.external > 0} class="text-secondary">, {l.external} external</span>
            </span>
            <p :if={!@agent.online?} class="mt-1 text-[13px] text-secondary">
              Limits are reported when the agent is connected.
            </p>
          </dd>
          <dt class="text-secondary">Labels</dt>
          <dd id="agent-labels">
            <.label_groups base={@agent.base_labels} mappings={@agent.mapping_labels} />
            <span :if={@agent.base_labels == []} class="text-secondary">reported when connected</span>
          </dd>
          <dt class="text-secondary">Registered</dt>
          <dd>{Calendar.strftime(@agent.created_at, "%Y-%m-%d %H:%M UTC")}</dd>
        </dl>
      </section>

      <KuiperCoordinatorWeb.MetricsComponents.performance_card g={@week} />
    </div>

    <section class="panel" id="failures">
      <.panel_header count={length(@failures)}>
        Recent failures
        <:aside>
          <.link
            navigate={~p"/admin/errors?agent=#{@agent.agent_id}"}
            class="text-info hover:underline"
            id="all-failures"
          >
            All on Errors page
          </.link>
        </:aside>
      </.panel_header>
      <.empty :if={@failures == []} id="failures-empty" icon="hero-check-circle">
        No failures recorded.
      </.empty>
      <KuiperCoordinatorWeb.Admin.ErrorsLive.failure_list
        :if={@failures != []}
        id="agent-failures"
        failures={@failures}
      />
    </section>
    """
  end
end
