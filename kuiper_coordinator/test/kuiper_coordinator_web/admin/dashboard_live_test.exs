defmodule KuiperCoordinatorWeb.Admin.DashboardLiveTest do
  @moduledoc """
  The fleet overview (parity UI2/UI3/#40): counts, capacity by the fleet rule, an agent's slot
  tiles, the queue with why each job waits, the job drawer, the agent filters and the chart
  range in the URL, and pausing an agent from its menu.
  """
  use KuiperCoordinatorWeb.ConnCase, async: false
  @moduletag :capture_log
  import Phoenix.LiveViewTest

  alias Cirunner.Agent.{AgentStatus, CapacityLimit, LabelSet}
  alias KuiperCoordinator.{Admin, AgentRegistry, Agents, Jobs, Repo}

  setup %{conn: conn} do
    old = Application.get_env(:kuiper_coordinator, :admin)

    Application.put_env(:kuiper_coordinator, :admin,
      session_timeout_secs: 3600,
      coordinator_url: "https://ci.example:9543"
    )

    on_exit(fn -> Application.put_env(:kuiper_coordinator, :admin, old || []) end)
    Admin.LoginThrottle.reset()
    {:ok, _} = Admin.create_user("alice", "correct horse", "correct horse")
    conn = post(conn, ~p"/admin/login", %{"username" => "alice", "password" => "correct horse"})
    %{conn: recycle(conn)}
  end

  defp agent!(id, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Agents.Agent{
          agent_id: id,
          hostname: "#{id}.local",
          agent_type: "tart",
          max_vms: 2,
          serial_number: id,
          expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
        },
        attrs
      )
    )
  end

  # a live connection owned by a process that stays up for the test
  defp connect!(id, status) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok =
          AgentRegistry.register(id, %{
            hostname: id,
            agent_type: "tart",
            status: status,
            vm_names: []
          })

        send(test, :registered)
        receive do: (:stop -> :ok)
      end)

    assert_receive :registered
    on_exit(fn -> send(pid, :stop) end)
  end

  defp mac_status do
    %AgentStatus{
      labels: ["self-hosted", "macos"],
      label_sets: [
        %LabelSet{labels: ["self-hosted", "macos"], is_default: true},
        %LabelSet{labels: ["self-hosted", "macos", "sequoia"]}
      ],
      max_vms: 2,
      limits: [
        %CapacityLimit{name: "total", max: 5, external: 1, active: 1},
        %CapacityLimit{name: "macos", max: 2, external: 0, active: 1}
      ]
    }
  end

  defp queue!(key, labels) do
    {:ok, :inserted} =
      Jobs.add_pending(%{
        job_key: key,
        forge: "github",
        job_labels: labels,
        agent_labels: labels,
        runner_scope: {:org, "astro"},
        repository: "astro/app",
        workflow_name: "CI",
        job_name: "test",
        queued_at: DateTime.add(DateTime.utc_now(), -90, :second)
      })
  end

  defp runner!(name, agent_id, labels) do
    {:ok, _} =
      KuiperCoordinator.Runners.add_runner(%{
        runner_name: name,
        vm_name: name,
        agent_id: agent_id,
        runner_scope: {:org, "astro"},
        forge: "github",
        job_key: "github:#{name}",
        job_name: "build",
        repository: "astro/app",
        labels: labels
      })
  end

  test "shows counts, capacity, slot tiles and the queue reason", %{conn: conn} do
    agent!("agent_mac", %{agent_version: "0.9.1"})
    agent!("agent_off")
    connect!("agent_mac", mac_status())
    queue!("github:77", ["self-hosted", "linux"])

    {:ok, view, _html} = live(conn, ~p"/admin/dashboard")

    assert has_element?(view, "#stat-connected", "1")
    assert has_element?(view, "#stat-registered", "2")
    assert has_element?(view, "#stat-pending", "1")
    # two VMs in use, three slots free on the agent that takes work; the offline one adds none
    assert view |> element("#stat-capacity") |> render() =~ ~r|>2</strong>\s*/ 5|
    assert view |> element("#stat-macos") |> render() =~ ~r|>1</strong>\s*/ 2|

    mac = view |> element("#agent-agent_mac") |> render()
    assert mac =~ "Online" and mac =~ "/ 5 VMs" and mac =~ "/ 2 macOS"
    assert has_element?(view, "#agent-agent_mac[data-usable=true]")
    # one VM the coordinator didn't start, then the free slots
    assert view
           |> render()
           |> LazyHTML.from_document()
           |> LazyHTML.query("#agent-agent_mac .slot-free")
           |> Enum.count() == 3

    assert has_element?(view, "#agent-agent_mac .slot[title*='didn']")

    assert has_element?(view, "#agent-agent_off", "Offline")
    assert has_element?(view, "#agent-agent_off[data-usable=false]")

    assert has_element?(view, "#job-github\\:77", "app")
    assert has_element?(view, "#job-github\\:77", "test")
    assert has_element?(view, "#job-github\\:77 [data-reason]", "No Linux agent")
    assert has_element?(view, ~s|#admin-nav a[aria-current="page"]|, "Overview")
  end

  test "a filled tile opens its job in the drawer, the card opens the agent", %{conn: conn} do
    agent!("agent_a")
    connect!("agent_a", %AgentStatus{labels: ["self-hosted", "linux"], max_vms: 2})
    runner!("r-1", "agent_a", ["self-hosted", "linux"])

    {:ok, view, _} = live(conn, ~p"/admin/dashboard")
    refute has_element?(view, "#job-drawer")

    # three separate targets on one card: the agent, the job, the menu
    assert has_element?(view, ~s|#agent-agent_a a[href="/admin/agents/agent_a"]|, "agent_a.local")
    assert has_element?(view, "#agent-agent_a a.slot[data-os=linux][aria-label*='build']")
    assert has_element?(view, "#agent-agent_a #agent-menu-agent_a #available-agent_a")

    view |> element("#agent-agent_a a.slot") |> render_click()
    assert_patch(view, ~p"/admin/dashboard?#{[job: "github:r-1"]}")
    # the runner has no history row here, so the job is unknown: said, not invented
    assert has_element?(view, "#job-drawer[role=dialog] #job-drawer-missing")

    view |> element("#job-drawer-close") |> render_click()
    assert_patch(view, ~p"/admin/dashboard")
    refute has_element?(view, "#job-drawer")
  end

  test "a queued job's drawer says why it waits, and is a link of its own", %{conn: conn} do
    agent!("agent_mac")
    connect!("agent_mac", mac_status())
    queue!("github:77", ["self-hosted", "windows", "arm64"])

    {:ok, view, _} = live(conn, ~p"/admin/dashboard?#{[job: "github:77"]}")
    assert has_element?(view, "#job-drawer-status", "Queued")
    assert has_element?(view, "#job-drawer-reason", "No Windows arm64 agent")
    assert has_element?(view, "#job-drawer-facts", "Awaiting assignment")
    assert has_element?(view, "#job-drawer-events", "Seen by the coordinator")

    view |> element("#job-drawer") |> render_keydown(%{"key" => "Escape"})
    assert_patch(view, ~p"/admin/dashboard")
  end

  test "pausing an agent from its menu keeps its VMs and drops its free slots", %{conn: conn} do
    agent!("agent_a")
    connect!("agent_a", %AgentStatus{labels: ["linux"], max_vms: 2})
    runner!("r-1", "agent_a", ["linux"])
    {:ok, view, _} = live(conn, ~p"/admin/dashboard")
    assert view |> element("#stat-capacity") |> render() =~ ~r|>1</strong>\s*/ 2|

    view |> element("#available-agent_a") |> render_click()
    assert Agents.get_agent("agent_a").unavailable_at
    assert has_element?(view, "#agent-agent_a[data-state=paused]", "Paused")
    assert has_element?(view, "#agent-agent_a a.slot")
    assert view |> element("#stat-capacity") |> render() =~ ~r|>1</strong>\s*/ 1|
    # paused isn't offline
    assert has_element?(view, "#stat-connected", "1")

    view |> element("#available-agent_a") |> render_click()
    refute Agents.get_agent("agent_a").unavailable_at
    assert view |> element("#stat-capacity") |> render() =~ ~r|>1</strong>\s*/ 2|
  end

  test "provider, state, layout and range are in the URL", %{conn: conn} do
    agent!("agent_mac")
    agent!("agent_pve", %{agent_type: "proxmox", hostname: "pve"})
    connect!("agent_mac", mac_status())

    {:ok, view, _} = live(conn, ~p"/admin/dashboard")
    assert has_element?(view, "#agent-agent_mac")
    assert has_element?(view, "#agent-agent_pve")
    assert has_element?(view, "#agents[data-view=cards]")

    view |> form("#agent-filter", %{"provider" => "proxmox"}) |> render_change()
    assert_patch(view, ~p"/admin/dashboard?provider=proxmox")
    assert has_element?(view, "#agent-agent_pve")
    refute has_element?(view, "#agent-agent_mac")
    # the totals still count every agent
    assert has_element?(view, "#stat-registered", "2")

    view |> form("#agent-filter", %{"provider" => "", "state" => "online"}) |> render_change()
    assert_patch(view, ~p"/admin/dashboard?state=online")
    assert has_element?(view, "#agent-agent_mac")
    refute has_element?(view, "#agent-agent_pve")

    view |> element("#agent-view a", "List") |> render_click()
    assert_patch(view, ~p"/admin/dashboard?#{[state: "online", view: "list"]}")
    assert has_element?(view, "#agents[data-view=list]")

    view |> form("#activity-range", %{"range" => "6h"}) |> render_change()
    assert_patch(view, ~p"/admin/dashboard?#{[state: "online", view: "list", range: "6h"]}")
    assert has_element?(view, "#activity-chart[phx-hook=Spark][data-chart]")

    # a deep link with values the page doesn't know falls back to the defaults
    {:ok, view, _} = live(conn, ~p"/admin/dashboard?provider=tart&state=bogus&range=2y")
    assert has_element?(view, "#agent-agent_mac")
    refute has_element?(view, "#agent-agent_pve")
    assert has_element?(view, ~s|#activity-range option[value="1h"][selected]|)

    {:ok, view, _} = live(conn, ~p"/admin/dashboard?state=paused")
    assert has_element?(view, "#agents-empty", "No agents match")
  end

  test "the bell lists the last day's failures and links to the errors page", %{conn: conn} do
    agent!("agent_a")
    {:ok, view, _} = live(conn, ~p"/admin/dashboard")
    refute has_element?(view, "#fleet-failures")
    refute has_element?(view, "#notifications-dot")
    assert has_element?(view, "#notifications-empty", "No errors in the last 24 hours")
    refute has_element?(view, "#admin-nav a", "Errors")

    KuiperCoordinator.AgentFailures.record("agent_a", :runner_failed, "r1", "github:1", "boom")
    send(view.pid, :refresh)

    assert has_element?(view, "a#fleet-failures[href='/admin/errors']", "1 failure")
    assert has_element?(view, "#notifications-dot")
    assert has_element?(view, "#notifications-count", "1 in the last 24 hours")

    assert has_element?(
             view,
             ~s|#notifications-list a[href="/admin/errors?agent=agent_a"]|,
             "boom"
           )

    refute has_element?(view, "#notifications-empty")
    assert has_element?(view, "#notifications-all[href='/admin/errors']")

    # an agent at its cap swaps an old failure for a new one: the count stays, the list doesn't
    KuiperCoordinator.Repo.delete_all(KuiperCoordinator.AgentFailures.Failure)
    KuiperCoordinator.AgentFailures.record("agent_a", :runner_failed, "r2", "github:2", "bang")
    send(view.pid, :refresh)

    assert has_element?(view, "#notifications-count", "1 in the last 24 hours")
    assert has_element?(view, "#notifications-list", "bang")
    refute has_element?(view, "#notifications-list", "boom")
  end

  describe "update badge (#75)" do
    setup do
      KuiperCoordinator.AgentUpdates.set(
        KuiperCoordinator.AgentUpdates.newest_agent_releases([
          %{
            "tag_name" => "kuiper-tart-agent-v0.10.0",
            "html_url" =>
              "https://github.com/AstroHQ/kuiper-forge/releases/tag/kuiper-tart-agent-v0.10.0",
            "published_at" => "2026-11-20T10:00:00Z"
          }
        ])
      )

      on_exit(fn -> KuiperCoordinator.AgentUpdates.set(%{}) end)
    end

    test "agents behind the newest release link to it; current ones don't", %{conn: conn} do
      agent!("agent_old", %{agent_version: "0.9.1"})
      agent!("agent_new", %{agent_version: "0.10.0"})
      agent!("agent_unknown")

      {:ok, view, _} = live(conn, ~p"/admin/dashboard")

      assert has_element?(
               view,
               "#agent-agent_old a.update-badge[href$='kuiper-tart-agent-v0.10.0']",
               "0.10.0 available"
             )

      refute has_element?(view, "#agent-agent_new .update-badge")
      refute has_element?(view, "#agent-agent_unknown .update-badge")

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_old")
      assert has_element?(view, "#agent-version .update-badge", "0.10.0 available")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_new")
      refute has_element?(view, "#agent-version .update-badge")
    end
  end
end
