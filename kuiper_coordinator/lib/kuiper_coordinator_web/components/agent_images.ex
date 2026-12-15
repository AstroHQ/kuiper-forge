defmodule KuiperCoordinatorWeb.AgentImages do
  @moduledoc """
  An agent's VM images tab (#47): each image with its source, when it was updated and its digest
  check, Update and Check now, and the update schedule. Also how an update's or a check's result
  reads in a flash.
  """
  use KuiperCoordinatorWeb, :html

  alias Cirunner.Agent.CommandResult
  alias KuiperCoordinator.Admin.Fleet

  def reason(:not_connected), do: "the agent isn't connected"
  def reason(:unsupported), do: "the agent doesn't support image updates"
  def reason(:timeout), do: "the agent didn't answer"
  def reason(:disconnected), do: "the agent disconnected"
  def reason(:refused), do: "the agent turned it down without saying why"
  def reason(other), do: to_string(other)

  def update_flash(%CommandResult{success: false, error: error}, _),
    do: {:error, "Image update failed: #{error}"}

  def update_flash(_, %{images: images}) do
    failed = for i <- images, !i.success, do: "#{i.name}: #{i.error}"
    updated = for i <- images, i.success and !i.skipped, do: i.name
    current = for i <- images, i.success and i.skipped, do: i.name

    cond do
      failed != [] ->
        {:error, "Image update failed for " <> Enum.join(failed, "; ")}

      updated == [] and current != [] ->
        {:info, "All images already current: #{Enum.join(current, ", ")}"}

      updated == [] ->
        {:info, "Images updated: nothing to update"}

      current == [] ->
        {:info, "Images updated: #{Enum.join(updated, ", ")}"}

      true ->
        {:info,
         "Images updated: #{Enum.join(updated, ", ")}; already current: #{Enum.join(current, ", ")}"}
    end
  end

  def check_flash(%CommandResult{success: false, error: error}, _),
    do: {:error, "Image check failed: #{error}"}

  def check_flash(_, %{images: images}) do
    case for(i <- images, !i.success, do: "#{i.name}: #{i.error}") do
      [] -> {:info, "Image check done"}
      failed -> {:error, "Image check failed for " <> Enum.join(failed, "; ")}
    end
  end

  @doc "`sha256:0123456789abcdef...` as its first hex digits."
  def short_digest(""), do: "-"

  def short_digest(digest),
    do: digest |> String.split(":", parts: 2) |> List.last() |> String.slice(0, 12)

  @doc "Where an image's digest check is: `check-failed`, `update-available`, `up-to-date` or `not-checked`."
  def check_state(%{check_error: e}) when e != "", do: "check-failed"
  def check_state(%{update_available: true}), do: "update-available"
  def check_state(%{checked_at: t}) when t > 0, do: "up-to-date"
  def check_state(_), do: "not-checked"

  def updated_at(0), do: "-"

  def updated_at(unix),
    do: unix |> DateTime.from_unix!() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

  defp updates_available(images),
    do: Enum.count(images, &(&1.source != "" and &1.update_available))

  # the newest check across the images, 0 when none was checked
  defp last_check(images), do: images |> Enum.map(& &1.checked_at) |> Enum.max(fn -> 0 end)

  attr :image, :map, required: true

  @doc "The image's check state as a tag, with the digests under it."
  def check_badge(assigns) do
    assigns = assign(assigns, :state, check_state(assigns.image))

    ~H"""
    <span :if={@image.source == ""} class="badge" title="No source to pull from">Host managed</span>
    <div :if={@image.source != ""} class="flex flex-col items-start gap-1">
      <span id={"image-#{@image.name}-check"} data-state={@state}>
        <.pill :if={@state == "check-failed"} tone="error">Check failed</.pill>
        <.pill :if={@state == "update-available"} tone="warning">Update available</.pill>
        <.pill :if={@state == "up-to-date"} tone="success">Up to date</.pill>
        <.pill :if={@state == "not-checked"}>Not checked</.pill>
      </span>
      <code
        :if={@image.current_digest != "" or @image.latest_digest != ""}
        id={"image-#{@image.name}-digest"}
        class="text-xs text-secondary"
        title={"current #{@image.current_digest}\nlatest #{@image.latest_digest}"}
      >
        <span id={"image-#{@image.name}-current-digest"}>{short_digest(@image.current_digest)}</span>
        <span :if={@image.update_available}>
          &rarr;
          <span id={"image-#{@image.name}-latest-digest"}>{short_digest(@image.latest_digest)}</span>
        </span>
      </code>
      <span
        :if={@image.check_error != ""}
        id={"image-#{@image.name}-check-error"}
        class="text-xs text-error"
      >
        {@image.check_error}
      </span>
    </div>
    """
  end

  attr :agent, :map, required: true
  attr :images, :list, required: true
  attr :images_supported?, :boolean, required: true
  attr :checks_supported?, :boolean, required: true
  attr :schedule, :map, required: true
  attr :schedule_form, :map, required: true

  def images(assigns) do
    assigns = assign(assigns, :available, updates_available(assigns.images))

    ~H"""
    <section id="images" class="grid gap-3.5">
      <.section_header count={length(@images)}>
        VM images
        <.pill :if={@available > 0} tone="warning" id="images-available">
          {@available} update{if @available > 1, do: "s"} available
        </.pill>
        <:aside>
          <button
            :if={@checks_supported? and Enum.any?(@images, &(&1.source != ""))}
            id="check-images"
            class="btn"
            phx-click="check_images"
            title="Ask the agent whether its images' sources have changed. Nothing is pulled."
          >
            Check now
          </button>
          <button
            :if={@images_supported? and Enum.any?(@images, &(&1.source != ""))}
            id="update-images-all"
            class="btn btn-primary"
            phx-click="update_images"
            data-confirm="Pull every updatable image on this agent now? Running VMs aren't touched."
          >
            Update all
          </button>
        </:aside>
      </.section_header>

      <div class="panel">
        <p class="border-b border-base-300 px-[22px] py-3 text-[13px] text-secondary">
          Refreshed from their OCI source; unchanged sources are skipped. Running VMs keep the image
          they started with.
        </p>
        <.empty :if={!@agent.online?} id="images-offline" icon="hero-signal-slash">
          Reported when the agent is connected.
        </.empty>
        <.empty :if={@agent.online? and !@images_supported?} id="images-unsupported">
          This agent doesn't support image updates. Update the agent to manage its images here.
        </.empty>
        <.empty :if={@images_supported? and @images == []} id="images-empty">
          The agent reported no images.
        </.empty>
        <div :if={@images != []} class="overflow-x-auto">
          <table class="table min-w-[760px]" id="image-list">
            <thead>
              <tr>
                <th>Image</th>
                <th>Source</th>
                <th>Updated</th>
                <th>Source digest</th>
                <th><span class="sr-only">Action</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={i <- @images} id={"image-#{i.name}"}>
                <td>
                  <span class="flex items-center gap-2.5">
                    <.os_icon os={Fleet.guest_os([], i.name)} class="size-5" />
                    <code class="font-bold">{i.name}</code>
                  </span>
                </td>
                <td>
                  <code class="break-all text-xs text-secondary">
                    {if i.source == "", do: "-", else: i.source}
                  </code>
                </td>
                <td>
                  <span :if={i.updated_at > 0}>{updated_at(i.updated_at)}</span>
                  <span :if={i.updated_at == 0} class="text-secondary">not since agent start</span>
                  <div :if={i.updating} class="mt-1">
                    <.pill tone="info">Updating</.pill>
                  </div>
                  <div :if={!i.updating and i.last_error != ""} class="mt-1">
                    <.pill tone="error">Update failed</.pill>
                    <div class="mt-1 text-xs text-error">{i.last_error}</div>
                  </div>
                </td>
                <td><.check_badge image={i} /></td>
                <td class="text-right">
                  <button
                    :if={@images_supported? and i.source != ""}
                    id={"update-image-#{i.name}"}
                    class="btn btn-sm"
                    phx-click="update_images"
                    phx-value-name={i.name}
                    disabled={i.updating}
                  >
                    Update
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <.form
          for={@schedule_form}
          id="image-schedule"
          phx-submit="save_schedule"
          class="flex flex-wrap items-center gap-x-3 gap-y-2 border-t border-base-300 px-[22px] py-3.5 [&_.fieldset]:mb-0 [&_.fieldset]:py-0"
        >
          <span :if={last_check(@images) > 0} class="mr-4" id="images-last-check">
            <span class="mr-1.5 text-secondary">Last check</span>{updated_at(last_check(@images))}
          </span>
          <.input
            field={@schedule_form[:enabled]}
            type="checkbox"
            label="Update changed images every"
          />
          <.input
            field={@schedule_form[:interval_hours]}
            type="number"
            class="input w-20"
            aria-label="Hours between updates"
            min="1"
            max="720"
          />
          <span>hours</span>
          <button class="btn">Save</button>
          <span class="text-[13px] text-secondary sm:ml-auto" id="image-schedule-status">
            <span :if={@schedule.enabled and @schedule.next_run_at}>
              Next update {Calendar.strftime(@schedule.next_run_at, "%Y-%m-%d %H:%M UTC")}.
            </span>
            <span :if={@schedule.last_run_at}>
              Last scheduled update {Calendar.strftime(@schedule.last_run_at, "%Y-%m-%d %H:%M UTC")}.
            </span>
          </span>
        </.form>
      </div>
    </section>
    """
  end
end
