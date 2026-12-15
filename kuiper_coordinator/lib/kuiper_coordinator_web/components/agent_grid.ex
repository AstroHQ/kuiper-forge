defmodule KuiperCoordinatorWeb.AgentGrid do
  @moduledoc """
  The agents as cards or list rows with their filters, shared by the overview and the Agents
  page. The filters are a form the page handles with a `filter` event and keeps in its URL.
  """
  use KuiperCoordinatorWeb, :html

  alias KuiperCoordinator.Admin.Fleet
  alias KuiperCoordinatorWeb.{AgentChrome, JobDrawer}

  @states ~w(online paused offline revoked)

  @doc "The filter values from the URL: `q`, `provider`, `state` and `view`, unknown ones dropped."
  def parse(params) do
    %{
      q: text(params["q"]),
      provider: text(params["provider"]),
      state: if(params["state"] in @states, do: params["state"], else: ""),
      view: if(params["view"] == "list", do: "list", else: "cards")
    }
  end

  defp text(v) when is_binary(v), do: String.trim(v)
  defp text(_), do: ""

  @doc "The filters as query params, defaults left out so the plain URL is the default page."
  def query(filters) do
    Enum.reject(
      [q: filters.q, provider: filters.provider, state: filters.state, view: filters.view],
      fn {key, v} -> v == "" or (key == :view and v == "cards") end
    )
  end

  @doc "The agents the filters keep. `q` looks in the host, id, type, version and labels."
  def filter(agents, filters) do
    q = String.downcase(filters.q)

    Enum.filter(agents, fn a ->
      text =
        [a.hostname, a.agent_id, a.agent_type, a.version, a.base_labels, a.mapping_labels]
        |> List.flatten()
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> String.downcase()

      (filters.provider == "" or a.agent_type == filters.provider) and
        (filters.state == "" or to_string(Fleet.state(a)) == filters.state) and
        String.contains?(text, q)
    end)
  end

  @doc "The agents that can take work first, revoked ones last."
  def sorted(agents) do
    order = %{online: 0, paused: 1, offline: 2, revoked: 3}
    Enum.sort_by(agents, &{Map.fetch!(order, Fleet.state(&1)), &1.hostname})
  end

  @doc "The agent types present, for the provider select."
  def providers(agents), do: agents |> Enum.map(& &1.agent_type) |> Enum.uniq() |> Enum.sort()

  attr :filters, :map, required: true
  attr :providers, :list, required: true
  attr :states, :list, default: ~w(online paused offline)
  attr :search, :boolean, default: false
  attr :view_path, :any, required: true, doc: "turns `cards` or `list` into the link for it"

  def agent_filters(assigns) do
    ~H"""
    <form
      id="agent-filter"
      phx-change="filter"
      phx-submit="filter"
      class="flex max-w-full min-w-0 flex-wrap items-center gap-2.5"
    >
      <label :if={@search} class="input w-56 max-w-full max-sm:w-full">
        <.icon name="hero-magnifying-glass" class="size-4 text-secondary" />
        <input
          name="q"
          value={@filters.q}
          type="search"
          aria-label="Search agents"
          placeholder="Find agent"
          phx-debounce="150"
        />
      </label>
      <.pick
        name="provider"
        value={@filters.provider}
        label="Provider"
        options={[{"", "All providers"} | Enum.map(@providers, &{&1, Fleet.provider_label(&1)})]}
      />
      <.pick
        name="state"
        value={@filters.state}
        label="State"
        options={[{"", "All states"} | Enum.map(@states, &{&1, String.capitalize(&1)})]}
      />
      <div class="segmented" id="agent-view" role="group" aria-label="Layout">
        <.link
          :for={
            {view, icon, label} <- [
              {"cards", "hero-squares-2x2", "Cards"},
              {"list", "hero-bars-3", "List"}
            ]
          }
          patch={@view_path.(view)}
          aria-current={@filters.view == view && "true"}
          title={label}
          class="!px-0"
        >
          <.icon name={icon} class="size-4" /><span class="sr-only">{label}</span>
        </.link>
      </div>
    </form>
    """
  end

  attr :agents, :list, required: true
  attr :runners, :list, required: true
  attr :view, :string, required: true
  attr :job_path, :any, required: true
  attr :empty, :string, default: "No agents match these filters."

  def agent_grid(assigns) do
    ~H"""
    <div
      id="agents"
      data-view={@view}
      class={[
        "grid gap-[13px]",
        @view == "cards" &&
          "min-[651px]:grid-cols-2 min-[1001px]:grid-cols-3 min-[1200px]:grid-cols-4"
      ]}
    >
      <.agent_card
        :for={a <- @agents}
        agent={a}
        runners={@runners}
        job_path={@job_path}
        layout={if @view == "list", do: :row, else: :card}
      >
        <:menu>
          <.more_menu id={"agent-menu-#{a.agent_id}"} label={"Actions for #{a.hostname}"}>
            <.link navigate={~p"/admin/agents/#{a.agent_id}"}>
              <.icon name="hero-arrow-top-right-on-square" class="size-4" /> Open agent
            </.link>
            <.link navigate={~p"/admin/agents/#{a.agent_id}/logs"}>
              <.icon name="hero-command-line" class="size-4" /> View logs
            </.link>
            <AgentChrome.pause_button agent={a} class={nil} />
            <a
              :if={a.update}
              class="update-badge text-warning"
              href={a.update.url}
              target="_blank"
              rel="noopener"
              title={"This agent runs #{a.version}"}
            >
              <.icon name="hero-arrow-up-circle" class="size-4" /> {a.update.latest} available
            </a>
          </.more_menu>
        </:menu>
      </.agent_card>
      <div :if={@agents == []} class="panel col-span-full" id="agents-empty">
        <.empty icon="hero-server-stack">{@empty}</.empty>
      </div>
    </div>
    """
  end

  attr :jobs, :list, required: true, doc: "the dashboard's pending job views"
  attr :hosts, :map, required: true
  attr :job_path, :any, required: true

  @doc "The queue as rows: the job, its guest, why it waits and for how long."
  def queue_rows(assigns) do
    ~H"""
    <div class="panel rows" id="pending-jobs">
      <div class="rows-head grid-cols-[1fr_auto] md:grid-cols-[2fr_1fr_1.6fr_.6fr]">
        <span>Repository / Job</span>
        <span class="max-md:hidden">Guest</span>
        <span class="max-md:hidden">Queue reason</span>
        <span class="justify-self-end">Wait time</span>
      </div>
      <.link
        :for={j <- @jobs}
        id={"job-#{j.job_key}"}
        patch={@job_path.(j.job_key)}
        phx-click={JobDrawer.remember()}
        class="grid-cols-[1fr_auto] gap-y-1 md:grid-cols-[2fr_1fr_1.6fr_.6fr]"
      >
        <.job_title repository={j.repository} job={j.job_name} fallback={j.workflow_name} />
        <span class="flex items-center gap-2 text-secondary max-md:hidden">
          <.os_icon os={j.os} /> {Fleet.guest(j.labels) || Enum.join(j.labels, ", ")}
        </span>
        <span class="max-md:col-span-full max-md:row-start-2" data-reason>
          <.state tone={elem(Fleet.queue_reason(j, @hosts), 0)}>
            {elem(Fleet.queue_reason(j, @hosts), 1)}
          </.state>
          <span :if={j.retry_count > 0} class="ml-2 text-[13px] text-secondary">
            retry {j.retry_count}
          </span>
        </span>
        <code class="justify-self-end text-warning">{j.waiting}</code>
      </.link>
      <.empty :if={@jobs == []} id="pending-empty" icon="hero-check-circle">No jobs waiting.</.empty>
    </div>
    """
  end
end
