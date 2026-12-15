defmodule KuiperCoordinatorWeb.MetricsComponents do
  @moduledoc """
  The metrics page's tables and tiles over `RunHistory.Summary` groups, and the agent page's
  7-day card (#67).
  """
  use KuiperCoordinatorWeb, :html

  alias KuiperCoordinator.Admin.Fleet
  alias KuiperCoordinator.RunHistory
  alias KuiperCoordinator.RunHistory.Summary

  @week_ms 7 * 86_400_000

  @doc "The agent page's card: its runners over the last week, nil when it ran none."
  def agent_performance(agent_id) do
    since = System.system_time(:millisecond) - @week_ms

    since
    |> RunHistory.runs_since()
    |> Enum.filter(&(&1.agent_id == agent_id))
    |> Summary.by_agent()
    |> List.first()
  end

  @doc "ok >= 95%, warn >= 80%, else bad; idle before anything finished."
  def success_status(nil), do: :idle
  def success_status(p) when p >= 95.0, do: :ok
  def success_status(p) when p >= 80.0, do: :warn
  def success_status(_), do: :bad

  def pct(nil), do: "-"
  def pct(p), do: :erlang.float_to_binary(p * 1.0, decimals: 1) <> "%"

  def failed_phases(g), do: Enum.map_join(g.failed_phases, ", ", fn {p, n} -> "#{p} #{n}" end)

  defp status_dot(:ok), do: "bg-success"
  defp status_dot(:warn), do: "bg-warning"
  defp status_dot(:bad), do: "bg-error"
  defp status_dot(:idle), do: "bg-[#4e545e]"

  defp status_text(:warn), do: "text-warning"
  defp status_text(:bad), do: "text-error"
  defp status_text(_), do: nil

  defp step_title("create"), do: "clone the VM"
  defp step_title("boot"), do: "start the VM until SSH answers"

  defp step_title("install"),
    do: "get the runner onto the VM, skipped when the image already has it"

  defp step_title("setup"),
    do: "the rest of getting the runner ready: SSH, clock sync, runner config"

  defp step_title("job"), do: "the runner's run"
  defp step_title("destroy"), do: "stop and delete the VM"
  defp step_title(_), do: "reported by newer agents"

  @doc "How an install source reads on the page, and its tooltip."
  def install_source_view("hit"), do: {"Cache hit", "uploaded from the agent's copy"}

  def install_source_view("filled"),
    do: {"Filled cache", "uploaded from the agent's copy, after waiting for it to download"}

  def install_source_view("fell_back"),
    do:
      {"Fell back", "the cache didn't work out so the VM downloaded it, the agent's log says why"}

  def install_source_view("vm"), do: {"VM download", "the agent's cache is turned off"}

  def install_source_view("not_recorded"),
    do: {"Not recorded", "from before agents reported this, or an older agent"}

  def install_source_view("image"), do: {"In image", "the image already has the runner"}
  def install_source_view(other), do: {other, "reported by newer agents"}

  ## components

  attr :status, :atom, required: true
  attr :value, :string, required: true

  def success_badge(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1.5 whitespace-nowrap">
      <span class={["size-1.5 rounded-full", status_dot(@status)]} aria-hidden="true"></span>
      {@value}
    </span>
    """
  end

  attr :s, :map, required: true

  def stat(assigns) do
    ~H"""
    <span :if={@s.count == 0} class="text-secondary">-</span>
    <span :if={@s.count > 0}>
      <code>{Summary.fmt_ms(@s.p50)}</code>
      <div class="text-xs text-secondary" title={"p95, from #{@s.count} runs"}>
        p95 {Summary.fmt_ms(@s.p95)}
      </div>
    </span>
    """
  end

  attr :s, :map, required: true

  defp step_cell(assigns) do
    assigns = assign(assigns, skipped: Summary.skipped_pct(assigns.s))

    ~H"""
    <span :if={@s.ran.count == 0 and is_nil(@skipped)} class="text-secondary">-</span>
    <span :if={@s.ran.count > 0 or @skipped}>
      <.stat s={@s.ran} />
      <div :if={@skipped} class="text-xs text-secondary" title="runs that didn't need this step">
        {round(@skipped)}% skipped
      </div>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :groups, :list, required: true
  attr :steps, :list, default: []
  attr :first, :string, required: true
  attr :link, :boolean, default: false
  attr :compact, :boolean, default: false, doc: "leaves out the ack and step columns"

  def group_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table class={["table", !@compact && "min-w-[980px]"]} id={@id}>
        <thead>
          <tr>
            <th>{@first}</th>
            <th>Runs</th>
            <th title="completed / (completed + failed, lost or no answer). Rejections and our own teardowns don't count">
              Success
            </th>
            <th>Failures</th>
            <th title="CreateRunner sent until the runner is up, by the coordinator's clock">
              To runner up
            </th>
            <th :if={!@compact} title="agent answered the CreateRunner">Ack</th>
            <th :for={s <- @steps} :if={!@compact} title={step_title(s)} class="capitalize">{s}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={g <- @groups}>
            <td>
              <.link
                :if={@link}
                navigate={~p"/admin/agents/#{g.key}"}
                class="font-semibold hover:text-primary"
              >
                {if g.label == "", do: g.key, else: g.label}
              </.link>
              <code :if={!@link} class="break-all">{g.label}</code>
              <div :if={g.detail != ""} class="text-xs text-secondary">
                {Fleet.provider_label(g.detail)}
              </div>
            </td>
            <td class="whitespace-nowrap">
              <code>{g.runs}</code>
              <div :if={g.running > 0} class="text-xs text-secondary">{g.running} running</div>
              <div :if={g.rejected > 0} class="text-xs text-secondary" title="agent was full">
                {g.rejected} rejected
              </div>
              <div
                :if={g.stopped > 0}
                class="text-xs text-secondary"
                title="idled, drained or pool runners we destroyed"
              >
                {g.stopped} stopped
              </div>
            </td>
            <td>
              <.success_badge status={success_status(g.success_pct)} value={pct(g.success_pct)} />
            </td>
            <td>
              <code>{g.failures}</code>
              <div :if={g.failed_phases != []} class="text-xs text-secondary">{failed_phases(g)}</div>
            </td>
            <td class="whitespace-nowrap"><.stat s={g.provision} /></td>
            <td :if={!@compact} class="whitespace-nowrap"><.stat s={g.ack} /></td>
            <td :for={s <- @steps} :if={!@compact} class="whitespace-nowrap">
              <.step_cell s={Summary.step(g, s)} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true
  slot :sub

  @doc "One number in a box: what it is, the value, and a line under it."
  def tile(assigns) do
    ~H"""
    <div class={["well px-4 py-3", @class]} id={@id} {@rest}>
      <div class="text-xs text-secondary">{@label}</div>
      <div class="mt-0.5 text-2xl font-bold tracking-[-.8px]">
        {render_slot(@inner_block)}
      </div>
      <div :if={@sub != []} class="mt-0.5 text-xs text-secondary">{render_slot(@sub)}</div>
    </div>
    """
  end

  attr :s, :map, required: true

  defp p50(assigns) do
    ~H"""
    {if @s.count > 0, do: Summary.fmt_ms(@s.p50), else: "-"}
    """
  end

  defp p95(%{count: 0}), do: "no samples"
  defp p95(s), do: "p95 #{Summary.fmt_ms(s.p95)}"

  attr :g, :any,
    required: true,
    doc: "the agent's week from `agent_performance/1`, nil when it ran nothing"

  @doc "The agent page's Last 7 days card."
  def performance_card(%{g: nil} = assigns) do
    ~H"""
    <section class="panel" id="week">
      <.panel_header>Last 7 days</.panel_header>
      <.empty id="week-empty">No runners on this agent in the last 7 days.</.empty>
    </section>
    """
  end

  def performance_card(assigns) do
    assigns =
      assign(assigns,
        install: Summary.step(assigns.g, "install"),
        boot: Summary.step(assigns.g, "boot"),
        job: Summary.step(assigns.g, "job"),
        status: success_status(assigns.g.success_pct)
      )

    ~H"""
    <section class="panel" id="week">
      <.panel_header>
        Last 7 days
        <:aside>
          p50, p95 below
          <.link navigate={~p"/admin/metrics"} class="text-info hover:underline">
            all agents
          </.link>
        </:aside>
      </.panel_header>
      <div class="grid grid-cols-2 gap-2.5 px-[22px] pb-5 sm:grid-cols-3">
        <.tile label="Runners">
          {@g.runs}
          <:sub>7 days</:sub>
        </.tile>
        <.tile label="Success">
          <span class={status_text(@status)} data-status={@status}>{pct(@g.success_pct)}</span>
          <:sub>
            {@g.failures} failed{if @g.failed_phases != [], do: ": " <> failed_phases(@g)}
          </:sub>
        </.tile>
        <.tile label="Time to runner">
          <.p50 s={@g.provision} />
          <:sub>{p95(@g.provision)}</:sub>
        </.tile>
        <.tile label="Boot">
          <.p50 s={@boot.ran} />
          <:sub>{p95(@boot.ran)}</:sub>
        </.tile>
        <.tile label="Runner install">
          <.p50 s={@install.ran} />
          <:sub>
            {p95(@install.ran)}<span :if={Summary.skipped_pct(@install)}>, {round(
              Summary.skipped_pct(@install)
            )}% skipped, already in the image</span>
          </:sub>
        </.tile>
        <.tile label="Job">
          <.p50 s={@job.ran} />
          <:sub>{p95(@job.ran)}</:sub>
        </.tile>
      </div>
    </section>
    """
  end

  def source_tone("hit"), do: "success"
  def source_tone("filled"), do: "info"
  def source_tone("fell_back"), do: "warning"
  def source_tone(_), do: "neutral"

  # a wait part's p50 as a share of the whole wait's p50, for its bar
  def share(_part, %{p50: total}) when total in [nil, 0], do: 0
  def share(%{p50: nil}, _total), do: 0
  def share(%{p50: part}, %{p50: total}), do: min(round(part * 100 / total), 100)
end
