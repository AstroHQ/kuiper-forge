defmodule KuiperCoordinatorWeb.Admin.JobsLiveTest do
  @moduledoc """
  The Jobs page: the run history's jobs with queued ones first, search and the status filter in
  the URL, and the drawer with a job's agent, runner, image and times.
  """
  use KuiperCoordinatorWeb.AdminLiveCase

  alias Cirunner.Agent.AgentStatus
  alias KuiperCoordinator.{Jobs, RunHistory}

  defp job!(key, attrs) do
    now = System.system_time(:millisecond)

    RunHistory.insert_job!(
      Map.merge(
        %{
          job_key: key,
          forge: "github",
          repository: "astro/app",
          workflow_name: "CI",
          job_name: key,
          labels: ["self-hosted", "linux", "x64"],
          queued_at: now - 600_000,
          seen_at: now - 600_000,
          attempts: 1
        },
        attrs
      )
    )
  end

  defp seed do
    now = System.system_time(:millisecond)
    agent!("agent_lin", %{agent_type: "libvirt", hostname: "linux-01"})

    job!("github:done", %{
      started_at: now - 500_000,
      completed_at: now - 400_000,
      outcome: "ran",
      conclusion: "success",
      runner_name: "lin-1"
    })

    job!("github:bad", %{
      started_at: now - 300_000,
      completed_at: now - 250_000,
      outcome: "ran",
      conclusion: "failure"
    })

    job!("github:live", %{started_at: now - 60_000, seen_at: now - 120_000})

    RunHistory.insert_run!(%{
      runner_name: "lin-1",
      agent_id: "agent_lin",
      hostname: "linux-01",
      agent_type: "libvirt",
      job_key: "github:done",
      image: "ubuntu-24.04",
      requested_at: now - 590_000,
      acked_at: now - 589_000,
      started_at: now - 560_000,
      job_started_at: now - 500_000,
      finished_at: now - 400_000,
      outcome: "completed"
    })

    # a job in the queue: its history row and its pending row
    {:ok, :inserted} =
      Jobs.add_pending(%{
        job_key: "github:wait",
        forge: "github",
        job_labels: ["self-hosted", "macos", "arm64"],
        agent_labels: ["self-hosted", "macos", "arm64"],
        runner_scope: {:org, "astro"},
        repository: "astro/luna",
        workflow_name: "CI",
        job_name: "sign",
        queued_at: DateTime.add(DateTime.utc_now(), -30, :second)
      })
  end

  test "an empty history says so", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/jobs")
    assert has_element?(view, "#jobs-empty", "No jobs yet")
    assert has_element?(view, ~s|#admin-nav a[aria-current="page"]|, "Jobs")
  end

  test "queued jobs first with their reason, then running, then the rest", %{conn: conn} do
    seed()
    connect!("agent_lin", %AgentStatus{labels: ["self-hosted", "linux", "x64"], max_vms: 2})
    {:ok, view, _} = live(conn, ~p"/admin/jobs")

    assert has_element?(view, "#job-count", "4")
    html = view |> element("#jobs") |> render()
    at = fn key -> html |> :binary.match(~s|id="job-github:#{key}"|) |> elem(0) end
    assert at.("wait") < at.("live")
    assert at.("live") < at.("bad")
    assert at.("bad") < at.("done")

    assert has_element?(view, "#job-github\\:wait[data-status=queued]", "No macOS arm64 agent")
    assert has_element?(view, "#job-github\\:wait", "luna")
    assert has_element?(view, "#job-github\\:live[data-status=running]", "Running")
    assert has_element?(view, "#job-github\\:bad[data-status=failed]", "Failed")
    assert has_element?(view, "#job-github\\:done[data-status=completed]", "linux-01")
    assert has_element?(view, "#job-github\\:done", "Linux x86_64")
  end

  test "search and status filter in the database and stay in the URL", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/jobs")

    view |> form("#job-filter", %{"status" => "failed"}) |> render_change()
    assert_patch(view, ~p"/admin/jobs?status=failed")
    assert has_element?(view, "#job-github\\:bad")
    refute has_element?(view, "#job-github\\:done")

    view |> form("#job-filter", %{"status" => "", "q" => "LUNA"}) |> render_change()
    assert_patch(view, ~p"/admin/jobs?q=LUNA")
    assert has_element?(view, "#job-github\\:wait")
    refute has_element?(view, "#job-github\\:bad")

    # a % is text, not a wildcard
    {:ok, view, _} = live(conn, ~p"/admin/jobs?#{[q: "%"]}")
    assert has_element?(view, "#jobs-empty", "No jobs match")

    {:ok, view, _} = live(conn, ~p"/admin/jobs?status=bogus")
    assert has_element?(view, "#job-count", "4")
  end

  test "a started job is running until its completion, and a skipped one isn't a failure", %{
    conn: conn
  } do
    seed()
    # as the webhooks leave them: job_started says ran, forgejo's skip is a conclusion
    RunHistory.job_seen(%{job_key: "github:going"})
    RunHistory.job_started("github:going", "lin-2", DateTime.utc_now())
    RunHistory.job_seen(%{job_key: "forgejo:skip"})
    RunHistory.job_completed("forgejo:skip", "skipped", DateTime.utc_now())

    shown = fn status ->
      {:ok, view, _} = live(conn, ~p"/admin/jobs?#{[status: status]}")

      for key <- ~w(github:going forgejo:skip github:live github:done github:bad),
          has_element?(view, "#job-" <> String.replace(key, ":", "\\:")),
          do: key
    end

    assert shown.("running") == ~w(github:going github:live)
    assert shown.("completed") == ~w(github:done)
    assert shown.("failed") == ~w(github:bad)
    assert shown.("skipped") == ~w(forgejo:skip)

    {:ok, view, _} = live(conn, ~p"/admin/jobs")
    assert has_element?(view, "#job-github\\:going[data-status=running]", "Running")
    assert has_element?(view, "#job-forgejo\\:skip[data-status=skipped]", "Skipped")
  end

  test "a row opens the drawer with the job's agent, runner, image and times", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/jobs?status=completed")

    view |> element("#job-github\\:done") |> render_click()
    assert_patch(view, ~p"/admin/jobs?#{[status: "completed", job: "github:done"]}")

    assert has_element?(view, "#job-drawer[role=dialog][aria-modal=true]")
    assert has_element?(view, "#job-drawer-status", "Completed")
    assert has_element?(view, ~s|#job-drawer-facts a[href="/admin/agents/agent_lin"]|, "linux-01")
    assert has_element?(view, "#job-drawer-facts", "ubuntu-24.04")
    assert has_element?(view, "#job-drawer-facts", "lin-1")
    assert has_element?(view, "#job-drawer-facts", "1m 40s")

    events = view |> element("#job-drawer-events") |> render()

    order =
      for text <- [
            "Seen by",
            "requested on linux-01",
            "Runner online",
            "Job started on",
            "Job finished: success"
          ],
          do: events |> :binary.match(text) |> elem(0)

    assert order == Enum.sort(order)

    # closing keeps the filter
    view |> element("#job-drawer-close") |> render_click()
    assert_patch(view, ~p"/admin/jobs?status=completed")
    refute has_element?(view, "#job-drawer")

    # a link to a job that's gone says so
    {:ok, view, _} = live(conn, ~p"/admin/jobs?#{[job: "github:nope"]}")
    assert has_element?(view, "#job-drawer-missing")
  end

  test "jobs needs a login" do
    assert {:error, {:redirect, %{to: "/admin/login"}}} = live(build_conn(), ~p"/admin/jobs")
  end
end
