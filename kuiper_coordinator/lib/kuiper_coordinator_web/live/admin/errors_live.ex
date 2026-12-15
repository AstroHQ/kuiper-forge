defmodule KuiperCoordinatorWeb.Admin.ErrorsLive do
  @moduledoc """
  Recent errors across agents (parity UI7, #74, error_routes.rs): kind and agent filters (an
  unknown kind shows everything), the newest 200 a page at a time, last-24-hour counts by kind
  and per agent (unknown kinds count toward the total, 33b1c0f), errors per day for the last two
  weeks, hostname falling back to the agent id.
  """
  use KuiperCoordinatorWeb, :live_view

  alias KuiperCoordinator.{AgentFailures, Agents}
  alias KuiperCoordinator.Admin.Dashboard

  @limit 200
  @chart_days 14
  @page_sizes [15, 25, 50, 100]
  @month_abbr ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @impl true
  def mount(_params, _session, socket),
    do: {:ok, assign(socket, page_title: "Errors", limit: @limit)}

  @impl true
  def handle_params(params, _uri, socket) do
    kind = AgentFailures.parse_kind(params["kind"])
    agent = if is_binary(params["agent"]) and params["agent"] != "", do: params["agent"]
    now = DateTime.utc_now()

    agents =
      Agents.list_agents() |> Enum.map(&{&1.agent_id, &1.hostname}) |> Enum.sort_by(&elem(&1, 1))

    names = Map.new(agents)
    hostname = &Map.get(names, &1, &1)

    last_day =
      AgentFailures.count_rows(AgentFailures.counts_since(DateTime.add(now, -86_400)), hostname)

    totals =
      last_day
      |> Enum.map(& &1.counts)
      |> Enum.zip_with(&Enum.sum/1)
      |> then(&if(&1 == [], do: List.duplicate(0, length(AgentFailures.kinds())), else: &1))

    failures =
      for f <- AgentFailures.recent_all(kind, agent, @limit) do
        Map.merge(f, %{
          hostname: hostname.(f.agent_id),
          ago: Dashboard.format_age(DateTime.diff(now, f.occurred_at))
        })
      end

    per = page_size(params["per"])
    pages = max(ceil(length(failures) / per), 1)
    page = params["page"] |> int() |> max(1) |> min(pages)

    {:noreply,
     assign(socket,
       kind: kind,
       agent: agent,
       agents: agents,
       last_day: last_day,
       totals: totals,
       failures: failures,
       per: per,
       page: page,
       pages: pages,
       failures_24h: Enum.sum_by(last_day, & &1.total),
       chart: Jason.encode!(%{errors: daily_chart(DateTime.to_date(now))})
     )}
  end

  defp int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> 1
    end
  end

  defp int(_), do: 1

  defp page_size(v) do
    n = int(v)
    if is_binary(v) and n in @page_sizes, do: n, else: hd(@page_sizes)
  end

  @doc "Failures per UTC day and kind for the chart: the last two weeks, today last."
  def daily_chart(today) do
    days = for i <- (@chart_days - 1)..0//-1, do: Date.add(today, -i)
    counts = Map.new(AgentFailures.daily_counts(hd(days)), fn {d, k, n} -> {{d, k}, n} end)

    %{
      buckets: Enum.map(days, &"#{Enum.at(@month_abbr, &1.month - 1)} #{&1.day}"),
      series:
        for {kind, label} <- AgentFailures.kinds() do
          %{kind: kind, label: label, data: Enum.map(days, &Map.get(counts, {&1, kind}, 0))}
        end
    }
  end

  @impl true
  def handle_event("filter", params, socket) do
    {:noreply,
     push_patch(socket,
       to: path(params["kind"], params["agent"], params["per"] || socket.assigns.per, 1)
     )}
  end

  # the defaults stay out of the URL
  defp path(kind, agent, per, page) do
    query =
      [kind: kind, agent: agent, per: per, page: page]
      |> Enum.reject(fn
        {:per, v} -> to_string(v) == to_string(hd(@page_sizes))
        {:page, v} -> v == 1
        {_, v} -> v in [nil, ""]
      end)

    ~p"/admin/errors?#{query}"
  end

  # page numbers to show: the ends, the current page and its neighbours, nil for a gap
  defp page_numbers(_page, pages) when pages <= 7, do: Enum.to_list(1..pages)

  defp page_numbers(page, pages) do
    [1, page - 1, page, page + 1, pages]
    |> Enum.filter(&(&1 in 1..pages))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.chunk_every(2, 1)
    |> Enum.flat_map(fn
      [a, b] when b - a > 1 -> [a, nil]
      [a | _] -> [a]
    end)
  end

  defp breakdown(row, kinds) do
    for {{_, label}, n} <- Enum.zip(kinds, row.counts), n > 0 do
      "#{n} #{String.downcase(label)}"
    end
    |> Enum.join(", ")
  end

  @impl true
  def render(assigns) do
    first = (assigns.page - 1) * assigns.per

    assigns =
      assign(assigns,
        kinds: AgentFailures.kinds(),
        page_sizes: @page_sizes,
        first: first,
        shown: Enum.slice(assigns.failures, first, assigns.per)
      )

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:diagnostics}
    >
      <.page_header>Diagnostics</.page_header>
      <.diagnostics_tabs active={:errors} failures={@failures_24h} />

      <div class="grid grid-cols-1 gap-4 lg:grid-cols-2">
        <section class="panel" id="last-day">
          <.panel_header>Last 24 hours</.panel_header>
          <div class="grid grid-cols-2 gap-2.5 px-5" id="count-totals">
            <div :for={{{kind, label}, n} <- Enum.zip(@kinds, @totals)} class="well px-3 py-2.5">
              <div class="text-2xl font-bold tracking-[-.8px]" id={"count-#{kind}"}>{n}</div>
              <div class="mt-1 flex items-center gap-1.5 text-xs text-secondary">
                <span class={["size-2 rounded-xs", kind_dot(kind)]} aria-hidden="true"></span>
                {label}
              </div>
            </div>
          </div>
          <div class="space-y-1.5 px-5 pt-3 pb-5">
            <p :if={@last_day == []} class="text-secondary" id="last-day-empty">
              No failures in the last 24 hours.
            </p>
            <.link
              :for={r <- @last_day}
              navigate={~p"/admin/agents/#{r.agent_id}"}
              id={"count-#{r.agent_id}"}
              class="flex items-baseline justify-between gap-3 rounded bg-base-200 px-2.5 py-1.5 hover:bg-neutral/60"
            >
              <span class="min-w-0 truncate font-medium">{r.hostname}</span>
              <span class="shrink-0 text-secondary">
                {r.total}<span :if={breakdown(r, @kinds) != ""}> · {breakdown(r, @kinds)}</span>
              </span>
            </.link>
          </div>
        </section>

        <section class="panel flex flex-col" id="errors-per-day">
          <.panel_header>
            Errors per day, last 14 days
            <:subtitle>UTC days, from the failures still kept for each agent</:subtitle>
          </.panel_header>
          <div
            id="errors-chart"
            phx-hook="MetricsCharts"
            phx-update="ignore"
            data-charts={@chart}
            class="relative min-h-52 flex-1 px-5 pb-4"
          >
            <canvas data-chart="errors" aria-label="Errors per day by kind" role="img"></canvas>
          </div>
        </section>
      </div>

      <section class="panel" id="recent">
        <.panel_header>
          Recent errors <span class="font-normal text-secondary">({length(@failures)})</span>
          <:aside>
            <form
              id="error-filter"
              phx-change="filter"
              class="flex max-w-full min-w-0 flex-wrap items-center gap-2.5"
            >
              <div class="segmented" role="radiogroup" aria-label="Kind">
                <label :for={{k, label} <- [{"", "All"} | @kinds]}>
                  <input
                    class="sr-only"
                    type="radio"
                    name="kind"
                    value={k}
                    checked={k == (@kind || "")}
                  />{label}
                </label>
              </div>
              <label class="flex items-center gap-2" for="agent">
                Agent
                <select id="agent" name="agent" class="select w-56 max-w-full">
                  <option value="">All agents</option>
                  <option :for={{id, host} <- @agents} value={id} selected={id == @agent}>
                    {host}
                  </option>
                </select>
              </label>
            </form>
          </:aside>
        </.panel_header>

        <.empty :if={@failures == []} id="failures-empty">No failures match.</.empty>
        <.failures :if={@failures != []} id="failures" failures={@shown} show_agent />

        <div
          :if={@failures != []}
          class="flex flex-wrap items-center justify-between gap-3 border-t border-base-300 px-5 py-3"
          id="pager"
        >
          <form
            id="page-size"
            phx-change="filter"
            class="flex flex-wrap items-center gap-x-4 gap-y-2 text-secondary"
          >
            <span id="page-range">
              Showing {@first + 1}–{@first + length(@shown)} of {length(@failures)}<span :if={
                length(@failures) == @limit
              }>, the newest {@limit}</span>
            </span>
            <input type="hidden" name="kind" value={@kind} />
            <input type="hidden" name="agent" value={@agent} />
            <label class="flex items-center gap-2" for="per">
              Per page
              <select id="per" name="per" class="select select-sm w-auto">
                <option :for={n <- @page_sizes} value={n} selected={n == @per}>{n}</option>
              </select>
            </label>
          </form>
          <nav :if={@pages > 1} class="flex items-center gap-1" aria-label="Pages">
            <.link
              :if={@page > 1}
              patch={path(@kind, @agent, @per, @page - 1)}
              class="btn btn-sm"
              id="page-prev"
            >
              <.icon name="hero-chevron-left-micro" class="size-4" /> Prev
            </.link>
            <%= for n <- page_numbers(@page, @pages) do %>
              <span :if={is_nil(n)} class="px-1.5 text-secondary" aria-hidden="true">…</span>
              <.link
                :if={n}
                patch={path(@kind, @agent, @per, n)}
                aria-current={n == @page && "page"}
                class={["btn btn-sm btn-square", if(n == @page, do: "btn-active", else: "btn-ghost")]}
              >
                {n}
              </.link>
            <% end %>
            <.link
              :if={@page < @pages}
              patch={path(@kind, @agent, @per, @page + 1)}
              class="btn btn-sm"
              id="page-next"
            >
              Next <.icon name="hero-chevron-right-micro" class="size-4" />
            </.link>
          </nav>
        </div>
      </section>
    </Layouts.admin>
    """
  end

  defp kind_dot("runner_failed"), do: "bg-error"
  defp kind_dot("runner_lost"), do: "bg-warning"
  defp kind_dot("command_failed"), do: "bg-[#c792ea]"
  defp kind_dot("command_rejected"), do: "bg-info"
  defp kind_dot(_), do: "bg-neutral"

  attr :id, :string, required: true
  attr :failures, :list, required: true
  attr :show_agent, :boolean, default: false

  @doc "A failures table."
  def failures(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table class="table min-w-[860px]" id={@id}>
        <thead>
          <tr>
            <th>When</th>
            <th :if={@show_agent}>Agent</th>
            <th>Type</th>
            <th>Runner / job</th>
            <th>Error</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={f <- @failures} id={"failure-#{f.id}"}>
            <td
              class="whitespace-nowrap text-secondary"
              title={Calendar.strftime(f.occurred_at, "%Y-%m-%d %H:%M:%S UTC")}
            >
              {f.ago} ago
            </td>
            <td :if={@show_agent}>
              <.link navigate={~p"/admin/agents/#{f.agent_id}"} class="font-medium hover:text-primary">
                {f.hostname}
              </.link>
            </td>
            <td><.failure_pill kind={f.kind} /></td>
            <td>
              <code>{f.runner_name || "-"}</code>
              <div :if={f.job_key} class="text-xs text-secondary">{f.job_key}</div>
            </td>
            <td><code class="whitespace-pre-wrap break-all text-xs">{f.message}</code></td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :failures, :list, required: true

  @doc "An agent's failures as a compact list, for the agent page."
  def failure_list(assigns) do
    ~H"""
    <div id={@id} class="max-h-[440px] overflow-y-auto">
      <div
        :for={f <- @failures}
        id={"failure-#{f.id}"}
        class="flex flex-wrap items-start gap-x-3 gap-y-1.5 border-t border-base-300 px-5 py-3 sm:flex-nowrap"
      >
        <span class="shrink-0 sm:w-[112px]"><.failure_pill kind={f.kind} /></span>
        <span class="order-last min-w-0 basis-full sm:order-none sm:flex-1 sm:basis-0">
          <code class="block whitespace-pre-wrap break-words text-xs">{f.message}</code>
          <span class="mt-0.5 block break-all text-xs text-secondary">
            {f.runner_name || "-"}<span :if={f.job_key}> · {f.job_key}</span>
          </span>
        </span>
        <span
          class="ml-auto shrink-0 whitespace-nowrap text-xs text-secondary"
          title={Calendar.strftime(f.occurred_at, "%Y-%m-%d %H:%M:%S UTC")}
        >
          {f.ago} ago
        </span>
      </div>
    </div>
    """
  end
end
