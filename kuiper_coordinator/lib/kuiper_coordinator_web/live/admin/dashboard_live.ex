defmodule KuiperCoordinatorWeb.Admin.DashboardLive do
  @moduledoc """
  The fleet overview (parity UI2, UI3): runners and queued jobs over time, VM capacity, every
  agent with a tile per slot, and the queue with why each job waits. The agent filters, the
  layout, the chart's range and the open job are in the URL. It refreshes on agent events and
  every few seconds for DB-side changes.
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.{AgentRegistry, RunHistory}
  alias KuiperCoordinator.Admin.{Dashboard, Fleet}
  alias KuiperCoordinator.RunHistory.Summary
  alias KuiperCoordinatorWeb.{AgentChrome, AgentGrid, JobDrawer}

  @refresh_ms 5_000
  @chart_points 60
  @day_ms 86_400_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())
      :timer.send_interval(@refresh_ms, :refresh)
    end

    {:ok, assign(socket, page_title: "Fleet overview")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(
       filters: AgentGrid.parse(params),
       range: Fleet.parse_range(params["range"], "1h"),
       job_key: params["job"]
     )
     |> load()}
  end

  defp load(socket) do
    dash = Dashboard.build()
    now = System.system_time(:millisecond)
    since = now - Fleet.range_ms(socket.assigns.range)

    # a job still waiting at `since` was seen before it
    activity =
      Summary.activity(
        RunHistory.runs_alive_since(since),
        RunHistory.jobs_since(since - @day_ms),
        since,
        now,
        @chart_points
      )

    assign(socket,
      dash: dash,
      failures_24h: dash.failures_24h,
      activity: activity,
      job: JobDrawer.load(socket.assigns.job_key, dash)
    )
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}
  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}
  def handle_info({:agent_event, _, _}, socket), do: {:noreply, socket}
  def handle_info(_agent_change, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("filter", params, socket) do
    filters = AgentGrid.parse(Map.put(params, "view", socket.assigns.filters.view))
    range = Fleet.parse_range(params["range"], socket.assigns.range)
    {:noreply, push_patch(socket, to: page_path(filters, range, nil), replace: true)}
  end

  def handle_event("range", %{"range" => range}, socket) do
    range = Fleet.parse_range(range, "1h")

    {:noreply,
     push_patch(socket, to: page_path(socket.assigns.filters, range, nil), replace: true)}
  end

  def handle_event("set_available", params, socket),
    do: {:noreply, "set_available" |> AgentChrome.handle(params, socket) |> load()}

  defp page_path(filters, range, job) do
    query =
      AgentGrid.query(filters) ++
        if(range == "1h", do: [], else: [range: range]) ++ if(job, do: [job: job], else: [])

    ~p"/admin/dashboard?#{query}"
  end

  defp chart(activity) do
    %{
      times: activity.times,
      unit: "count",
      series: [
        %{label: "Running", color: "#ff8953", data: activity.running},
        %{label: "Queued", color: "#84b9ff", data: activity.queued}
      ]
    }
  end

  @impl true
  def render(assigns) do
    fleet = Enum.reject(assigns.dash.agents, & &1.revoked?)

    assigns =
      assign(assigns,
        fleet: fleet,
        capacity: Fleet.capacity(fleet),
        shown: fleet |> AgentGrid.filter(assigns.filters) |> AgentGrid.sorted(),
        hosts: Map.new(assigns.dash.agents, &{&1.agent_id, &1.hostname}),
        waiting: Enum.reject(assigns.dash.pending_jobs, & &1.assigned_agent)
      )

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:dashboard}
    >
      <.page_header live>
        Fleet overview
        <:actions>
          <.link
            :if={@dash.failures_24h > 0}
            navigate={~p"/admin/errors"}
            class="btn"
            id="fleet-failures"
          >
            <.icon name="hero-exclamation-triangle-micro" class="size-4 text-warning" />
            {@dash.failures_24h} {if @dash.failures_24h == 1, do: "failure", else: "failures"} in 24h
          </.link>
        </:actions>
      </.page_header>

      <div class="grid gap-[18px] lg:grid-cols-[minmax(0,1.8fr)_minmax(350px,1fr)]">
        <section class="panel px-[23px] pt-[19px] pb-3.5 max-sm:px-3.5" id="activity">
          <div class="flex flex-wrap items-center gap-x-6 gap-y-2 text-[13px] text-secondary">
            <h2 class="mr-auto text-base-content">Runner activity</h2>
            <%!-- on a phone the range stays beside the title and the legend drops below --%>
            <div class="flex items-center gap-x-6 max-sm:order-last max-sm:w-full">
              <span class="flex items-center gap-2">
                <i class="size-2 rounded-full bg-[#ff8953]"></i>
                Running
                <b class="text-base font-bold text-base-content" id="stat-runners">
                  {@dash.active_runners}
                </b>
              </span>
              <span class="flex items-center gap-2">
                <i class="size-2 rounded-full bg-[#84b9ff]"></i>
                Queued
                <b class="text-base font-bold text-base-content" id="stat-pending">
                  {length(@waiting)}
                </b>
              </span>
            </div>
            <form id="activity-range" phx-change="range">
              <.pick
                name="range"
                value={@range}
                label="Time range"
                class="select-sm"
                options={Fleet.ranges()}
              />
            </form>
          </div>
          <.spark
            id="activity-chart"
            group="activity"
            label={"Runners and queued jobs, #{String.downcase(Fleet.range_label(@range))}"}
            class="mt-3 h-[168px]"
            data={chart(@activity)}
          />
        </section>

        <section
          class="panel grid content-start gap-5 px-[23px] pt-[19px] pb-5 max-sm:px-3.5"
          id="capacity"
        >
          <div class="flex items-center justify-between gap-3">
            <h2>Fleet capacity</h2>
            <span class="text-[13px] text-secondary">
              <b class="font-normal text-base-content" id="stat-connected">{@capacity.online}</b>
              / <span id="stat-registered">{@capacity.agents}</span>
              online
            </span>
          </div>
          <.capacity_meter
            id="stat-capacity"
            label="All VMs"
            used={@capacity.running}
            total={@capacity.total}
          />
          <.capacity_meter
            :if={@capacity.mac_total > 0}
            id="stat-macos"
            label="macOS VMs"
            kind="macos"
            used={@capacity.mac}
            total={@capacity.mac_total}
          />
        </section>
      </div>

      <section id="inventory" class="grid gap-3.5">
        <.section_header count={length(@fleet)}>
          Agents
          <:aside>
            <AgentGrid.agent_filters
              filters={@filters}
              providers={AgentGrid.providers(@fleet)}
              view_path={&page_path(%{@filters | view: &1}, @range, nil)}
            />
          </:aside>
        </.section_header>
        <AgentGrid.agent_grid
          agents={@shown}
          runners={@dash.runners}
          view={@filters.view}
          job_path={&page_path(@filters, @range, &1)}
          empty={
            if @fleet == [],
              do: "No agents registered yet. Register one on the Agents page.",
              else: "No agents match these filters."
          }
        />
      </section>

      <section id="queue" class="grid gap-3.5">
        <.section_header count={length(@dash.pending_jobs)}>
          Job queue
          <:aside>
            <.link navigate={~p"/admin/jobs"} class="text-primary hover:underline" id="all-jobs">
              View all jobs
            </.link>
          </:aside>
        </.section_header>
        <AgentGrid.queue_rows
          jobs={@dash.pending_jobs}
          hosts={@hosts}
          job_path={&page_path(@filters, @range, &1)}
        />
      </section>

      <JobDrawer.job_drawer :if={@job} job={@job} close={page_path(@filters, @range, nil)} />
    </Layouts.admin>
    """
  end
end
