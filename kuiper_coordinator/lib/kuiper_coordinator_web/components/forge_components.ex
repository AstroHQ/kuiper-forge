defmodule KuiperCoordinatorWeb.ForgeComponents do
  @moduledoc """
  Pieces the admin pages share in the Kuiper Forge fleet design: page and section headings, the
  agent card with its slot tiles, capacity meters, runner rows and state text.
  Styled by `assets/css/forge.css`.
  """
  use Phoenix.Component
  use KuiperCoordinatorWeb, :verified_routes

  import KuiperCoordinatorWeb.CoreComponents, only: [icon: 1]

  alias KuiperCoordinator.Admin.{Dashboard, Fleet}
  alias Phoenix.LiveView.JS

  @doc """
  A page's title row. `back` is a `{label, path}` breadcrumb above it, with `crumb` naming this
  page after it. `live` adds the marker for pages that refresh by themselves.
  """
  attr :crumb, :string, default: nil
  attr :back, :any, default: nil
  attr :live, :boolean, default: false
  slot :inner_block, required: true
  slot :lead, doc: "artwork left of the title"
  slot :status, doc: "beside the title"
  slot :subtitle
  slot :actions

  def page_header(assigns) do
    ~H"""
    <header>
      <nav :if={@back} class="mb-[18px] flex items-center gap-3" aria-label="Breadcrumb">
        <.link navigate={elem(@back, 1)} class="text-secondary hover:text-white">
          {elem(@back, 0)}
        </.link>
        <span class="text-secondary/60" aria-hidden="true">/</span>
        <span class="truncate text-[#d6dae0]" aria-current="page">{@crumb}</span>
      </nav>
      <div class="flex flex-wrap items-center justify-between gap-x-6 gap-y-3">
        <div class="flex min-w-0 items-center gap-4">
          {render_slot(@lead)}
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-x-3.5 gap-y-1">
              <h1 class="[overflow-wrap:anywhere]">{render_slot(@inner_block)}</h1>
              <span :if={@live} class="state live">Live</span>
              {render_slot(@status)}
            </div>
            <p :if={@subtitle != []} class="mt-1 max-w-3xl [overflow-wrap:anywhere] text-secondary">
              {render_slot(@subtitle)}
            </p>
          </div>
        </div>
        <div :if={@actions != []} class="flex flex-wrap items-center gap-2.5">
          {render_slot(@actions)}
        </div>
      </div>
    </header>
    """
  end

  @doc "A section's heading above its panel: the title, a count beside it, and tools on the right."
  attr :count, :any, default: nil
  attr :count_id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true
  slot :aside

  def section_header(assigns) do
    ~H"""
    <div class={["flex flex-wrap items-center justify-between gap-x-4 gap-y-2.5", @class]} {@rest}>
      <h2 class="flex items-center gap-[9px] text-xl tracking-[-.65px]">
        {render_slot(@inner_block)}
        <span :if={@count} id={@count_id} class="badge font-normal tracking-normal">{@count}</span>
      </h2>
      <div
        :if={@aside != []}
        class="flex max-w-full min-w-0 flex-wrap items-center gap-2.5 text-secondary"
      >
        {render_slot(@aside)}
      </div>
    </div>
    """
  end

  @doc "A title row inside a panel."
  attr :count, :any, default: nil
  attr :count_id, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true
  slot :subtitle
  slot :aside

  def panel_header(assigns) do
    ~H"""
    <div class={["flex flex-wrap items-center justify-between gap-x-4 gap-y-2 px-[22px] py-4", @class]}>
      <div class="min-w-0">
        <h2 class="flex flex-wrap items-center gap-x-[9px]">
          {render_slot(@inner_block)}
          <span :if={@count} id={@count_id} class="badge font-normal tracking-normal">{@count}</span>
        </h2>
        <p :if={@subtitle != []} class="mt-1 text-secondary">{render_slot(@subtitle)}</p>
      </div>
      <div
        :if={@aside != []}
        class="flex max-w-full min-w-0 flex-wrap items-center gap-2.5 text-[13px] text-secondary"
      >
        {render_slot(@aside)}
      </div>
    </div>
    """
  end

  @doc "A guest's OS mark, or a plain VM mark when the OS isn't known."
  attr :os, :atom, required: true
  attr :class, :any, default: "size-[18px]"

  def os_icon(%{os: nil} = assigns) do
    ~H"""
    <.icon name="hero-cube" class={["shrink-0 text-[#c2c9d2]", @class]} />
    """
  end

  def os_icon(assigns) do
    ~H"""
    <img
      src={~p"/images/kuiper/#{"#{@os}.svg"}"}
      alt={Fleet.os_label(@os)}
      class={["shrink-0", @class]}
    />
    """
  end

  @doc "The agent's machine: one drawing per agent type, dimmed when it takes no work."
  attr :agent, :map, required: true
  attr :class, :any, default: "w-[52px]"

  def machine(assigns) do
    type =
      if assigns.agent.agent_type in ~w(tart proxmox libvirt),
        do: assigns.agent.agent_type,
        else: "proxmox"

    suffix = if Fleet.usable?(assigns.agent), do: "", else: "-paused"
    assigns = assign(assigns, file: "#{type}#{suffix}.svg")

    ~H"""
    <img src={~p"/images/kuiper/#{@file}"} alt="" class={["hardware shrink-0", @class]} />
    """
  end

  @doc "A dot and a word in the tone's color. With an `icon` the icon stands in for the dot."
  attr :tone, :atom, default: :success, values: [:success, :warning, :error, :info, :muted]
  attr :icon, :string, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def state(assigns) do
    ~H"""
    <span class="state" data-tone={@tone} {@rest}>
      <.icon :if={@icon} name={@icon} class="size-3.5" />{render_slot(@inner_block)}
    </span>
    """
  end

  @doc "Online, Paused, Offline or Revoked."
  attr :agent, :map, required: true
  attr :rest, :global

  def agent_state(assigns) do
    s = Fleet.state(assigns.agent)

    # an agent can be paused while it's away, and it stays paused when it's back
    also = if s == :offline and assigns.agent.unavailable_at, do: ", paused", else: ""
    assigns = assign(assigns, s: s, label: Fleet.state_label(s) <> also)

    ~H"""
    <.state tone={state_tone(@s)} icon={state_icon(@s)} {@rest}>{@label}</.state>
    """
  end

  defp state_tone(:online), do: :success
  defp state_tone(:paused), do: :warning
  defp state_tone(:offline), do: :error
  defp state_tone(:revoked), do: :muted

  defp state_icon(:paused), do: "hero-pause-micro"
  defp state_icon(:offline), do: "hero-exclamation-triangle-micro"
  defp state_icon(_), do: nil

  @doc """
  `Tart · arm64`: the agent's type, then its architecture, as the agent reported it or else as
  its labels name it. With `chip: true` the CPU model goes between them, when the agent told.
  """
  def agent_kind(agent, opts \\ []) do
    [
      Fleet.provider_label(agent.agent_type),
      if(opts[:chip], do: agent[:cpu_model]),
      agent[:arch] || Fleet.arch(agent.base_labels)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  @doc """
  An agent with one tile per VM slot. The name opens the agent, a taken tile opens its job
  (`job_path` turns a job key into where that is), and the menu sits apart from both.
  `layout` is `:card` or `:row`.
  """
  attr :agent, :map, required: true
  attr :runners, :list, required: true
  attr :job_path, :any, required: true
  attr :layout, :atom, default: :card
  slot :menu

  def agent_card(assigns) do
    a = assigns.agent

    assigns =
      assign(assigns,
        slots: Fleet.slots(a, assigns.runners),
        used: if(a.online?, do: Dashboard.capacity_used(a), else: a.active_vms),
        mac: Fleet.macos_limit(a),
        state: Fleet.state(a)
      )

    ~H"""
    <article
      id={"agent-#{@agent.agent_id}"}
      class={[
        "panel card-agent relative grid items-center",
        if(@layout == :card,
          do: "grid-cols-[1fr_auto] px-[18px] pt-[17px] pb-4",
          else:
            "grid-cols-[1fr_auto] gap-x-7 gap-y-3 px-[18px] py-3.5 lg:grid-cols-[minmax(210px,1fr)_110px_minmax(180px,1fr)_minmax(210px,.8fr)]"
        )
      ]}
      data-state={@state}
      data-usable={to_string(@state == :online)}
    >
      <.link
        navigate={~p"/admin/agents/#{@agent.agent_id}"}
        class="flex min-w-0 items-center gap-2.5 after:absolute after:inset-0 after:rounded-[13px]"
      >
        <.machine agent={@agent} class="-ml-[3px] w-[52px] max-xl:w-11" />
        <span class="min-w-0">
          <h3 class="truncate text-base leading-tight font-semibold" title={@agent.hostname}>
            {@agent.hostname}
          </h3>
          <span class="mt-[5px] block truncate text-[13px] text-secondary">{agent_kind(@agent)}</span>
        </span>
      </.link>
      <%!-- above the slot tiles, which the open menu hangs over --%>
      <div class={[
        "relative z-20 flex items-center gap-2 justify-self-end",
        @layout == :row && "lg:justify-self-start"
      ]}>
        <.agent_state agent={@agent} />
        {render_slot(@menu)}
      </div>
      <div class={[
        "relative z-10 col-span-full flex gap-1.5",
        if(@layout == :card, do: "mt-5", else: "lg:col-span-1")
      ]}>
        <%= for slot <- Enum.take(@slots, 24) do %>
          <.link
            :if={is_map(slot)}
            patch={slot_path(slot, @agent, @job_path)}
            phx-click={JS.push_focus()}
            class="slot"
            data-os={slot.os}
            title={slot_title(slot)}
            aria-label={slot_title(slot)}
          >
            <.os_icon os={slot.os} />
          </.link>
          <span
            :if={slot == :external}
            class="slot"
            title="A VM on this host that the coordinator didn't start"
          >
            <.os_icon os={nil} />
          </span>
          <span :if={is_nil(slot)} class="slot slot-free" aria-hidden="true"></span>
        <% end %>
      </div>
      <div class={[
        "col-span-full flex items-center justify-between gap-3 text-[13px] leading-[18px] text-secondary",
        if(@layout == :card, do: "mt-3", else: "lg:col-span-1")
      ]}>
        <span><b class="font-normal text-[#dce0e8]">{@used}</b> / {Dashboard.capacity_max(@agent)} VMs</span>
        <span :if={@mac && @state == :online} class="flex items-center gap-1">
          <.os_icon os={:macos} class="size-3.5" />
          <b class="font-normal text-[#dce0e8]">{@mac.used}</b> / {@mac.max} macOS
        </span>
        <span :if={@state == :paused}>Taking no new runners</span>
        <span :if={@state == :offline} class="text-error">Not connected</span>
        <span :if={@state == :revoked}>Certificate revoked</span>
      </div>
    </article>
    """
  end

  # a runner with no job (fixed capacity) has nothing to open but its agent's runner list
  defp slot_path(%{job_key: key}, _agent, job_path) when is_binary(key), do: job_path.(key)
  defp slot_path(_runner, agent, _job_path), do: ~p"/admin/agents/#{agent.agent_id}/runners"

  defp slot_title(r) do
    [Fleet.os_label(r.os), runner_title(r)] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  @doc "`repo / job`, the pool for a runner with no job yet, else the runner's name."
  def runner_title(r) do
    cond do
      r.repository && r.job_name -> "#{short_repo(r.repository)} / #{r.job_name}"
      r.repository -> short_repo(r.repository)
      r.job_name -> r.job_name
      r[:pool] -> "pool #{r.pool}"
      true -> r[:runner_name]
    end
  end

  @doc "The repository without its owner."
  def short_repo(nil), do: nil
  def short_repo(repo), do: repo |> String.split("/") |> List.last()

  @doc "`repo / job` as the tables show it: the repository bold, the job after a slash."
  attr :repository, :string, default: nil
  attr :job, :string, default: nil
  attr :fallback, :string, default: nil

  def job_title(assigns) do
    ~H"""
    <span class="min-w-0 truncate" title={@repository}>
      <b :if={@repository} class="font-semibold text-[#e1e4eb]">{short_repo(@repository)}</b>
      <span :if={@repository && @job} class="mx-1 text-secondary">/</span>
      <span :if={@job} class={[is_nil(@repository) && "font-semibold text-[#e1e4eb]"]}>{@job}</span>
      <span :if={is_nil(@repository) and is_nil(@job)} class="text-secondary">{@fallback || "—"}</span>
    </span>
    """
  end

  @doc "One fleet capacity line: the label, used of total, and a pip per slot."
  attr :label, :string, required: true
  attr :used, :integer, required: true
  attr :total, :integer, required: true
  attr :kind, :string, default: "all", values: ~w(all macos)
  attr :id, :string, default: nil

  def capacity_meter(assigns) do
    ~H"""
    <div class="text-sm" id={@id}>
      <div class="flex h-8 items-center justify-between gap-2">
        <span class="flex items-center gap-2">
          <.os_icon os={if @kind == "macos", do: :macos} />
          {@label}
          <span :if={@total > 0 and @used >= @total} class="badge badge-warning ml-[3px]">At limit</span>
        </span>
        <span class="text-[15px] text-secondary [word-spacing:2px]">
          <strong class="text-xl tracking-[-.7px] text-base-content">{@used}</strong> / {@total}
        </span>
      </div>
      <%!-- past this many slots the pips are too thin to count, so it's one bar --%>
      <div :if={@total in 1..64} class="pips mt-3" data-kind={@kind} aria-hidden="true">
        <b :for={i <- 1..@total} data-on={i <= @used}></b>
      </div>
      <div :if={@total > 64} class="pips mt-3" data-kind={@kind} aria-hidden="true">
        <b data-on style={"flex: #{@used}"}></b>
        <b style={"flex: #{@total - @used}"}></b>
      </div>
      <div :if={@total == 0} class="pips mt-3" aria-hidden="true"><b></b></div>
    </div>
    """
  end

  @doc "An active runner: its guest and job, the image, where it is in its life and for how long."
  attr :runner, :map, required: true
  attr :path, :string, default: nil, doc: "where the row opens, a plain row without one"
  attr :show_agent, :boolean, default: false

  def runner_row(assigns) do
    assigns = assign(assigns, :phase, phase_view(assigns.runner.phase))

    ~H"""
    <.link
      :if={@path}
      patch={@path}
      phx-click={JS.push_focus()}
      id={"runner-#{@runner.runner_name}"}
      class="runner-row grid grid-cols-[1fr_auto] items-center gap-x-3.5 gap-y-1 px-[21px] py-[15px] hover:bg-white/[0.03] md:grid-cols-[2fr_1.2fr_.8fr_.5fr]"
    >
      <.runner_cells runner={@runner} phase={@phase} show_agent={@show_agent} />
    </.link>
    <div
      :if={!@path}
      id={"runner-#{@runner.runner_name}"}
      class="runner-row grid grid-cols-[1fr_auto] items-center gap-x-3.5 gap-y-1 px-[21px] py-[15px] md:grid-cols-[2fr_1.2fr_.8fr_.5fr]"
    >
      <.runner_cells runner={@runner} phase={@phase} show_agent={@show_agent} />
    </div>
    """
  end

  attr :runner, :map, required: true
  attr :phase, :any, required: true
  attr :show_agent, :boolean, required: true

  defp runner_cells(assigns) do
    ~H"""
    <span class="flex min-w-0 items-center gap-[9px]">
      <.os_icon os={@runner.os} class="size-5" />
      <span class="min-w-0">
        <b class="block truncate font-semibold">{runner_title(@runner)}</b>
        <code class="block truncate text-secondary">{@runner.runner_name}</code>
      </span>
    </span>
    <span class="min-w-0 truncate text-secondary max-md:hidden">
      <span :if={@show_agent}>{@runner.hostname}</span>
      <span :if={@show_agent && @runner.image}> · </span>
      {@runner.image}
    </span>
    <.state tone={elem(@phase, 0)} class="max-md:justify-self-end">{elem(@phase, 1)}</.state>
    <code class="justify-self-end max-md:col-start-2 max-md:row-start-1">{@runner.elapsed}</code>
    """
  end

  defp phase_view(:running_job), do: {:success, "Running"}
  defp phase_view(:waiting_for_job), do: {:info, "Waiting for job"}
  defp phase_view(:starting), do: {:info, "Starting"}
  defp phase_view(:requested), do: {:warning, "Requested"}
  defp phase_view(:idle), do: {:muted, "Idle"}
  defp phase_view(_), do: {:muted, "Active"}

  @doc "An agent's base labels, then one `+` row for what each label set adds to them."
  attr :base, :list, required: true
  attr :mappings, :list, default: []

  def label_groups(assigns) do
    ~H"""
    <div class="flex flex-wrap gap-1">
      <code :for={l <- @base} class="badge">{l}</code>
    </div>
    <div :for={m <- @mappings} class="mt-1 flex flex-wrap items-center gap-1">
      <span class="w-3 text-center text-secondary" aria-hidden="true">+</span>
      <code :for={l <- m} class="badge">{l}</code>
    </div>
    """
  end

  @doc "A select that's part of a filter form. `options` are `{value, label}`."
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :options, :list, required: true
  attr :label, :string, required: true, doc: "for screen readers, the select has no visible label"
  attr :class, :any, default: nil

  def pick(assigns) do
    ~H"""
    <select name={@name} class={["select w-auto", @class]} aria-label={@label}>
      <option :for={{value, label} <- @options} value={value} selected={value == @value}>
        {label}
      </option>
    </select>
    """
  end

  @doc "A menu behind a `...` button. It stays open across the page's refreshes."
  attr :id, :string, required: true
  attr :label, :string, default: "More actions"
  attr :class, :any, default: nil
  attr :button_class, :any, default: "btn btn-square btn-sm btn-ghost"
  slot :inner_block, required: true

  def more_menu(assigns) do
    ~H"""
    <details
      id={@id}
      class={["dropdown dropdown-end", @class]}
      phx-mounted={JS.ignore_attributes(["open"])}
      phx-click-away={JS.remove_attribute("open")}
    >
      <summary class={@button_class} aria-label={@label}>
        <.icon name="hero-ellipsis-horizontal" class="size-5" />
      </summary>
      <div class="menu-pop dropdown-content">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  @doc "Links to the newer release when the agent is behind it (#75)."
  attr :agent, :map, required: true

  def update_badge(assigns) do
    ~H"""
    <a
      class="update-badge badge badge-warning whitespace-nowrap hover:brightness-125"
      href={@agent.update.url}
      target="_blank"
      rel="noopener"
      title={"kuiper-#{@agent.agent_type}-agent #{@agent.update.latest} is out#{released(@agent.update.published_at)}; this agent runs #{@agent.version}"}
    >
      {@agent.update.latest} available
    </a>
    """
  end

  defp released(nil), do: ""
  defp released(at), do: " (released #{Calendar.strftime(at, "%Y-%m-%d")})"

  @doc "A small tinted tag, for states and kinds."
  attr :tone, :string, default: "neutral", values: ~w(neutral success warning error info violet)
  attr :rest, :global
  slot :inner_block, required: true

  def pill(assigns) do
    ~H"""
    <span
      class={[
        "badge whitespace-nowrap",
        @tone == "success" && "badge-success",
        @tone == "warning" && "badge-warning",
        @tone == "error" && "badge-error",
        @tone == "info" && "badge-info",
        @tone == "violet" && "!bg-[#c792ea]/15 !text-[#d7b0f5]"
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  @doc "Errors and Agent logs, the two pages under Diagnostics in the nav."
  attr :active, :atom, required: true, values: [:errors, :logs]
  attr :failures, :integer, default: 0, doc: "failures in the last 24 hours"

  def diagnostics_tabs(assigns) do
    ~H"""
    <nav
      class="-mt-1 flex gap-[30px] border-b border-base-300 max-sm:gap-5"
      id="diagnostics-tabs"
      aria-label="Diagnostics sections"
    >
      <.link
        :for={
          {key, label, path} <- [
            {:errors, "Errors", ~p"/admin/errors"},
            {:logs, "Agent logs", ~p"/admin/logs"}
          ]
        }
        navigate={path}
        id={"diagnostics-tab-#{key}"}
        class="tabline h-[42px]"
        aria-current={@active == key && "page"}
      >
        {label}
        <span
          :if={key == :errors and @failures > 0}
          class="badge badge-warning"
          id="diagnostics-errors-count"
          title="in the last 24 hours"
        >
          {@failures}
        </span>
      </.link>
    </nav>
    """
  end

  @doc "A failure's kind as a tag, one tone per kind."
  attr :kind, :string, required: true

  def failure_pill(assigns) do
    ~H"""
    <.pill tone={failure_tone(@kind)}>{KuiperCoordinator.AgentFailures.label(@kind)}</.pill>
    """
  end

  def failure_tone("runner_failed"), do: "error"
  def failure_tone("runner_lost"), do: "warning"
  def failure_tone("command_failed"), do: "violet"
  def failure_tone("command_rejected"), do: "info"
  def failure_tone(_), do: "neutral"

  @doc "A message for a panel with nothing in it."
  attr :icon, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  def empty(assigns) do
    ~H"""
    <p
      class={["flex items-center justify-center gap-2.5 px-4 py-[42px] text-secondary", @class]}
      {@rest}
    >
      <.icon :if={@icon} name={@icon} class="size-4 shrink-0" />
      <span>{render_slot(@inner_block)}</span>
    </p>
    """
  end
end
