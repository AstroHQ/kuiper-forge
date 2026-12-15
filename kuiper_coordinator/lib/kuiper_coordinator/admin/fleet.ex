defmodule KuiperCoordinator.Admin.Fleet do
  @moduledoc """
  How the fleet pages read the `Dashboard` data: an agent's state, its slot tiles, the guest OS
  of a runner or job, and fleet capacity. Pure, so it's tested without agents.

  Capacity counts every VM in use, and adds the free slots only of agents that can take work
  (online and not paused). A paused agent's running VMs still count, its empty slots don't.
  """

  alias KuiperCoordinator.Admin.Dashboard
  alias KuiperCoordinator.RunHistory.Summary

  @macos "macos"

  @doc "`:macos`, `:linux` or `:windows` from a runner's or job's labels, else from the image name."
  def guest_os(labels, image \\ nil) do
    words = Enum.map(labels || [], &String.downcase/1)

    cond do
      Enum.any?(words, &(&1 in ~w(macos mac osx darwin))) -> :macos
      Enum.any?(words, &(&1 in ~w(windows win))) -> :windows
      Enum.any?(words, &(&1 == "linux" or String.starts_with?(&1, "ubuntu"))) -> :linux
      is_binary(image) -> image_os(String.downcase(image))
      true -> nil
    end
  end

  # image names say the OS by its release name more often than by "macos"
  defp image_os(image) do
    cond do
      String.contains?(image, ~w(macos tahoe sequoia sonoma ventura monterey xcode)) -> :macos
      String.contains?(image, ~w(win)) -> :windows
      String.contains?(image, ~w(ubuntu debian linux fedora resolute noble jammy)) -> :linux
      true -> nil
    end
  end

  def os_label(:macos), do: "macOS"
  def os_label(:linux), do: "Linux"
  def os_label(:windows), do: "Windows"
  def os_label(nil), do: "VM"

  @doc "`arm64` or `x86_64` when the labels name one, else nil."
  def arch(labels) do
    words = Enum.map(labels || [], &String.downcase/1)

    cond do
      Enum.any?(words, &(&1 in ~w(arm64 aarch64))) -> "arm64"
      Enum.any?(words, &(&1 in ~w(x86_64 x64 amd64))) -> "x86_64"
      true -> nil
    end
  end

  @doc "The guest as the tables name it: `macOS arm64`, `Linux`, or nil when the labels say neither."
  def guest(labels, image \\ nil) do
    case {guest_os(labels, image), arch(labels)} do
      {nil, nil} -> nil
      {os, nil} -> os_label(os)
      {os, arch} -> "#{os_label(os)} #{arch}"
    end
  end

  @doc "`:online`, `:paused` (online, taking no new runners), `:offline` or `:revoked`."
  def state(%{revoked?: true}), do: :revoked
  def state(%{online?: false}), do: :offline
  def state(%{unavailable_at: at}) when not is_nil(at), do: :paused
  def state(_agent), do: :online

  @doc "The agent type as its product writes it."
  def provider_label("tart"), do: "Tart"
  def provider_label("proxmox"), do: "Proxmox"
  def provider_label(type), do: type

  def state_label(:online), do: "Online"
  def state_label(:paused), do: "Paused"
  def state_label(:offline), do: "Offline"
  def state_label(:revoked), do: "Revoked"

  @doc "Returns true if new runners can go to the agent."
  def usable?(agent), do: state(agent) == :online

  @doc "The agent's macOS limit as `%{used:, max:}`, nil when it reports none."
  def macos_limit(agent),
    do: Enum.find(agent.limits, &(String.downcase(&1.name) == @macos))

  @doc """
  One entry per slot: the agent's runners, then a `:external` for each other VM it reports in
  use (ones the coordinator didn't start), then nil for each free slot.
  """
  def slots(agent, runners) do
    mine = Enum.filter(runners, &(&1.agent_id == agent.agent_id))
    used = if agent.online?, do: Dashboard.capacity_used(agent), else: 0
    taken = mine ++ List.duplicate(:external, max(used - length(mine), 0))
    taken ++ List.duplicate(nil, max(Dashboard.capacity_max(agent) - length(taken), 0))
  end

  @doc """
  Fleet capacity over the agents that aren't revoked: `running` VMs of `total` counted slots,
  macOS `mac` of `mac_total`, and `online` of `agents`.
  """
  def capacity(agents) do
    agents = Enum.reject(agents, & &1.revoked?)

    Enum.reduce(
      agents,
      %{running: 0, total: 0, mac: 0, mac_total: 0, online: 0, agents: length(agents)},
      fn a, acc ->
        used = if a.online?, do: Dashboard.capacity_used(a), else: a.active_vms
        free = if usable?(a), do: max(Dashboard.capacity_max(a) - used, 0), else: 0
        mac = macos_limit(a)
        mac_used = if mac, do: mac.used, else: 0

        %{
          acc
          | running: acc.running + used,
            total: acc.total + used + free,
            mac: acc.mac + mac_used,
            mac_total: acc.mac_total + if(mac && usable?(a), do: mac.max, else: mac_used),
            online: acc.online + if(a.online?, do: 1, else: 0)
        }
      end
    )
  end

  @range_labels %{
    "1h" => "Last hour",
    "6h" => "Last 6 hours",
    "24h" => "Last 24 hours",
    "7d" => "Last 7 days",
    "30d" => "Last 30 days",
    "90d" => "Last 90 days"
  }

  @doc "The pages' time ranges as `{value, label}`, shortest first. The run history owns the list."
  def ranges, do: for(r <- Summary.ranges(), do: {r, range_label(r)})

  @doc "A known range, else `default`."
  def parse_range(s, default), do: if(s in Summary.ranges(), do: s, else: default)

  defdelegate range_ms(range), to: Summary
  def range_label(range), do: Map.fetch!(@range_labels, range)

  @doc """
  Where a job in the run history is, as `{status, tone, label}`. A job with no outcome is
  queued until the forge says it started. `RunHistory.list_jobs/1` filters by the same rules.
  """
  def job_status(%{outcome: nil, started_at: nil}), do: {:queued, :warning, "Queued"}
  def job_status(%{outcome: nil}), do: {:running, :success, "Running"}
  def job_status(%{outcome: "cancelled"}), do: {:cancelled, :muted, "Cancelled"}
  def job_status(%{outcome: "abandoned"}), do: {:abandoned, :error, "Abandoned"}
  def job_status(%{outcome: "gone"}), do: {:gone, :muted, "Taken elsewhere"}

  # a job-start webhook already says ran, the conclusion comes with the completion
  def job_status(%{outcome: "ran", conclusion: nil, started_at: at, completed_at: nil})
      when is_integer(at),
      do: {:running, :success, "Running"}

  def job_status(%{outcome: "ran", conclusion: c}) when c in [nil, "success"],
    do: {:completed, :muted, "Completed"}

  def job_status(%{outcome: "ran", conclusion: "skipped"}), do: {:skipped, :muted, "Skipped"}

  def job_status(%{outcome: "ran", conclusion: "cancelled"}),
    do: {:cancelled, :muted, "Cancelled"}

  def job_status(%{outcome: "ran"}), do: {:failed, :error, "Failed"}
  def job_status(_job), do: {:gone, :muted, "Ended"}

  @doc "Why a pending job has no runner yet, as `{tone, text}`."
  def queue_reason(%{assigned_agent: agent}, hosts) when is_binary(agent),
    do: {:success, "Runner starting on #{Map.get(hosts, agent, agent)}"}

  def queue_reason(%{matching_agents: 0} = job, _hosts) do
    case guest(job.labels) do
      nil -> {:error, "No matching agent"}
      guest -> {:error, "No #{guest} agent"}
    end
  end

  def queue_reason(%{matching_agents: n, unavailable_agents: n}, _hosts),
    do: {:warning, "Matching agents paused"}

  def queue_reason(%{free_capacity: 0} = job, _hosts) do
    if guest_os(job.labels) == :macos,
      do: {:warning, "No free macOS slot"},
      else: {:warning, "Matching agents full"}
  end

  def queue_reason(_job, _hosts), do: {:muted, "Waiting for a runner"}
end
