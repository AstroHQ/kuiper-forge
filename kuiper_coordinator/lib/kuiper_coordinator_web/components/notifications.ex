defmodule KuiperCoordinatorWeb.Notifications do
  @moduledoc """
  The bell in the admin header: the newest agent failures of the last 24 hours in a dropdown,
  with a dot on the bell when there are any. Nothing is marked as read, so the dot goes away
  when the last failure is a day old.
  """
  use KuiperCoordinatorWeb, :live_component

  alias KuiperCoordinator.{AgentFailures, Agents}
  alias KuiperCoordinator.Admin.Dashboard

  @shown 5

  @impl true
  def update(%{count: count, id: id}, socket) do
    # pages recount on their own refresh, so the list is only read again when the count changes
    socket =
      if socket.assigns[:count] == count,
        do: socket,
        else: assign(socket, failures: recent(count))

    {:ok, assign(socket, id: id, count: count)}
  end

  defp recent(0), do: []

  defp recent(_count) do
    now = DateTime.utc_now()
    since = DateTime.add(now, -86_400)
    names = Map.new(Agents.list_agents(), &{&1.agent_id, &1.hostname})

    for f <- AgentFailures.recent_all(nil, nil, @shown),
        DateTime.compare(f.occurred_at, since) != :lt do
      %{
        id: f.id,
        kind: f.kind,
        message: f.message,
        agent_id: f.agent_id,
        hostname: Map.get(names, f.agent_id, f.agent_id),
        ago: Dashboard.format_age(DateTime.diff(now, f.occurred_at))
      }
    end
  end

  defp title(0), do: "No errors in the last 24 hours"
  defp title(1), do: "1 error in the last 24 hours"
  defp title(n), do: "#{n} errors in the last 24 hours"

  @impl true
  def render(assigns) do
    ~H"""
    <details
      class="dropdown dropdown-end"
      id="notifications"
      phx-mounted={JS.ignore_attributes(["open"])}
      phx-click-away={JS.remove_attribute("open")}
    >
      <summary
        class="relative block cursor-pointer list-none rounded-[5px] p-1 text-secondary hover:text-white [&::-webkit-details-marker]:hidden"
        aria-label={title(@count)}
        title={title(@count)}
      >
        <.icon name="hero-bell" class="size-5" />
        <span
          :if={@count > 0}
          id="notifications-dot"
          class="absolute top-[3px] right-1 size-[9px] rounded-full border-[1.5px] border-base-200 bg-primary"
        ></span>
      </summary>
      <div
        class="dropdown-content z-30 mt-2 w-[min(360px,calc(100vw-5.5rem))] overflow-hidden rounded-[10px] border border-[#3d424b] bg-[#22262e] shadow-[0_12px_34px_#0007]"
        id="notifications-panel"
      >
        <div class="flex items-baseline justify-between gap-3 px-3.5 pt-3 pb-2.5">
          <b class="text-sm">Recent errors</b>
          <span :if={@count > 0} class="text-xs text-secondary" id="notifications-count">
            {@count} in the last 24 hours
          </span>
        </div>
        <p
          :if={@failures == []}
          class="px-3.5 pb-3.5 text-[13px] text-secondary"
          id="notifications-empty"
        >
          No errors in the last 24 hours.
        </p>
        <ul :if={@failures != []} id="notifications-list">
          <li :for={f <- @failures} class="border-t border-[#33373f]">
            <.link
              navigate={~p"/admin/errors?#{[agent: f.agent_id]}"}
              id={"notification-#{f.id}"}
              class="block px-3.5 py-2.5 hover:bg-white/5"
            >
              <span class="flex items-center justify-between gap-3">
                <.failure_pill kind={f.kind} />
                <span class="shrink-0 text-xs text-secondary">{f.ago} ago</span>
              </span>
              <span class="mt-1.5 block truncate text-[13px]" title={f.message}>{f.message}</span>
              <span class="mt-0.5 block truncate text-xs text-secondary">{f.hostname}</span>
            </.link>
          </li>
        </ul>
        <.link
          navigate={~p"/admin/errors"}
          id="notifications-all"
          class="block border-t border-[#33373f] px-3.5 py-2.5 text-[13px] text-primary hover:bg-white/5"
        >
          All errors
        </.link>
      </div>
    </details>
    """
  end
end
