defmodule KuiperCoordinatorWeb.Admin.AgentLive do
  @moduledoc """
  Agent detail (parity UI4): registration, live limits, label split, this agent's runners,
  revoke, and the availability switch (#40: DB first, then scheduling via PubSub; running
  runners finish), its last 25 failures (#33) and its last 7 days of runs (#67, the
  metrics page's numbers), and its VM images with Update buttons and an update schedule (#47), and each image's digest check
  (Update available / Up to date / Not checked) with a Check now button.
  Unknown agents are a 404.
  """
  use KuiperCoordinatorWeb, :live_view

  alias Cirunner.Agent.CommandResult
  alias KuiperCoordinator.{AgentFailures, AgentRegistry, Agents, ImageUpdates, Runners}
  alias KuiperCoordinator.ImageUpdates.Schedule
  alias KuiperCoordinator.Admin.Dashboard
  alias KuiperCoordinatorWeb.Admin.NotFound

  @refresh_ms 5_000

  @impl true
  def mount(%{"agent_id" => agent_id}, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())
      :timer.send_interval(@refresh_ms, :refresh)
    end

    {:ok,
     socket
     |> assign(agent_id: agent_id, checks: MapSet.new())
     |> load()
     |> assign_schedule()}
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

    failures =
      for f <- AgentFailures.recent(agent.agent_id, 25),
          do: Map.put(f, :ago, Dashboard.format_age(DateTime.diff(now, f.occurred_at)))

    assign(socket,
      page_title: agent.hostname,
      agent: Dashboard.agent_summary(agent, connected, runners),
      runners: runners,
      failures: failures,
      images: ImageUpdates.images(agent.agent_id),
      images_supported?: ImageUpdates.supported?(agent.agent_id),
      checks_supported?: ImageUpdates.checks_supported?(agent.agent_id),
      # the schedule's times follow scheduled runs; the form keeps any unsaved edits
      schedule: current_schedule(agent.agent_id),
      performance: KuiperCoordinatorWeb.Admin.MetricsLive.agent_performance(agent.agent_id)
    )
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}
  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}

  def handle_info(
        {:agent_event, id, {:result, %CommandResult{result: {:update_images, r}} = result}},
        %{assigns: %{agent_id: id}} = socket
      ) do
    if MapSet.member?(socket.assigns.checks, result.command_id) do
      checks = MapSet.delete(socket.assigns.checks, result.command_id)
      {:noreply, socket |> assign(checks: checks) |> put_flash(check_flash(result, r)) |> load()}
    else
      {:noreply, socket |> put_flash(update_flash(result, r)) |> load()}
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
  def handle_event("set_available", %{"available" => available}, socket) do
    socket =
      case Agents.set_unavailable(socket.assigns.agent_id, available != "true") do
        :ok -> socket
        {:error, :not_found} -> put_flash(socket, :error, "Agent not found")
      end

    {:noreply, load(socket)}
  end

  def handle_event("update_images", params, socket) do
    names = if name = params["name"], do: [name], else: []

    socket =
      case ImageUpdates.send_update(socket.assigns.agent_id, names) do
        :ok -> put_flash(socket, :info, "Image update sent")
        {:error, :busy} -> put_flash(socket, :error, "The agent is already updating its images")
        {:error, reason} -> put_flash(socket, :error, "Image update not sent: #{reason(reason)}")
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
          put_flash(socket, :error, "Image check not sent: #{reason(reason)}")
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

  def handle_event("revoke", _params, socket) do
    case Agents.revoke_agent(socket.assigns.agent_id) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, "Agent #{socket.assigns.agent.hostname} revoked")
         |> push_navigate(to: ~p"/admin/dashboard")}

      {:error, :not_found} ->
        {:noreply, socket |> put_flash(:error, "Agent not found") |> load()}
    end
  end

  defp reason(:not_connected), do: "the agent isn't connected"
  defp reason(:unsupported), do: "the agent doesn't support image updates"
  defp reason(:timeout), do: "the agent didn't answer"
  defp reason(:disconnected), do: "the agent disconnected"
  defp reason(:refused), do: "the agent turned it down without saying why"
  defp reason(other), do: to_string(other)

  defp update_flash(%CommandResult{success: false, error: error}, _),
    do: {:error, "Image update failed: #{error}"}

  defp update_flash(_, %{images: images}) do
    failed = for i <- images, !i.success, do: "#{i.name}: #{i.error}"
    updated = for i <- images, i.success and !i.skipped, do: i.name
    current = for i <- images, i.success and i.skipped, do: i.name

    cond do
      failed != [] ->
        {:error, "Image update failed for " <> Enum.join(failed, "; ")}

      updated == [] and current != [] ->
        {:info, "All images already current: #{Enum.join(current, ", ")}"}

      updated == [] ->
        {:info, "Images updated: nothing to update"}

      current == [] ->
        {:info, "Images updated: #{Enum.join(updated, ", ")}"}

      true ->
        {:info,
         "Images updated: #{Enum.join(updated, ", ")}; already current: #{Enum.join(current, ", ")}"}
    end
  end

  defp check_flash(%CommandResult{success: false, error: error}, _),
    do: {:error, "Image check failed: #{error}"}

  defp check_flash(_, %{images: images}) do
    case for(i <- images, !i.success, do: "#{i.name}: #{i.error}") do
      [] -> {:info, "Image check done"}
      failed -> {:error, "Image check failed for " <> Enum.join(failed, "; ")}
    end
  end

  # "sha256:0123456789abcdef..." -> "0123456789ab"
  defp short_digest(""), do: "-"

  defp short_digest(digest),
    do: digest |> String.split(":", parts: 2) |> List.last() |> String.slice(0, 12)

  defp updates_available(images),
    do: Enum.count(images, &(&1.source != "" and &1.update_available))

  defp check_state(%{check_error: e}) when e != "", do: "check-failed"
  defp check_state(%{update_available: true}), do: "update-available"
  defp check_state(%{checked_at: t}) when t > 0, do: "up-to-date"
  defp check_state(_), do: "not-checked"

  defp check_badge(assigns) do
    assigns = assign(assigns, :state, check_state(assigns.image))

    ~H"""
    <span :if={@image.source == ""} class="opacity-60">-</span>
    <div :if={@image.source != ""} class="flex flex-col gap-0.5">
      <span id={"image-#{@image.name}-check"} data-state={@state}>
        <span :if={@state == "check-failed"} class="badge badge-error badge-sm">Check failed</span>
        <span :if={@state == "update-available"} class="badge badge-warning badge-sm">
          Update available
        </span>
        <span :if={@state == "up-to-date"} class="badge badge-success badge-sm badge-outline">
          Up to date
        </span>
        <span :if={@state == "not-checked"} class="badge badge-ghost badge-sm">Not checked</span>
      </span>
      <span
        :if={@image.current_digest != "" or @image.latest_digest != ""}
        id={"image-#{@image.name}-digest"}
        class="font-mono text-xs opacity-70"
        title={"current #{@image.current_digest}\nlatest #{@image.latest_digest}"}
      >
        <span id={"image-#{@image.name}-current-digest"}>{short_digest(@image.current_digest)}</span>
        <span :if={@image.update_available}>
          &rarr;
          <span id={"image-#{@image.name}-latest-digest"}>{short_digest(@image.latest_digest)}</span>
        </span>
      </span>
      <span
        :if={@image.check_error != ""}
        id={"image-#{@image.name}-check-error"}
        class="text-xs text-error"
      >
        {@image.check_error}
      </span>
      <span :if={@image.checked_at > 0} class="text-xs opacity-60">
        checked {updated_at(@image.checked_at)}
      </span>
    </div>
    """
  end

  defp put_flash(socket, {kind, msg}), do: put_flash(socket, kind, msg)

  defp updated_at(0), do: "-"

  defp updated_at(unix),
    do: unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

  defp state_badge(assigns) do
    ~H"""
    <span :if={@image.updating} class="badge badge-info badge-sm">Updating</span>
    <span :if={!@image.updating and @image.last_error != ""} class="badge badge-error badge-sm">
      Failed
    </span>
    <span :if={!@image.updating and @image.last_error == ""} class="badge badge-ghost badge-sm">
      Idle
    </span>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin flash={@flash} current_admin={@current_admin} active={:dashboard}>
      <.header>
        {@agent.hostname}
        <:subtitle>{@agent.agent_id}</:subtitle>
        <:actions>
          <.link navigate={~p"/admin/agents/#{@agent.agent_id}/logs"} class="btn btn-sm">Logs</.link>
          <button
            :if={!@agent.revoked?}
            id="revoke"
            class="btn btn-error btn-sm"
            phx-click="revoke"
            data-confirm="Revoke this agent? Its certificate stops working and it disconnects now."
          >
            Revoke
          </button>
        </:actions>
      </.header>

      <section class="card bg-base-200">
        <div class="card-body">
          <h2 class="card-title">Agent</h2>
          <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-1 text-sm">
            <dt class="opacity-60">Status</dt>
            <dd id="agent-status" class="flex gap-1 items-center">
              <span :if={@agent.revoked?} class="badge badge-neutral">Revoked</span>
              <span
                :if={!@agent.revoked? and @agent.online?}
                class="badge badge-success badge-outline"
              >Online</span>
              <span :if={!@agent.revoked? and !@agent.online?} class="badge badge-error badge-outline">Offline</span>
              <span
                :if={!@agent.revoked? and @agent.unavailable_at}
                class="badge badge-warning badge-outline"
                title={"since #{Calendar.strftime(@agent.unavailable_at, "%Y-%m-%d %H:%M UTC")}"}
              >
                Unavailable
              </span>
            </dd>
            <dt class="opacity-60">Type</dt>
            <dd>{@agent.agent_type}</dd>
            <dt class="opacity-60">Version</dt>
            <dd id="agent-version">
              {@agent.version || "unknown"}
              <KuiperCoordinatorWeb.Admin.DashboardLive.update_badge
                :if={@agent.update}
                agent={@agent}
              />
            </dd>
            <dt class="opacity-60">Registered</dt>
            <dd>{Calendar.strftime(@agent.created_at, "%Y-%m-%d %H:%M UTC")}</dd>
            <dt class="opacity-60">Capacity</dt>
            <dd id="agent-capacity">
              {Dashboard.capacity_used(@agent)}/{Dashboard.capacity_max(@agent)}
              <span :if={Dashboard.capacity_external(@agent) > 0} class="opacity-60">
                ({Dashboard.capacity_external(@agent)} external)
              </span>
            </dd>
            <dt class="opacity-60">Limits</dt>
            <dd id="agent-limits">
              <span :if={@agent.limits == []} class="opacity-60">reported when connected</span>
              <div :for={l <- @agent.limits}>
                {Dashboard.limit_label(l.name)} {l.used}/{l.max}<span
                  :if={l.external > 0}
                  class="opacity-60"
                > ({l.external} external)</span>
              </div>
            </dd>
            <dt class="opacity-60">Labels</dt>
            <dd id="agent-labels">
              <span :for={l <- @agent.base_labels} class="badge badge-ghost badge-sm mr-1">{l}</span>
              <div :for={m <- @agent.mapping_labels} class="text-xs">
                + <span :for={l <- m} class="badge badge-outline badge-sm mr-1">{l}</span>
              </div>
            </dd>
            <dt :if={!@agent.revoked?} class="opacity-60">Available</dt>
            <dd :if={!@agent.revoked?}>
              <input
                type="checkbox"
                class="toggle toggle-sm toggle-success"
                id={"available-#{@agent.agent_id}"}
                checked={is_nil(@agent.unavailable_at)}
                phx-click="set_available"
                phx-value-available={to_string(not is_nil(@agent.unavailable_at))}
                title="Off: no new runners, running ones finish"
              />
            </dd>
          </dl>
        </div>
      </section>

      <KuiperCoordinatorWeb.Admin.MetricsLive.performance_card :if={@performance} g={@performance} />

      <section class="card bg-base-200">
        <div class="card-body">
          <h2 class="card-title">Runners</h2>
          <p :if={@runners == []} class="opacity-60">No runners on this agent.</p>
          <table :if={@runners != []} class="table table-sm" id="runners">
            <thead>
              <tr>
                <th>Runner</th><th>Job</th><th>Repository</th><th>Created</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={r <- @runners} id={"runner-#{r.runner_name}"}>
                <td>
                  {r.runner_name}
                  <div :if={r.vm_name != r.runner_name} class="text-xs opacity-60">{r.vm_name}</div>
                </td>
                <td>
                  <span :if={r.workflow_name}>{r.workflow_name} / </span>{r.job_name ||
                    (r.pool && "pool #{r.pool}") || "-"}
                </td>
                <td>{r.repository || "-"}</td>
                <td>{Calendar.strftime(r.inserted_at, "%Y-%m-%d %H:%M UTC")}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section class="card bg-base-200" id="images">
        <div class="card-body">
          <h2 class="card-title">
            Images
            <span
              :if={updates_available(@images) > 0}
              id="images-available"
              class="badge badge-warning badge-sm"
            >
              {updates_available(@images)} update{if updates_available(@images) > 1, do: "s"} available
            </span>
            <button
              :if={@checks_supported? and Enum.any?(@images, &(&1.source != ""))}
              id="check-images"
              class="btn btn-sm ml-auto"
              phx-click="check_images"
              title="Ask the agent whether its images' sources have changed. Nothing is pulled."
            >
              Check now
            </button>
            <button
              :if={@images_supported? and Enum.any?(@images, &(&1.source != ""))}
              id="update-images-all"
              class="btn btn-sm btn-primary"
              phx-click="update_images"
              data-confirm="Pull every updatable image on this agent now? Running VMs aren't touched."
            >
              Update all
            </button>
          </h2>
          <p :if={!@agent.online?} class="opacity-60">Reported when the agent is connected.</p>
          <p :if={@agent.online? and !@images_supported?} class="opacity-60">
            This agent doesn't support image updates. Update the agent to manage its images here.
          </p>
          <p :if={@images_supported? and @images == []} class="opacity-60">
            The agent reported no images.
          </p>
          <table :if={@images != []} class="table table-sm" id="image-list">
            <thead>
              <tr>
                <th>Image</th><th>Source</th><th>Version</th><th>Updated</th><th>State</th><th></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={i <- @images} id={"image-#{i.name}"}>
                <td>{i.name}</td>
                <td class="font-mono text-xs">{if i.source == "", do: "-", else: i.source}</td>
                <td><.check_badge image={i} /></td>
                <td>{updated_at(i.updated_at)}</td>
                <td>
                  <.state_badge image={i} />
                  <div :if={i.last_error != ""} class="text-xs text-error">{i.last_error}</div>
                </td>
                <td>
                  <button
                    :if={@images_supported? and i.source != ""}
                    id={"update-image-#{i.name}"}
                    class="btn btn-xs"
                    phx-click="update_images"
                    phx-value-name={i.name}
                    disabled={i.updating}
                  >
                    Update
                  </button>
                </td>
              </tr>
            </tbody>
          </table>

          <.form
            for={@schedule_form}
            id="image-schedule"
            phx-submit="save_schedule"
            class="flex flex-wrap items-end gap-3 mt-2"
          >
            <.input field={@schedule_form[:enabled]} type="checkbox" label="Update on a schedule" />
            <.input
              field={@schedule_form[:interval_hours]}
              type="number"
              label="Every (hours)"
              min="1"
              max="720"
            />
            <button class="btn btn-sm">Save</button>
          </.form>
          <p class="text-xs opacity-60" id="image-schedule-status">
            <span :if={@schedule.enabled and @schedule.next_run_at}>
              Next update {Calendar.strftime(@schedule.next_run_at, "%Y-%m-%d %H:%M UTC")}.
            </span>
            <span :if={@schedule.last_run_at}>
              Last scheduled update {Calendar.strftime(@schedule.last_run_at, "%Y-%m-%d %H:%M UTC")}.
            </span>
          </p>
        </div>
      </section>

      <section class="card bg-base-200">
        <div class="card-body">
          <h2 class="card-title">
            Recent failures
            <.link
              navigate={~p"/admin/errors?agent=#{@agent.agent_id}"}
              class="link text-sm font-normal"
            >
              all
            </.link>
          </h2>
          <p :if={@failures == []} class="opacity-60">No failures recorded.</p>
          <KuiperCoordinatorWeb.Admin.ErrorsLive.failures
            :if={@failures != []}
            id="agent-failures"
            failures={@failures}
          />
        </div>
      </section>
    </Layouts.admin>
    """
  end
end
