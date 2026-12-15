defmodule KuiperCoordinatorWeb.ChartComponents do
  @moduledoc """
  The line charts of the fleet design, and the host resources and CI performance sections built
  from them. Chart.js draws them through the `Spark` hook in `assets/js/spark_charts.js`.
  """
  use Phoenix.Component
  use KuiperCoordinatorWeb, :verified_routes

  import KuiperCoordinatorWeb.CoreComponents, only: [icon: 1]
  import KuiperCoordinatorWeb.ForgeComponents, only: [section_header: 1]

  alias KuiperCoordinator.HostMetrics
  alias KuiperCoordinator.RunHistory.Summary

  @colors ~w(#ff8953 #84b9ff #63d6b0)

  # at this share of a resource the figure turns red
  @nearly_full 95

  @doc "A duration or amount with its unit letters set smaller than the digits."
  attr :value, :string, required: true

  def figure(assigns) do
    assigns = assign(assigns, parts: Regex.scan(~r/[\d.,]+|[^\d.,]+/, assigns.value))

    ~H"""
    <span
      :for={[part] <- @parts}
      class={!(part =~ ~r/\d/) && "ml-px text-[.6em] font-normal tracking-normal text-secondary"}
    >{part}</span>
    """
  end

  @doc """
  An area chart drawn by the `Spark` hook. `data` is `%{times:, unit:, series:}` (and `bucket_ms`
  when a point covers a span). Charts sharing a `group` inspect the same moment together.
  """
  attr :id, :string, required: true
  attr :data, :map, required: true
  attr :group, :string, required: true
  attr :label, :string, required: true
  attr :class, :any, default: "h-[104px]"

  def spark(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="Spark"
      phx-update="ignore"
      data-chart={Jason.encode!(@data)}
      data-group={@group}
      class={["chart-box", @class]}
      tabindex="0"
      role="img"
      aria-label={@label}
    >
      <canvas></canvas>
    </div>
    """
  end

  @doc "Returns true if `pct` of a resource is close enough to all of it to stand out."
  def nearly_full?(pct), do: is_number(pct) and pct >= @nearly_full

  @doc """
  Host resources: CPU, memory and storage in use now (`now`, a `HostMetrics.total/1`) above
  their share over the range (`series`, a `HostMetrics.series/4`). The aside says whose they are.
  """
  attr :now, :map, required: true
  attr :series, :map, required: true
  slot :aside

  def host_resources(assigns) do
    assigns =
      assign(assigns,
        empty?: assigns.now.reporting == 0 and not history?(assigns.series),
        kinds:
          for {kind, color} <- Enum.zip(HostMetrics.kinds(), @colors) do
            %{
              key: kind,
              color: color,
              label: resource_label(kind),
              icon: resource_icon(kind),
              figure: Map.fetch!(assigns.now, kind),
              data: Map.fetch!(assigns.series, kind)
            }
          end
      )

    ~H"""
    <section id="host-resources">
      <.section_header class="mb-3.5">
        Host resources
        <:aside :if={@aside != []}>{render_slot(@aside)}</:aside>
      </.section_header>
      <div :if={@empty?} class="panel px-[23px] py-8 text-center text-secondary" id="host-empty">
        No host metrics in this range. Agents report their CPU, memory and storage once they run
        a version that reads them.
      </div>
      <div
        :if={!@empty?}
        class="panel grid divide-base-300 max-md:divide-y md:grid-cols-3 md:divide-x"
      >
        <div
          :for={k <- @kinds}
          class="min-w-0 px-[23px] pt-[19px] pb-4 max-sm:grid max-sm:grid-cols-[42%_minmax(0,1fr)] max-sm:items-center max-sm:gap-x-3 max-sm:p-4"
          id={"host-#{k.key}"}
        >
          <div class="flex flex-wrap items-center justify-between gap-x-2 gap-y-1">
            <h3 class="flex items-center gap-[9px]">
              <img src={~p"/images/kuiper/#{k.icon}"} alt="" width="18" height="18" />
              {k.label}
            </h3>
            <span class="text-[13px] text-secondary" data-detail>{resource_detail(k)}</span>
          </div>
          <p
            class={[
              "mt-[11px] mb-[13px] text-3xl leading-tight font-bold tracking-[-1.2px] max-sm:mt-2 max-sm:mb-0 max-sm:text-2xl",
              k.figure && nearly_full?(k.figure.pct) && "text-error"
            ]}
            data-value
          >
            <.figure value={HostMetrics.fmt_pct(k.figure && k.figure.pct)} />
          </p>
          <.spark
            id={"host-#{k.key}-chart"}
            group="host"
            label={"#{k.label} in use over time"}
            class="h-[104px] max-sm:col-start-2 max-sm:row-span-3 max-sm:row-start-1 max-sm:h-[84px]"
            data={
              %{
                times: @series.times,
                bucket_ms: @series.bucket_ms,
                unit: "pct",
                series: [%{label: k.label, color: k.color, data: k.data}]
              }
            }
          />
        </div>
      </div>
      <p :if={!@empty? && @series.kept_days} class="mt-2 text-[13px] text-secondary" id="host-kept">
        Host metrics are kept for {@series.kept_days} day{if @series.kept_days != 1, do: "s"}, so
        these charts start there.
      </p>
    </section>
    """
  end

  defp colors, do: @colors

  defp history?(series),
    do: Enum.any?(HostMetrics.kinds(), fn kind -> Enum.any?(series[kind], &(&1 != nil)) end)

  defp resource_label(:cpu), do: "CPU"
  defp resource_label(:memory), do: "Memory"
  defp resource_label(:storage), do: "Storage"

  defp resource_icon(:cpu), do: "cpu.svg"
  defp resource_icon(:memory), do: "memory.svg"
  defp resource_icon(:storage), do: "drive.svg"

  defp resource_detail(%{figure: nil}), do: "Not reported"
  defp resource_detail(%{key: :cpu, figure: %{cores: n}}), do: "#{n} core#{if n != 1, do: "s"}"

  defp resource_detail(%{key: kind, figure: %{used: used, total: total}}),
    do: "#{HostMetrics.fmt_bytes(used, kind)} / #{HostMetrics.fmt_bytes(total, kind)}"

  @doc """
  CI performance: queue wait, time to runner and job runtime from `Summary.performance/4`, at
  the chosen percentile. `pct_path` turns `"p50"` or `"p95"` into the link that selects it.
  """
  attr :perf, :map, required: true
  attr :pct, :string, required: true
  attr :pct_path, :any, required: true

  def performance(assigns) do
    ~H"""
    <section id="performance">
      <.section_header class="mb-3.5">
        CI performance
        <span
          class="text-secondary"
          title="Runs are counted when they finish. Queue wait and time to runner start when the coordinator first saw the job, so they need a job: runners made ahead of jobs have neither."
        >
          <.icon name="hero-information-circle" class="size-[18px]" />
          <span class="sr-only">How these are measured</span>
        </span>
        <:aside>
          <span id="performance-count">{@perf.finished} finished runs</span>
          <div class="segmented" id="percentile">
            <.link :for={p <- ~w(p50 p95)} patch={@pct_path.(p)} aria-current={@pct == p && "true"}>
              {String.upcase(p)}
            </.link>
          </div>
        </:aside>
      </.section_header>
      <div class="grid gap-4 md:grid-cols-3">
        <div
          :for={{m, color} <- Enum.zip(@perf.metrics, colors())}
          class="panel px-[23px] pt-[19px] pb-4 max-sm:grid max-sm:grid-cols-[42%_minmax(0,1fr)] max-sm:items-center max-sm:gap-x-3 max-sm:p-4"
          id={"perf-#{m.key}"}
        >
          <h3>{m.label}</h3>
          <p class="mt-1 text-[13px] text-secondary">{m.about}</p>
          <p
            class="mt-[11px] mb-[13px] text-3xl leading-tight font-bold tracking-[-1.2px] max-sm:mt-2 max-sm:mb-0 max-sm:text-2xl"
            data-value
          >
            <.figure value={Summary.fmt_short(Map.fetch!(m.total, String.to_existing_atom(@pct)))} />
          </p>
          <.spark
            id={"perf-#{m.key}-chart"}
            group="timings"
            label={"#{m.label}, #{@pct} over time"}
            class="h-[104px] max-sm:col-start-2 max-sm:row-span-3 max-sm:row-start-1 max-sm:h-[84px]"
            data={
              %{
                times: @perf.starts,
                bucket_ms: @perf.bucket_ms,
                unit: "ms",
                series: [
                  %{label: m.label, color: color, data: Map.fetch!(m, String.to_existing_atom(@pct))}
                ]
              }
            }
          />
        </div>
      </div>
    </section>
    """
  end
end
