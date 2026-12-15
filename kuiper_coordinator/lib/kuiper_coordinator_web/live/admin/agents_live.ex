defmodule KuiperCoordinatorWeb.Admin.AgentsLive do
  @moduledoc """
  Every agent, as cards or a list, with search and provider and state filters kept in the URL.
  Register agent opens a dialog that creates a token and shows its `kfr1_` bundle once (D60),
  with the command for each kind of agent; the same dialog lists the tokens still pending, and
  closing it drops the bundle.
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.{Admin, AgentRegistry, Agents}
  alias KuiperCoordinator.Admin.Dashboard
  alias KuiperCoordinatorWeb.{AgentChrome, AgentGrid, JobDrawer, RegisterModal}

  @refresh_ms 5_000
  @agent_kinds ~w(tart proxmox libvirt)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())
      :timer.send_interval(@refresh_ms, :refresh)
    end

    {:ok, socket |> assign(page_title: "Agents") |> close_register()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket |> assign(filters: AgentGrid.parse(params), job_key: params["job"]) |> load()}
  end

  defp load(socket) do
    dash = Dashboard.build()

    assign(socket,
      dash: dash,
      failures_24h: dash.failures_24h,
      job: JobDrawer.load(socket.assigns.job_key, dash)
    )
  end

  defp close_register(socket) do
    assign(socket,
      register_open: false,
      new_bundle: nil,
      register_error: nil,
      register_kind: hd(@agent_kinds)
    )
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}
  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}
  def handle_info({:agent_event, _, _}, socket), do: {:noreply, socket}
  def handle_info(_agent_change, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("register_agent", _params, socket) do
    socket = assign(socket, register_open: true, new_bundle: nil, register_error: nil)

    case Agents.create_registration_token(3600, socket.assigns.current_admin.username) do
      {:ok, token} ->
        case bundle(token) do
          {:ok, bundle} ->
            {:noreply, socket |> assign(new_bundle: bundle) |> load()}

          {:error, reason} ->
            Agents.delete_registration_token(token.token)

            {:noreply,
             socket
             |> assign(register_error: "Couldn't build the registration bundle: #{reason}")
             |> load()}
        end

      {:error, _} ->
        {:noreply, assign(socket, register_error: "Failed to create token")}
    end
  end

  # the pending tokens, without making a new one
  def handle_event("show_tokens", _params, socket),
    do: {:noreply, socket |> assign(register_open: true) |> load()}

  def handle_event("register_kind", %{"kind" => kind}, socket) when kind in @agent_kinds,
    do: {:noreply, assign(socket, register_kind: kind)}

  def handle_event("close_register", _params, socket), do: {:noreply, close_register(socket)}

  def handle_event("delete_token", %{"handle" => handle}, socket) do
    Agents.delete_registration_token_by_handle(handle)
    {:noreply, load(socket)}
  end

  def handle_event("filter", params, socket) do
    filters = AgentGrid.parse(Map.put(params, "view", socket.assigns.filters.view))
    {:noreply, push_patch(socket, to: page_path(filters, nil), replace: true)}
  end

  def handle_event("set_available", params, socket),
    do: {:noreply, "set_available" |> AgentChrome.handle(params, socket) |> load()}

  defp page_path(filters, job) do
    ~p"/admin/agents?#{AgentGrid.query(filters) ++ if(job, do: [job: job], else: [])}"
  end

  # the bundle carries the CA, which is only loaded when agent gRPC is on
  defp bundle(token) do
    {:ok, Agents.registration_bundle(token, Admin.coordinator_url())}
  rescue
    # an unreadable or unloaded CA is a message on the page, never a crashed LiveView (D58)
    e ->
      require Logger
      Logger.error("Registration bundle failed: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp agent_kinds, do: @agent_kinds

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        shown: assigns.dash.agents |> AgentGrid.filter(assigns.filters) |> AgentGrid.sorted()
      )

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:agents}
    >
      <.page_header live>
        Agents
        <:actions>
          <button
            :if={@dash.tokens != []}
            id="pending-tokens"
            class="btn"
            phx-click="show_tokens"
            title="registration tokens not used yet"
          >
            {length(@dash.tokens)} pending
          </button>
          <button id="register-agent" class="btn btn-primary" phx-click="register_agent">
            <.icon name="hero-plus" class="size-4" /> Register agent
          </button>
        </:actions>
      </.page_header>

      <.section_header count={length(@dash.agents)} count_id="agent-count">
        All agents
        <:aside>
          <AgentGrid.agent_filters
            filters={@filters}
            providers={AgentGrid.providers(@dash.agents)}
            states={~w(online paused offline revoked)}
            view_path={&page_path(%{@filters | view: &1}, nil)}
            search
          />
        </:aside>
      </.section_header>

      <AgentGrid.agent_grid
        agents={@shown}
        runners={@dash.runners}
        view={@filters.view}
        job_path={&page_path(@filters, &1)}
        empty={
          if @dash.agents == [],
            do: "No agents registered yet. Register one to add capacity.",
            else: "No agents match. Try another name, provider or state."
        }
      />

      <JobDrawer.job_drawer :if={@job} job={@job} close={page_path(@filters, nil)} />

      <RegisterModal.register_modal
        :if={@register_open}
        bundle={@new_bundle}
        error={@register_error}
        kind={@register_kind}
        kinds={agent_kinds()}
        tokens={@dash.tokens}
      />
    </Layouts.admin>
    """
  end
end
