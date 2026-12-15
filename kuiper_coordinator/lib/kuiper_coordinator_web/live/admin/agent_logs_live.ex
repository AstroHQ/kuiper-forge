defmodule KuiperCoordinatorWeb.Admin.AgentLogsLive do
  @moduledoc """
  An agent's uploaded logs (parity UI5, agent_log_routes.rs + agent_logs.html): level filter,
  a search over message and target, `before` cursor paging 500 at a time, shown oldest first in
  a bounded dark terminal box, every level colored, a fixed-width level column, and times in the
  browser's local zone.

  Live tail on the newest page only: uploads are announced on PubSub (`Agents.subscribe_logs/1`)
  and only the new lines are appended to the stream (the newest 500 stay in the DOM). The `.LogView`
  hook follows the bottom, pauses when you scroll up, and shows a "Jump to newest" button.
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.{AgentRegistry, Agents, Runners}
  alias KuiperCoordinator.Admin.Dashboard
  alias KuiperCoordinatorWeb.{AgentChrome, LogLines}
  alias KuiperCoordinatorWeb.Admin.NotFound

  @page_size 500

  @impl true
  def mount(%{"agent_id" => agent_id}, _session, socket) do
    if connected?(socket),
      do: Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())

    socket = socket |> assign(agent_id: agent_id, subscribed?: false) |> load_agent()

    {:ok,
     socket
     |> assign(page_title: "#{socket.assigns.agent.hostname} logs")
     |> stream_configure(:lines, dom_id: &"log-#{&1.id}")}
  end

  # the header's state: the agent with what its connection reports, and how many runners it has
  defp load_agent(socket) do
    agent = Agents.get_agent(socket.assigns.agent_id) || raise NotFound
    connected = Map.new(AgentRegistry.list(), &{&1.agent_id, &1})
    runners = Enum.filter(Runners.list_runners(), &(&1.agent_id == agent.agent_id))

    assign(socket,
      agent: Dashboard.agent_summary(agent, connected, runners),
      runner_count: length(runners)
    )
  end

  @impl true
  def handle_params(params, _uri, socket) do
    min_level = Agents.level_filter(params["level"])
    before = presence(params["before"])
    q = presence(params["q"])
    live? = params["live"] not in [nil, ""] and is_nil(before)

    socket =
      socket
      |> assign(
        level: Agents.level_name(min_level),
        min_level: min_level,
        before: before,
        q: q && String.trim(q),
        live?: live?,
        failures_24h: KuiperCoordinator.AgentFailures.count_last_day()
      )
      # subscribe first: a batch stored after the snapshot query then always reaches us
      |> follow(live?)
      |> load()

    {:noreply, socket}
  end

  defp presence(v) when is_binary(v) and v != "", do: v
  defp presence(_), do: nil

  defp load(socket) do
    %{agent: agent, min_level: min_level, before: before, q: q} = socket.assigns
    # taken before the page, so a line stored in between is appended, never lost
    last_id = Agents.last_log_id(agent.agent_id)
    lines = Agents.recent_logs(agent.agent_id, min_level, before, @page_size, q)
    older = if length(lines) == @page_size, do: Agents.log_cursor(List.last(lines))

    socket
    |> assign(older: older, empty?: lines == [], last_id: last_id, count: length(lines))
    |> stream(:lines, Enum.reverse(lines), reset: true)
  end

  defp follow(socket, live?) do
    %{agent: agent, subscribed?: subscribed?} = socket.assigns

    cond do
      live? and not subscribed? and connected?(socket) ->
        Agents.subscribe_logs(agent.agent_id)
        assign(socket, subscribed?: true)

      not live? and subscribed? ->
        Agents.unsubscribe_logs(agent.agent_id)
        assign(socket, subscribed?: false)

      true ->
        socket
    end
  end

  @impl true
  def handle_info(msg, socket) when msg in [:tail, :new_logs] do
    %{agent: agent, min_level: min_level, last_id: last_id, live?: live?, q: q} = socket.assigns

    if live? do
      # with a search, lines that don't match still move the cursor on. read before the lines: a batch
      # stored in between is above it and comes with the next message
      newest = if q, do: max(last_id, Agents.last_log_id(agent.agent_id)), else: last_id
      lines = Agents.logs_after(agent.agent_id, min_level, last_id, @page_size, q)
      last_id = Enum.reduce(lines, newest, &max(&1.id, &2))

      socket =
        Enum.reduce(lines, socket, &stream_insert(&2, :lines, &1, limit: -@page_size))

      {:noreply,
       assign(socket,
         last_id: last_id,
         empty?: socket.assigns.empty? and lines == [],
         count: min(socket.assigns.count + length(lines), @page_size)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}
  def handle_info({:agent_event, _, _}, socket), do: {:noreply, socket}
  def handle_info(_agent_change, socket), do: {:noreply, load_agent(socket)}

  @impl true
  def handle_event(event, params, socket) when event in ["set_available", "revoke"] do
    socket = AgentChrome.handle(event, params, socket)
    {:noreply, if(socket.redirected, do: socket, else: load_agent(socket))}
  end

  def handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to:
         path(
           socket.assigns.agent.agent_id,
           params["level"],
           presence(params["q"]),
           nil,
           params["live"] == "true"
         )
     )}
  end

  defp path(agent_id, level, q, before, live?) do
    query =
      [level: level, q: q, before: before, live: live? && "1"]
      |> Enum.reject(fn {_, v} -> v in [nil, false, "", "trace"] end)

    ~p"/admin/agents/#{agent_id}/logs?#{query}"
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, levels: LogLines.levels())

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:agents}
    >
      <AgentChrome.agent_header agent={@agent} tab={:logs} runners={@runner_count} />

      <section class="panel p-4" id="logs">
        <form
          id="log-filter"
          phx-change="filter"
          phx-submit="filter"
          class="mb-3 flex flex-wrap items-center gap-2.5"
        >
          <div class="segmented" role="radiogroup" aria-label="Level" id="level">
            <label :for={{l, label, hint} <- @levels} title={hint}>
              <input class="sr-only" type="radio" name="level" value={l} checked={l == @level} />{label}
            </label>
          </div>
          <input
            type="search"
            name="q"
            id="log-search"
            value={@q}
            class="input w-56 max-w-full"
            placeholder="Search messages"
            aria-label="Search messages"
            phx-debounce="250"
          />
          <label
            :if={is_nil(@before)}
            class={["btn gap-2", @live? && "btn-active"]}
            id="live"
            title="Append new lines as the agent uploads them"
          >
            <input type="hidden" name="live" value="false" />
            <input type="checkbox" name="live" value="true" class="sr-only" checked={@live?} />
            <span
              class={[
                "size-2 rounded-full",
                if(@live?, do: "bg-success motion-safe:animate-pulse", else: "bg-[#4e545e]")
              ]}
              aria-hidden="true"
            ></span>
            {if @live?, do: "Live", else: "Go live"}
          </label>
          <.link
            :if={@older}
            patch={path(@agent.agent_id, @level, @q, @older, false)}
            class="btn"
            id="older-logs"
          >
            Load older
          </.link>
          <.link
            :if={@before}
            patch={path(@agent.agent_id, @level, @q, nil, false)}
            class="btn"
            id="newest-logs"
          >
            Newest
          </.link>
          <span class="text-[13px] text-secondary sm:ml-auto">
            <span id="log-count">{@count}</span>
            lines · times are <span class="local-tz" id="log-tz" phx-update="ignore">UTC</span>, from the agent's clock
          </span>
        </form>

        <p
          :if={@empty? and (@before || @q || @level != "trace")}
          class="py-6 text-secondary"
          id="log-empty"
        >
          No log lines match.
        </p>
        <p
          :if={@empty? and is_nil(@before) and is_nil(@q) and @level == "trace"}
          class="py-6 text-secondary"
          id="log-empty"
        >
          No logs from this agent yet. Older agent versions don't upload logs, and newer ones start after they connect.
        </p>

        <LogLines.log_view lines={@streams.lines} follow={is_nil(@before)} hidden={@empty?} />
      </section>
    </Layouts.admin>
    """
  end
end
