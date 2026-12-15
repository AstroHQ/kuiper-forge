defmodule KuiperCoordinatorWeb.Admin.MetricsLiveTest do
  @moduledoc "Metrics page (parity UI6, #67) and the agent page's 7-day card."
  use KuiperCoordinatorWeb.ConnCase, async: false
  @moduletag :capture_log
  import Phoenix.LiveViewTest

  alias KuiperCoordinator.{Admin, Agents, Repo, RunHistory}
  alias KuiperCoordinatorWeb.Admin.MetricsLive

  setup %{conn: conn} do
    old = Application.get_env(:kuiper_coordinator, :admin)
    Application.put_env(:kuiper_coordinator, :admin, session_timeout_secs: 3600)
    on_exit(fn -> Application.put_env(:kuiper_coordinator, :admin, old || []) end)
    Admin.LoginThrottle.reset()
    {:ok, _} = Admin.create_user("alice", "correct horse", "correct horse")
    conn = post(conn, ~p"/admin/login", %{"username" => "alice", "password" => "correct horse"})

    Repo.insert!(%Agents.Agent{
      agent_id: "agent_mac",
      hostname: "mac.local",
      agent_type: "tart",
      max_vms: 2,
      serial_number: "s1",
      expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
    })

    %{conn: recycle(conn)}
  end

  defp seed do
    now = System.system_time(:millisecond)

    for {outcome, i} <- Enum.with_index(~w(completed completed completed failed)) do
      RunHistory.insert_run!(%{
        runner_name: "mac-#{i}",
        agent_id: "agent_mac",
        hostname: "mac.local",
        agent_type: "tart",
        image: "</script><b>macos-15</b>",
        labels: ["macos"],
        requested_at: now - 3_600_000 + i,
        started_at: now - 3_600_000 + i + 48_000,
        finished_at: now - 1_000,
        outcome: outcome,
        failed_phase: if(outcome == "failed", do: "boot"),
        install_source: "hit",
        steps: %{"boot" => 20_000, "install" => 3_000, "job" => 60_000}
      })
    end

    RunHistory.insert_run!(%{
      runner_name: "old-0",
      agent_id: "agent_mac",
      hostname: "mac.local",
      agent_type: "tart",
      requested_at: now - 20 * 86_400_000,
      outcome: "failed"
    })

    RunHistory.insert_job!(%{
      job_key: "github:1",
      forge: "github",
      queued_at: now - 3_600_000 - 2_000,
      seen_at: now - 3_600_000,
      started_at: now - 3_600_000 + 50_000,
      runner_name: "mac-0",
      attempts: 1,
      outcome: "ran"
    })
  end

  test "empty history says so", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/admin/metrics")
    assert html =~ "No runners in the last 7 days"
  end

  test "header stats, agent and image tables, installs and jobs", %{conn: conn} do
    seed()
    {:ok, view, html} = live(conn, ~p"/admin/metrics")

    assert has_element?(view, "#stat-runs", "4")
    assert has_element?(view, "#stat-success", "75.0%")
    assert has_element?(view, "#stat-success", "1 failed")
    assert has_element?(view, "#stat-provision", "48.0s")
    assert has_element?(view, "#stat-wait", "52.0s")
    assert has_element?(view, "#agents a[href='/admin/agents/agent_mac']", "mac.local")
    assert has_element?(view, "#agents", "boot 1")
    assert has_element?(view, "#images", "macos-15")
    assert has_element?(view, "#installs", "Cache hit")
    assert has_element?(view, "#jobs", "1 jobs")
    # names are escaped wherever they land, the chart data included
    refute html =~ "<b>macos-15</b>"
    assert has_element?(view, "[phx-hook=MetricsCharts][data-charts]")
  end

  test "the range select picks the window; an unknown range is 7d", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/metrics?range=30d")
    assert has_element?(view, "#stat-runs", "5")
    assert has_element?(view, ~s|#metrics-filter option[value="30d"][selected]|)

    {:ok, view, _} = live(conn, ~p"/admin/metrics?range=bogus")
    assert has_element?(view, ~s|#metrics-filter option[value="7d"][selected]|)
    assert has_element?(view, "#stat-runs", "4")

    view |> form("#metrics-filter", %{"range" => "24h"}) |> render_change()
    assert_patch(view, ~p"/admin/metrics?range=24h")
  end

  # runs for jobs the coordinator saw, so the wait and the runtime are known
  defp seed_jobs do
    now = System.system_time(:millisecond)

    for {name, agent, host, type, wait, runtime} <- [
          {"ci-0", "agent_mac", "mac.local", "tart", 10_000, 60_000},
          {"ci-1", "agent_mac", "mac.local", "tart", 30_000, 120_000},
          {"ci-2", "agent_pve", "pve", "proxmox", 5_000, 30_000}
        ] do
      RunHistory.insert_job!(%{
        job_key: "github:#{name}",
        forge: "github",
        queued_at: now - 600_000,
        seen_at: now - 600_000,
        attempts: 1,
        outcome: "ran"
      })

      RunHistory.insert_run!(%{
        runner_name: name,
        agent_id: agent,
        hostname: host,
        agent_type: type,
        job_key: "github:#{name}",
        requested_at: now - 600_000 + wait,
        started_at: now - 600_000 + wait + 20_000,
        job_started_at: now - 300_000,
        finished_at: now - 300_000 + runtime,
        outcome: "completed"
      })
    end
  end

  test "CI timings count finished runs, at the percentile in the URL", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/metrics")
    # no samples is unknown, never zero
    assert has_element?(view, "#performance-count", "0 finished runs")
    assert has_element?(view, "#perf-queue [data-value]", "—")
    assert has_element?(view, "#comparison-empty")

    seed()
    seed_jobs()
    {:ok, view, _} = live(conn, ~p"/admin/metrics")

    # completed and failed runs both count; runs with no job have no wait
    assert has_element?(view, "#performance-count", "7 finished runs")
    assert has_element?(view, ~s|#percentile a[aria-current="true"]|, "P50")
    assert has_element?(view, "#perf-queue [data-value]", "10s")
    assert has_element?(view, "#perf-runner [data-value]", "30s")
    assert has_element?(view, "#perf-runtime [data-value]", "1m 0s")
    assert has_element?(view, "#perf-queue-chart[phx-hook=Spark][data-group=timings][tabindex]")

    view |> element("#percentile a", "P95") |> render_click()
    assert_patch(view, ~p"/admin/metrics?pct=p95")
    assert has_element?(view, "#perf-queue [data-value]", "30s")
    assert has_element?(view, "#perf-runtime [data-value]", "2m 0s")
  end

  test "the comparison sorts by any column, filters by provider, and keeps both in links", %{
    conn: conn
  } do
    seed()
    seed_jobs()

    order = fn view ->
      html = view |> element("#compare") |> render()
      {mac, _} = :binary.match(html, "compare-agent_mac")
      {pve, _} = :binary.match(html, "compare-agent_pve")
      if mac < pve, do: [:mac, :pve], else: [:pve, :mac]
    end

    {:ok, view, _} = live(conn, ~p"/admin/metrics")
    # most finished runs first
    assert order.(view) == [:mac, :pve]
    assert has_element?(view, "#compare-agent_mac", "6")
    assert has_element?(view, "#compare-agent_mac [data-metric=queue]", "10s")
    assert has_element?(view, "#compare th[aria-sort=descending] #sort-jobs")

    view |> element("#sort-agent") |> render_click()
    assert_patch(view, ~p"/admin/metrics?sort=agent")
    assert order.(view) == [:mac, :pve]

    view |> element("#sort-agent") |> render_click()
    assert_patch(view, ~p"/admin/metrics?#{[sort: "agent", dir: "desc"]}")
    assert order.(view) == [:pve, :mac]

    {:ok, view, _} = live(conn, ~p"/admin/metrics?#{[sort: "queue", dir: "asc", pct: "p95"]}")
    assert order.(view) == [:pve, :mac]
    assert has_element?(view, "#compare th[aria-sort=ascending] #sort-queue")
    # the agent page opens on the same range and percentile
    href = ~p"/admin/agents/agent_mac?#{[range: "7d", pct: "p95"]}"
    assert has_element?(view, ~s|#compare-agent_mac a[href="#{href}"]|)

    {:ok, view, _} = live(conn, ~p"/admin/metrics?provider=proxmox")
    assert has_element?(view, "#compare-agent_pve")
    refute has_element?(view, "#compare-agent_mac")
    assert has_element?(view, "#performance-count", "1 finished runs")
    assert has_element?(view, "#stat-runs", "1")

    # values the page doesn't know fall back
    {:ok, view, _} = live(conn, ~p"/admin/metrics?provider=nope&sort=load&dir=up&pct=p1")
    assert has_element?(view, "#compare-agent_mac")
    assert has_element?(view, "#compare th[aria-sort=descending] #sort-jobs")
    assert has_element?(view, ~s|#percentile a[aria-current="true"]|, "P50")
  end

  test "the agent page shows its last 7 days and the same timings", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac")
    assert has_element?(view, "#week #week-empty")

    seed()
    seed_jobs()
    {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac")
    assert has_element?(view, "#week", "Last 7 days")
    assert has_element?(view, "#week [data-status=warn]", "83.3%")
    assert has_element?(view, "#week", "1 failed: boot 1")
    # only this agent's runs, the same numbers as its comparison row
    assert has_element?(view, "#performance-count", "6 finished runs")
    assert has_element?(view, "#perf-queue [data-value]", "10s")
  end

  test "success status thresholds" do
    assert MetricsLive.success_status(nil) == :idle
    assert MetricsLive.success_status(95.0) == :ok
    assert MetricsLive.success_status(80.0) == :warn
    assert MetricsLive.success_status(79.9) == :bad
  end

  test "metrics needs a login" do
    conn = build_conn()
    assert {:error, {:redirect, %{to: "/admin/login"}}} = live(conn, ~p"/admin/metrics")
  end
end
