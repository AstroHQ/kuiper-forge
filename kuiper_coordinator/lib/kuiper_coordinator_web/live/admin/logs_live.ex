defmodule KuiperCoordinatorWeb.Admin.LogsLive do
  @moduledoc """
  Every agent's uploaded logs in one place: filter by agent, level and text, page back with a
  `before` row id, all in the URL. The newest page can follow uploads live, with only the new
  lines appended and the page's size kept in the DOM. The coordinator's own log isn't stored, so
  it isn't here.
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.Agents
  alias KuiperCoordinatorWeb.LogLines

  @page_size 500

  @impl true
  def mount(_params, _session, socket) do
    agents = Agents.list_agents()

    {:ok,
     socket
     |> assign(
       page_title: "Logs",
       subscribed?: false,
       agents: Enum.sort_by(agents, & &1.hostname),
       hosts: Map.new(agents, &{&1.agent_id, &1.hostname})
     )
     |> stream_configure(:lines, dom_id: &"log-#{&1.id}")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    min_level = Agents.level_filter(params["level"])
    before = row_id(params["before"])
    q = presence(params["q"])
    agent = if Map.has_key?(socket.assigns.hosts, params["agent"]), do: params["agent"]
    live? = params["live"] not in [nil, ""] and is_nil(before)

    socket =
      socket
      |> assign(
        level: Agents.level_name(min_level),
        min_level: min_level,
        before: before,
        q: q && String.trim(q),
        agent: agent,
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

  defp row_id(v) when is_binary(v) do
    case Integer.parse(v) do
      {id, ""} when id > 0 and id < 0x7FFFFFFFFFFFFFFF -> id
      _ -> nil
    end
  end

  defp row_id(_), do: nil

  defp opts(assigns), do: [agent_id: assigns.agent, search: assigns.q]

  defp load(socket) do
    %{min_level: min_level, before: before} = socket.assigns
    # taken before the page, so a line stored in between is appended, never lost
    last_id = Agents.last_fleet_log_id()
    lines = Agents.fleet_logs(min_level, before, @page_size, opts(socket.assigns))

    older =
      if length(lines) == @page_size,
        do: List.last(lines).id,
        else: Agents.fleet_logs_below(before || last_id + 1, opts(socket.assigns))

    socket
    |> assign(older: older, empty?: lines == [], last_id: last_id, count: length(lines))
    |> stream(:lines, Enum.reverse(lines), reset: true)
  end

  defp follow(socket, live?) do
    cond do
      live? and not socket.assigns.subscribed? and connected?(socket) ->
        Agents.subscribe_fleet_logs()
        assign(socket, subscribed?: true)

      not live? and socket.assigns.subscribed? ->
        Agents.unsubscribe_fleet_logs()
        assign(socket, subscribed?: false)

      true ->
        socket
    end
  end

  @impl true
  def handle_info(:new_logs, %{assigns: %{live?: true}} = socket) do
    %{min_level: min_level, last_id: last_id} = socket.assigns
    # read before the lines: a batch stored in between is above it and comes with the next message
    newest = Agents.last_fleet_log_id()
    lines = Agents.fleet_logs_after(min_level, last_id, @page_size, opts(socket.assigns))

    # with a filter, lines that don't match still move the cursor on
    last_id = Enum.reduce(lines, max(last_id, newest), &max(&1.id, &2))
    socket = Enum.reduce(lines, socket, &stream_insert(&2, :lines, &1, limit: -@page_size))

    {:noreply,
     assign(socket,
       last_id: last_id,
       empty?: socket.assigns.empty? and lines == [],
       count: min(socket.assigns.count + length(lines), @page_size)
     )}
  end

  def handle_info(:new_logs, socket), do: {:noreply, socket}

  @impl true
  def handle_event("filter", params, socket) do
    to =
      logs_path(
        %{
          level: params["level"],
          agent: presence(params["agent"]),
          q: presence(params["q"]),
          live?: params["live"] == "true"
        },
        nil
      )

    {:noreply, push_patch(socket, to: to)}
  end

  # a page of older lines isn't live
  defp logs_path(a, before) do
    query =
      [level: a.level, agent: a.agent, q: a.q, before: before, live: a.live? && !before && "1"]
      |> Enum.reject(fn {_, v} -> v in [nil, false, "", "trace"] end)

    ~p"/admin/logs?#{query}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:diagnostics}
    >
      <.page_header live={@live?}>Diagnostics</.page_header>
      <.diagnostics_tabs active={:logs} failures={@failures_24h} />
      <p class="-mt-1.5 text-[13px] text-secondary">
        What the agents upload. The coordinator's own log stays on its host.
      </p>

      <section class="panel p-4" id="logs">
        <form
          id="log-filter"
          phx-change="filter"
          phx-submit="filter"
          class="mb-3 flex flex-wrap items-center gap-2.5"
        >
          <.pick
            name="agent"
            value={@agent || ""}
            label="Agent"
            class="max-w-[220px]"
            options={[{"", "All agents"} | Enum.map(@agents, &{&1.agent_id, &1.hostname})]}
          />
          <div class="segmented" role="radiogroup" aria-label="Level" id="level">
            <label :for={{l, label, hint} <- LogLines.levels()} title={hint}>
              <input class="sr-only" type="radio" name="level" value={l} checked={l == @level} />{label}
            </label>
          </div>
          <label class="input w-56 max-w-full">
            <.icon name="hero-magnifying-glass" class="size-4 text-secondary" />
            <input
              type="search"
              name="q"
              id="log-search"
              value={@q}
              placeholder="Search messages"
              aria-label="Search messages"
              phx-debounce="250"
            />
          </label>
          <label
            :if={is_nil(@before)}
            class={["btn gap-2", @live? && "btn-active"]}
            id="live"
            title="Append new lines as agents upload them"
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
          <.link :if={@older} patch={logs_path(assigns, @older)} class="btn" id="older-logs">
            Load older
          </.link>
          <.link :if={@before} patch={logs_path(assigns, nil)} class="btn" id="newest-logs">
            Newest
          </.link>
          <span class="text-[13px] text-secondary sm:ml-auto">
            <span id="log-count">{@count}</span>
            lines · times are <span class="local-tz" id="log-tz" phx-update="ignore">UTC</span>, from each agent's clock
          </span>
        </form>

        <.empty :if={@empty? and @agents == []} id="log-empty" icon="hero-command-line">
          No agents registered yet, so there are no logs.
        </.empty>
        <.empty :if={@empty? and @agents != []} id="log-empty" icon="hero-command-line">
          {if @before || @q || @agent || @level != "trace",
            do: "No log lines match.",
            else: "No logs yet. Agents upload theirs after they connect."}
        </.empty>

        <LogLines.log_view
          lines={@streams.lines}
          follow={is_nil(@before)}
          hidden={@empty?}
          hosts={@hosts}
        />
      </section>
    </Layouts.admin>
    """
  end
end
