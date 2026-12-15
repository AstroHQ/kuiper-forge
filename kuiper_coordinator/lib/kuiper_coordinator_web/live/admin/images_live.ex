defmodule KuiperCoordinatorWeb.Admin.ImagesLive do
  @moduledoc """
  The fleet's VM images: what the connected agents report (#47), one row per image name, with
  the agents that have it and whether they hold the same revision. Update opens a dialog to pick
  the agents; each one gets its own update command, and its result is shown when it arrives.
  The open dialog is in the URL.
  """
  use KuiperCoordinatorWeb, :live_view

  alias Cirunner.Agent.{AgentStatus, CommandResult}
  alias KuiperCoordinator.{AgentFailures, AgentRegistry, Agents, ImageUpdates}
  alias KuiperCoordinator.Admin.Fleet
  alias KuiperCoordinatorWeb.AgentImages

  @refresh_ms 5_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(KuiperCoordinator.PubSub, AgentRegistry.topic())
      :timer.send_interval(@refresh_ms, :refresh)
    end

    {:ok, assign(socket, page_title: "VM images", checks: MapSet.new(), picked: nil)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = socket |> assign(updating: presence(params["update"])) |> load()
    {:noreply, assign(socket, picked: eligible(target(socket.assigns)))}
  end

  defp presence(v) when is_binary(v) and v != "", do: v
  defp presence(_), do: nil

  defp load(socket) do
    hosts = Map.new(Agents.list_agents(), &{&1.agent_id, &1})

    connected =
      for %{agent_id: id, status: %AgentStatus{} = s} <- AgentRegistry.list(),
          agent = hosts[id],
          agent && is_nil(agent.revoked_at),
          do: {id, agent, s}

    installs =
      for {id, agent, s} <- connected, image <- s.images do
        %{
          agent_id: id,
          hostname: agent.hostname,
          image: image,
          supported?: s.supports_image_updates,
          checks?: s.supports_image_checks
        }
      end

    assign(socket,
      catalog: catalog(installs),

      # counted before their images: an agent that reports none is still connected
      connected: connected |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length(),
      failures_24h: AgentFailures.count_last_day()
    )
  end

  @doc "The installs grouped into one entry per image name, by name."
  def catalog(installs) do
    installs
    |> Enum.group_by(& &1.image.name)
    |> Enum.map(fn {name, installs} ->
      digests =
        installs |> Enum.map(& &1.image.current_digest) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

      %{
        name: name,
        os: Fleet.guest_os([], name),
        sources:
          installs |> Enum.map(& &1.image.source) |> Enum.reject(&(&1 == "")) |> Enum.uniq(),
        digests: digests,
        installs: Enum.sort_by(installs, & &1.hostname),
        stale: Enum.count(installs, &(&1.image.source != "" and &1.image.update_available)),
        checked?: checked?(for(i <- installs, i.image.source != "", do: i.image))
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  # one host's check says nothing about another host's copy
  defp checked?([]), do: false
  defp checked?(images), do: Enum.all?(images, &(&1.checked_at > 0 and &1.check_error == ""))

  defp target(%{updating: nil}), do: nil
  defp target(%{updating: name, catalog: catalog}), do: Enum.find(catalog, &(&1.name == name))

  # why an install can't take an update now, nil when it can
  defp blocked(%{image: %{source: ""}}), do: "no source to pull from"
  defp blocked(%{supported?: false}), do: "agent can't update images"
  defp blocked(%{image: %{updating: true}}), do: "already updating"
  defp blocked(_install), do: nil

  defp eligible(nil), do: MapSet.new()

  defp eligible(image),
    do: for(i <- image.installs, is_nil(blocked(i)), into: MapSet.new(), do: i.agent_id)

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}
  def handle_info({:agent_status, _, _}, socket), do: {:noreply, socket}

  def handle_info(
        {:agent_event, id, {:result, %CommandResult{result: {:update_images, r}} = result}},
        socket
      ) do
    host = hostname(socket, id)

    {kind, msg} =
      if MapSet.member?(socket.assigns.checks, result.command_id),
        do: AgentImages.check_flash(result, r),
        else: AgentImages.update_flash(result, r)

    {:noreply,
     socket
     |> update(:checks, &MapSet.delete(&1, result.command_id))
     |> put_flash(kind, "#{host}: #{msg}")
     |> load()}
  end

  def handle_info({:agent_event, _id, {:image_check_sent, command_id}}, socket),
    do: {:noreply, update(socket, :checks, &MapSet.put(&1, command_id))}

  def handle_info({:agent_event, _, _}, socket), do: {:noreply, socket}
  def handle_info(_agent_change, socket), do: {:noreply, load(socket)}

  defp hostname(socket, agent_id) do
    socket.assigns.catalog
    |> Enum.flat_map(& &1.installs)
    |> Enum.find_value(agent_id, &(&1.agent_id == agent_id && &1.hostname))
  end

  @impl true
  def handle_event("pick", params, socket) do
    allowed = eligible(target(socket.assigns))
    picked = params |> Map.get("agents", []) |> MapSet.new() |> MapSet.intersection(allowed)
    {:noreply, assign(socket, picked: picked)}
  end

  def handle_event("update", _params, socket) do
    image = target(socket.assigns)
    picked = MapSet.intersection(socket.assigns.picked, eligible(image))

    if image == nil or MapSet.size(picked) == 0 do
      {:noreply, socket}
    else
      results =
        for i <- image.installs, i.agent_id in picked do
          {i.hostname, ImageUpdates.send_update(i.agent_id, [image.name])}
        end

      {:noreply,
       socket
       |> put_flash(sent_kind(results), sent_text(image.name, results))
       |> push_patch(to: ~p"/admin/images")}
    end
  end

  def handle_event("check_all", _params, socket) do
    agents =
      socket.assigns.catalog
      |> Enum.flat_map(& &1.installs)
      |> Enum.filter(&(&1.checks? and &1.image.source != ""))
      |> Enum.uniq_by(& &1.agent_id)

    results = for a <- agents, do: {a.hostname, ImageUpdates.send_check(a.agent_id)}
    sent = for {_, {:ok, id}} <- results, do: id
    failed = for {host, {:error, reason}} <- results, do: "#{host}: #{refusal(reason)}"

    socket =
      update(socket, :checks, &Enum.reduce(sent, &1, fn id, set -> MapSet.put(set, id) end))

    socket =
      cond do
        agents == [] ->
          put_flash(socket, :error, "No connected agent can check its images")

        failed == [] ->
          put_flash(socket, :info, "Image check sent to #{count(sent, "agent")}")

        true ->
          put_flash(
            socket,
            :error,
            "Image check sent to #{count(sent, "agent")}. Not sent to #{Enum.join(failed, "; ")}"
          )
      end

    {:noreply, load(socket)}
  end

  defp refusal(:busy), do: "already updating its images"
  defp refusal(reason), do: AgentImages.reason(reason)

  defp count(list, word), do: "#{length(list)} #{word}#{if length(list) != 1, do: "s"}"

  defp sent_kind(results),
    do: if(Enum.all?(results, &(elem(&1, 1) == :ok)), do: :info, else: :error)

  # what was sent and what wasn't, by agent: a refused command is never shown as sent
  defp sent_text(name, results) do
    sent = for {host, :ok} <- results, do: host
    failed = for {host, {:error, reason}} <- results, do: "#{host}: #{refusal(reason)}"

    [
      sent != [] && "Update of #{name} sent to #{Enum.join(sent, ", ")}.",
      failed != [] && "Not sent to #{Enum.join(failed, "; ")}."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp install_tone(%{image: i}) do
    cond do
      i.updating -> "info"
      i.last_error != "" or i.check_error != "" -> "error"
      i.source != "" and i.update_available -> "warning"
      true -> "neutral"
    end
  end

  defp install_title(%{image: i} = install) do
    cond do
      i.updating -> "#{install.hostname}: updating"
      i.last_error != "" -> "#{install.hostname}: update failed, #{i.last_error}"
      i.check_error != "" -> "#{install.hostname}: check failed, #{i.check_error}"
      i.source != "" and i.update_available -> "#{install.hostname}: update available"
      true -> "#{install.hostname}: #{AgentImages.short_digest(i.current_digest)}"
    end
  end

  @cols "grid-cols-[minmax(0,1fr)_auto] md:grid-cols-[minmax(0,2fr)_minmax(0,1.4fr)_minmax(0,.7fr)_150px]"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, cols: @cols, target: target(assigns))

    ~H"""
    <Layouts.admin
      flash={@flash}
      current_admin={@current_admin}
      failures_24h={@failures_24h}
      active={:images}
    >
      <.page_header live>
        VM images
        <:actions>
          <button
            :if={Enum.any?(@catalog, &(&1.sources != []))}
            id="check-all"
            class="btn"
            phx-click="check_all"
            title="Ask every agent whether its images' sources have changed. Nothing is pulled."
          >
            Check all
          </button>
        </:actions>
      </.page_header>

      <.section_header count={length(@catalog)} count_id="image-count">
        Image catalog
        <:aside>
          <span class="text-[13px]">
            From {@connected} connected agent{if @connected != 1, do: "s"}. Running VMs keep the image they started with.
          </span>
        </:aside>
      </.section_header>

      <div class="panel rows" id="catalog">
        <div class={["rows-head", @cols]}>
          <span>Image</span>
          <span class="max-md:hidden">Agents</span>
          <span class="max-md:hidden">Kind</span>
          <span class="justify-self-end">Update</span>
        </div>
        <div :for={image <- @catalog} id={"image-#{image.name}"} class={["gap-y-2", @cols]}>
          <span class="flex min-w-0 items-center gap-3">
            <.os_icon os={image.os} class="size-6" />
            <span class="min-w-0">
              <b class="block truncate text-[15px]" title={image.name}>{image.name}</b>
              <code class="block truncate text-secondary" title={Enum.join(image.sources, "\n")}>
                {List.first(image.sources) || "local template"}
                <span :if={length(image.digests) == 1}>
                  · {AgentImages.short_digest(hd(image.digests))}
                </span>
              </code>
              <span
                :if={length(image.digests) > 1}
                class="badge badge-warning mt-1"
                id={"image-#{image.name}-mixed"}
              >
                {length(image.digests)} revisions across agents
              </span>
            </span>
          </span>
          <span class="flex flex-wrap gap-1 max-md:col-span-full max-md:row-start-2">
            <.link
              :for={i <- image.installs}
              navigate={~p"/admin/agents/#{i.agent_id}/images"}
              title={install_title(i)}
            >
              <.pill tone={install_tone(i)}>{i.hostname}</.pill>
            </.link>
          </span>
          <span class="text-secondary max-md:hidden">
            {if image.sources == [], do: "Local template", else: "OCI"}
          </span>
          <span class="justify-self-end">
            <span :if={image.sources == []} class="text-[13px] text-secondary">Host managed</span>
            <.link
              :if={image.sources != [] and (image.stale > 0 or !image.checked?)}
              patch={~p"/admin/images?#{[update: image.name]}"}
              phx-click={JS.push_focus()}
              id={"update-#{image.name}"}
              class={["btn btn-sm", image.stale > 0 && "btn-primary"]}
            >
              Update{if image.stale > 0, do: " #{image.stale}"}
            </.link>
            <span
              :if={image.sources != [] and image.stale == 0 and image.checked?}
              class="flex items-center gap-2"
            >
              <.pill tone="success">Up to date</.pill>
              <.link
                patch={~p"/admin/images?#{[update: image.name]}"}
                phx-click={JS.push_focus()}
                id={"update-#{image.name}"}
                class="btn btn-sm btn-ghost"
                title="Pull it again anyway"
              >
                <.icon name="hero-arrow-path" class="size-4" /><span class="sr-only">Update</span>
              </.link>
            </span>
          </span>
        </div>
        <.empty :if={@catalog == []} id="catalog-empty" icon="hero-cube">
          {if @connected == 0,
            do: "No agent is connected. Images are what connected agents report.",
            else: "The connected agents reported no images."}
        </.empty>
      </div>

      <.update_dialog :if={@updating} image={@target} name={@updating} picked={@picked} />
    </Layouts.admin>
    """
  end

  attr :image, :any, required: true, doc: "the catalog entry, nil when no agent has the image now"
  attr :name, :string, required: true
  attr :picked, :any, required: true

  defp update_dialog(assigns) do
    assigns = assign(assigns, :close, JS.patch(~p"/admin/images") |> JS.pop_focus())

    ~H"""
    <div
      id="update-modal"
      class="modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="update-title"
      phx-window-keydown={@close}
      phx-key="Escape"
    >
      <.focus_wrap
        id="update-box"
        class="modal-box w-11/12 max-w-[520px] p-6"
        phx-mounted={JS.focus_first(to: "#update-box")}
      >
        <h2 id="update-title" class="[overflow-wrap:anywhere]">Update {@name}</h2>
        <p :if={@image} class="mt-1 text-secondary">
          Each chosen agent pulls the image from its source. An unchanged source is skipped.
        </p>
        <p :if={!@image} id="update-gone" class="mt-3 text-secondary">
          No connected agent reports this image now.
        </p>
        <form :if={@image} id="update-form" phx-change="pick" phx-submit="update" class="mt-4">
          <div class="well divide-y divide-base-300">
            <label
              :for={i <- @image.installs}
              class={["flex items-center gap-3 px-3.5 py-3", blocked(i) && "opacity-60"]}
            >
              <input
                type="checkbox"
                class="checkbox checkbox-sm checkbox-primary"
                name="agents[]"
                value={i.agent_id}
                id={"pick-#{i.agent_id}"}
                checked={i.agent_id in @picked}
                disabled={blocked(i) != nil}
              />
              <span class="min-w-0 flex-1 truncate">{i.hostname}</span>
              <span :if={blocked(i)} class="text-[13px] text-secondary">{blocked(i)}</span>
              <.pill :if={!blocked(i) and i.image.update_available} tone="warning">
                Update available
              </.pill>
              <code :if={!blocked(i) and !i.image.update_available} class="text-secondary">
                {AgentImages.short_digest(i.image.current_digest)}
              </code>
            </label>
          </div>
          <div class="mt-5 flex flex-wrap justify-end gap-2">
            <button type="button" class="btn" id="update-cancel" phx-click={@close}>Cancel</button>
            <button
              class="btn btn-primary"
              id="update-submit"
              disabled={MapSet.size(@picked) == 0}
              phx-disable-with="Sending…"
            >
              Update on {MapSet.size(@picked)} agent{if MapSet.size(@picked) != 1, do: "s"}
            </button>
          </div>
        </form>
        <div :if={!@image} class="mt-5 flex justify-end">
          <button type="button" class="btn" id="update-cancel" phx-click={@close}>Close</button>
        </div>
      </.focus_wrap>
      <div class="modal-backdrop" phx-click={@close}></div>
    </div>
    """
  end
end
