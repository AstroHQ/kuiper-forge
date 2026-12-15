defmodule KuiperCoordinator.Admin.FleetTest do
  @moduledoc """
  The fleet pages' rules: an agent's state, its slot tiles, capacity with paused and offline
  agents and the macOS limit, the guest a job asks for, and why a queued job waits.
  """
  use ExUnit.Case, async: true

  alias KuiperCoordinator.Admin.Fleet

  defp agent(id, attrs \\ %{}) do
    Map.merge(
      %{
        agent_id: id,
        hostname: "#{id}.local",
        agent_type: "tart",
        max_vms: 5,
        limits: [],
        online?: true,
        revoked?: false,
        unavailable_at: nil,
        active_vms: 0
      },
      attrs
    )
  end

  defp limits(total_used, mac_used) do
    [
      %{name: "total", used: total_used, max: 5, external: 0},
      %{name: "macos", used: mac_used, max: 2, external: 0}
    ]
  end

  test "state: revoked beats offline, offline beats paused" do
    now = DateTime.utc_now()
    assert Fleet.state(agent("a")) == :online
    assert Fleet.state(agent("a", %{unavailable_at: now})) == :paused
    assert Fleet.state(agent("a", %{online?: false, unavailable_at: now})) == :offline
    assert Fleet.state(agent("a", %{online?: false, revoked?: true})) == :revoked
    assert Fleet.usable?(agent("a"))
    refute Fleet.usable?(agent("a", %{unavailable_at: now}))
  end

  test "capacity counts every running VM, and free slots only on agents that take work" do
    fleet = [
      agent("m1", %{limits: limits(3, 2), active_vms: 3}),
      agent("m2", %{limits: limits(1, 0), active_vms: 1}),
      agent("l1", %{agent_type: "libvirt", max_vms: 4, active_vms: 2})
    ]

    assert Fleet.capacity(fleet) == %{
             running: 6,
             total: 14,
             mac: 2,
             mac_total: 4,
             online: 3,
             agents: 3
           }
  end

  test "a paused agent keeps its running VMs in the total and drops its unused slots" do
    paused = %{unavailable_at: DateTime.utc_now()}

    before = Fleet.capacity([agent("m1", %{limits: limits(3, 2), active_vms: 3}), agent("m2")])
    assert %{running: 3, total: 10, mac: 2, mac_total: 2, online: 2} = before

    fleet = [agent("m1", Map.merge(%{limits: limits(3, 2), active_vms: 3}, paused)), agent("m2")]
    held = Fleet.capacity(fleet)

    # nothing running stops, two free slots go, and the agent still counts as online
    assert %{running: 3, total: 8, mac: 2, mac_total: 2, online: 2} = held
  end

  test "an offline agent adds only the runners it still has, a revoked one nothing" do
    fleet = [
      agent("up", %{active_vms: 1}),
      agent("down", %{online?: false, active_vms: 2}),
      agent("gone", %{online?: false, revoked?: true, active_vms: 4})
    ]

    assert %{running: 3, total: 7, online: 1, agents: 2} = Fleet.capacity(fleet)
  end

  test "slots: the agent's runners, then VMs it didn't get from us, then free ones" do
    a = agent("m1", %{limits: [%{name: "total", used: 2, max: 5, external: 1}]})
    runners = [%{agent_id: "m1", runner_name: "r1"}, %{agent_id: "other", runner_name: "r2"}]

    assert [%{runner_name: "r1"}, :external, nil, nil, nil] = Fleet.slots(a, runners)

    # an agent that's away reports nothing, so only its runners are known
    assert [%{runner_name: "r1"}, nil, nil, nil, nil] =
             Fleet.slots(%{a | online?: false}, runners)

    # more runners than slots never makes a negative number of free ones
    full = agent("m2", %{max_vms: 1})
    assert [_, _] = Fleet.slots(full, [%{agent_id: "m2"}, %{agent_id: "m2"}])
  end

  test "the guest comes from the labels first, then from the image name" do
    assert Fleet.guest_os(["self-hosted", "macOS", "ARM64"]) == :macos
    assert Fleet.guest_os(["self-hosted", "ubuntu-24.04"]) == :linux
    assert Fleet.guest_os(["windows"]) == :windows
    assert Fleet.guest_os(["self-hosted"], "ghcr.io/astro/tahoe-xcode26") == :macos
    assert Fleet.guest_os(["self-hosted"], "resolute-runner") == :linux
    assert Fleet.guest_os(["self-hosted"]) == nil

    assert Fleet.guest(["macos", "arm64"]) == "macOS arm64"
    assert Fleet.guest(["linux", "X64"]) == "Linux x86_64"
    assert Fleet.guest(["linux"]) == "Linux"
    assert Fleet.guest(["self-hosted"]) == nil
  end

  test "why a queued job waits" do
    job = %{
      labels: ["self-hosted", "macos", "arm64"],
      assigned_agent: nil,
      matching_agents: 2,
      unavailable_agents: 0,
      free_capacity: 1
    }

    hosts = %{"m1" => "mac-studio-01"}

    assert Fleet.queue_reason(%{job | assigned_agent: "m1"}, hosts) ==
             {:success, "Runner starting on mac-studio-01"}

    assert Fleet.queue_reason(%{job | matching_agents: 0}, hosts) ==
             {:error, "No macOS arm64 agent"}

    assert Fleet.queue_reason(%{job | matching_agents: 0, labels: ["gpu"]}, hosts) ==
             {:error, "No matching agent"}

    assert Fleet.queue_reason(%{job | unavailable_agents: 2}, hosts) ==
             {:warning, "Matching agents paused"}

    # free general slots don't help a macOS job past the macOS limit
    assert Fleet.queue_reason(%{job | free_capacity: 0}, hosts) ==
             {:warning, "No free macOS slot"}

    assert Fleet.queue_reason(%{job | free_capacity: 0, labels: ["linux"]}, hosts) ==
             {:warning, "Matching agents full"}

    assert Fleet.queue_reason(job, hosts) == {:muted, "Waiting for a runner"}
  end

  test "a job's status from its history row" do
    job = %{outcome: nil, started_at: nil, completed_at: nil, conclusion: nil}
    assert {:queued, _, "Queued"} = Fleet.job_status(job)
    assert {:running, _, "Running"} = Fleet.job_status(%{job | started_at: 1})
    assert {:completed, _, _} = Fleet.job_status(%{job | outcome: "ran", conclusion: "success"})
    assert {:completed, _, _} = Fleet.job_status(%{job | outcome: "ran"})
    assert {:failed, :error, _} = Fleet.job_status(%{job | outcome: "ran", conclusion: "failure"})
    assert {:cancelled, _, _} = Fleet.job_status(%{job | outcome: "cancelled"})
    assert {:abandoned, :error, _} = Fleet.job_status(%{job | outcome: "abandoned"})
    assert {:gone, _, _} = Fleet.job_status(%{job | outcome: "gone"})
  end

  test "a job-start webhook says ran: running until the completion, a skip isn't a failure" do
    job = %{outcome: "ran", started_at: 1, completed_at: nil, conclusion: nil}
    assert {:running, _, "Running"} = Fleet.job_status(job)
    assert {:completed, _, _} = Fleet.job_status(%{job | completed_at: 2})
    assert {:completed, _, _} = Fleet.job_status(%{job | completed_at: 2, conclusion: "success"})
    assert {:failed, _, _} = Fleet.job_status(%{job | completed_at: 2, conclusion: "failure"})
    assert {:skipped, :muted, "Skipped"} = Fleet.job_status(%{job | conclusion: "skipped"})

    # polling: the runner took it, the forge sends no times
    assert {:completed, _, _} = Fleet.job_status(%{job | started_at: nil})
  end

  test "ranges: the history's list with a label each, unknown ones fall back" do
    assert {"1h", "Last hour"} = hd(Fleet.ranges())
    assert Fleet.parse_range("6h", "1h") == "6h"
    assert Fleet.parse_range("2w", "1h") == "1h"
    assert Fleet.parse_range(nil, "24h") == "24h"
    assert Fleet.range_ms("1h") == 3_600_000
  end
end
