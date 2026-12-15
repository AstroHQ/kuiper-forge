defmodule KuiperCoordinatorWeb.AgentChrome do
  @moduledoc """
  What every tab of an agent's page starts with: the machine, its state, pause and revoke, the
  notice for an agent that takes no work, and the tabs. The pause and revoke events are handled
  here too, so the tabs that are their own LiveView act the same.
  """
  use KuiperCoordinatorWeb, :html

  alias KuiperCoordinator.Admin.{Dashboard, Fleet}
  alias KuiperCoordinator.Agents

  @events ~w(set_available revoke)

  @doc "The events `handle/3` takes."
  def events, do: @events

  @doc """
  Pauses or resumes the agent (#40: no new runners, running ones finish), or revokes its
  certificate. Returns the socket; the LiveView reloads its data after.
  """
  def handle("set_available", %{"available" => available} = params, socket) do
    agent_id = params["agent"] || socket.assigns.agent_id

    case Agents.set_unavailable(agent_id, available != "true") do
      :ok -> socket
      {:error, :not_found} -> Phoenix.LiveView.put_flash(socket, :error, "Agent not found")
    end
  end

  def handle("revoke", _params, socket) do
    case Agents.revoke_agent(socket.assigns.agent_id) do
      :ok ->
        socket
        |> Phoenix.LiveView.put_flash(:info, "Agent #{socket.assigns.agent.hostname} revoked")
        |> Phoenix.LiveView.push_navigate(to: ~p"/admin/agents")

      {:error, :not_found} ->
        Phoenix.LiveView.put_flash(socket, :error, "Agent not found")
    end
  end

  @doc "The pause or resume button for an agent, the same on its page and in the agent menus."
  attr :agent, :map, required: true
  attr :class, :any, default: "btn"
  attr :rest, :global

  def pause_button(assigns) do
    ~H"""
    <button
      :if={!@agent.revoked?}
      type="button"
      id={"available-#{@agent.agent_id}"}
      class={@class}
      phx-click="set_available"
      phx-value-agent={@agent.agent_id}
      phx-value-available={to_string(not is_nil(@agent.unavailable_at))}
      aria-pressed={to_string(not is_nil(@agent.unavailable_at))}
      title="A paused agent gets no new runners. Its running ones finish."
      {@rest}
    >
      <.icon
        name={if @agent.unavailable_at, do: "hero-play-micro", else: "hero-pause-micro"}
        class="size-4"
      />
      {if @agent.unavailable_at, do: "Resume agent", else: "Pause agent"}
    </button>
    """
  end

  attr :agent, :map, required: true
  attr :tab, :atom, required: true, values: [:overview, :runners, :images, :logs]
  attr :runners, :integer, required: true
  slot :tools, doc: "left of the pause button"

  def agent_header(assigns) do
    a = assigns.agent

    assigns =
      assign(assigns,
        state: Fleet.state(a),
        used: if(a.online?, do: Dashboard.capacity_used(a), else: a.active_vms),
        mac: a.online? && Fleet.macos_limit(a)
      )

    ~H"""
    <.page_header back={{"Agents", ~p"/admin/agents"}} crumb={@agent.hostname}>
      <:lead><.machine agent={@agent} class="w-[74px] max-sm:w-[52px]" /></:lead>
      {@agent.hostname}
      <:status><.agent_state agent={@agent} id="agent-status" /></:status>
      <:subtitle>
        <span id="agent-kind">
          {agent_kind(@agent, chip: true)}
          <span :if={@agent.version} id="agent-version">
            · Agent {@agent.version}
            <.update_badge :if={@agent.update} agent={@agent} />
          </span>
        </span>
      </:subtitle>
      <:actions>
        {render_slot(@tools)}
        <.pause_button agent={@agent} />
        <.more_menu :if={!@agent.revoked?} id="agent-menu" button_class="btn btn-square">
          <button
            type="button"
            id="revoke"
            class="text-error"
            phx-click="revoke"
            data-confirm="Revoke this agent? Its certificate stops working and it disconnects now."
          >
            <.icon name="hero-no-symbol" class="size-4" /> Revoke certificate
          </button>
        </.more_menu>
      </:actions>
    </.page_header>

    <div
      :if={@agent.unavailable_at && !@agent.revoked?}
      id="agent-notice-paused"
      class="alert alert-warning"
      role="status"
    >
      <.icon name="hero-pause-circle" class="size-5 shrink-0" />
      <span>
        Paused since {Calendar.strftime(@agent.unavailable_at, "%Y-%m-%d %H:%M UTC")}. It gets no new
        runners, and the ones running finish.
      </span>
    </div>
    <div
      :if={@state == :offline}
      id="agent-notice-offline"
      class="alert alert-error"
      role="status"
    >
      <.icon name="hero-exclamation-triangle" class="size-5 shrink-0" />
      <span>
        Not connected. Limits, labels and images are what the agent reports, so they're missing until
        it's back.
      </span>
    </div>
    <div
      :if={@state == :revoked}
      id="agent-notice-revoked"
      class="alert alert-error"
      role="status"
    >
      <.icon name="hero-no-symbol" class="size-5 shrink-0" />
      <span>This agent's certificate is revoked. It can't connect again.</span>
    </div>

    <div class="-mt-1 flex flex-wrap items-end justify-between gap-x-6 gap-y-2 border-b border-base-300">
      <nav class="flex gap-[30px] max-sm:gap-5" id="agent-tabs" aria-label="Agent sections">
        <.link
          :for={
            {key, label, path} <- [
              {:overview, "Overview", ~p"/admin/agents/#{@agent.agent_id}"},
              {:runners, "Runners", ~p"/admin/agents/#{@agent.agent_id}/runners"},
              {:images, "VM images", ~p"/admin/agents/#{@agent.agent_id}/images"},
              {:logs, "Logs", ~p"/admin/agents/#{@agent.agent_id}/logs"}
            ]
          }
          navigate={path}
          class="tabline h-[42px]"
          aria-current={@tab == key && "page"}
        >
          {label}
          <span :if={key == :runners} class="badge" id="agent-runner-count">{@runners}</span>
        </.link>
      </nav>
      <p
        class="flex flex-wrap items-center gap-x-5 gap-y-1 pb-2.5 text-sm text-secondary"
        id="agent-capacity"
      >
        <span class="flex items-center gap-2">
          <.icon name="hero-cube" class="size-4" />
          <span>
            <b class="font-normal text-base-content">{@used}</b>
            / {Dashboard.capacity_max(@agent)} VMs
          </span>
        </span>
        <span :if={@mac} class="flex items-center gap-2">
          <.os_icon os={:macos} class="size-3.5" />
          <span><b class="font-normal text-base-content">{@mac.used}</b> / {@mac.max} macOS</span>
        </span>
        <span :if={@mac && @mac.max > 0 && @mac.used >= @mac.max} class="badge badge-warning">
          At limit
        </span>
      </p>
    </div>
    """
  end
end
