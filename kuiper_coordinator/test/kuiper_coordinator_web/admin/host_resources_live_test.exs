defmodule KuiperCoordinatorWeb.Admin.HostResourcesLiveTest do
  @moduledoc "Host CPU, memory and storage on the metrics page and the agent page."
  use KuiperCoordinatorWeb.AdminLiveCase

  alias Cirunner.Agent.{AgentStatus, HostMetrics}
  alias KuiperCoordinator.HostMetrics, as: Host

  @gib 1024 ** 3
  @gb 1_000_000_000

  defp status(attrs) do
    %AgentStatus{
      host:
        struct(
          %HostMetrics{
            sampled_at_ms: 1,
            cpu_cores: 24,
            cpu_usage: 0.81,
            memory_used_bytes: 98 * @gib,
            memory_total_bytes: 128 * @gib,
            storage_used_bytes: 1_570 * @gb,
            storage_total_bytes: 2_000 * @gb,
            cpu_model: "Apple M2 Ultra",
            arch: "arm64"
          },
          attrs
        )
    }
  end

  # a studio that is busy, and a small box with a full disk
  defp fleet do
    agent!("agent_studio", %{hostname: "mac-studio-02"})
    agent!("agent_linux", %{hostname: "linux-02", agent_type: "libvirt"})
    agent!("agent_old", %{hostname: "mac-mini-old"})

    studio = status(%{})

    linux =
      status(%{
        cpu_cores: 8,
        cpu_usage: 0.09,
        memory_used_bytes: 6 * @gib,
        memory_total_bytes: 32 * @gib,
        storage_used_bytes: 500 * @gb,
        storage_total_bytes: 500 * @gb,
        cpu_model: "AMD Ryzen 7",
        arch: "x86_64"
      })

    connect!("agent_studio", studio)
    connect!("agent_linux", linux)
    # predates host metrics
    connect!("agent_old", %AgentStatus{})

    now = System.os_time(:millisecond)
    Host.record("agent_studio", studio, now - 120_000)
    Host.record("agent_linux", linux, now - 120_000)
  end

  describe "metrics page" do
    test "says so when no agent reports its host", %{conn: conn} do
      agent!("agent_old")
      connect!("agent_old", %AgentStatus{})

      {:ok, view, _} = live(conn, ~p"/admin/metrics")
      assert has_element?(view, "#host-resources #host-empty", "No host metrics")
      assert has_element?(view, "#host-reporting", "0 agents reporting")
      refute has_element?(view, "#host-cpu")
    end

    test "adds the hosts up, weighted by what each has", %{conn: conn} do
      fleet()
      {:ok, view, _} = live(conn, ~p"/admin/metrics?range=1h")

      assert has_element?(view, "#host-reporting", "2 agents reporting")
      # (0.81 * 24 + 0.09 * 8) / 32
      assert has_element?(view, "#host-cpu [data-value]", "63%")
      assert has_element?(view, "#host-cpu [data-detail]", "32 cores")
      assert has_element?(view, "#host-memory [data-value]", "65%")
      assert has_element?(view, "#host-memory [data-detail]", "104 GB / 160 GB")
      assert has_element?(view, "#host-storage [data-value]", "83%")
      assert has_element?(view, "#host-storage [data-detail]", "2.07 TB / 2.5 TB")
      refute has_element?(view, "#host-storage [data-value].text-error")

      [data] =
        view
        |> element("#host-cpu-chart")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#host-cpu-chart")
        |> LazyHTML.attribute("data-chart")

      %{"unit" => "pct", "series" => [%{"data" => points}]} = Jason.decode!(data)
      assert length(points) == 60
      assert Enum.reject(points, &is_nil/1) == [63.0]
    end

    test "the comparison has each host's figures, sorts by them, and marks a full one", %{
      conn: conn
    } do
      fleet()
      {:ok, view, _} = live(conn, ~p"/admin/metrics?sort=storage")

      # no runs finished, and the hosts that report are listed all the same
      assert has_element?(view, "#compare-agent_studio [data-resource=cpu]", "81%")
      assert has_element?(view, "#compare-agent_studio [data-resource=memory]", "77%")
      assert has_element?(view, "#compare-agent_studio [data-resource=storage]", "79%")
      assert has_element?(view, "#compare-agent_linux [data-resource=storage].text-error", "100%")
      refute has_element?(view, "#compare-agent_studio .text-error")
      refute has_element?(view, "#compare-agent_old")
      assert has_element?(view, "#compare th[aria-sort=descending] #sort-storage")

      html = view |> element("#compare") |> render()
      {linux, _} = :binary.match(html, "compare-agent_linux")
      {studio, _} = :binary.match(html, "compare-agent_studio")
      assert linux < studio

      view |> element("#sort-cpu") |> render_click()
      assert_patch(view, ~p"/admin/metrics?sort=cpu")
      html = view |> element("#compare") |> render()
      {linux, _} = :binary.match(html, "compare-agent_linux")
      {studio, _} = :binary.match(html, "compare-agent_studio")
      assert studio < linux
    end

    test "a provider's hosts only", %{conn: conn} do
      fleet()
      {:ok, view, _} = live(conn, ~p"/admin/metrics?provider=libvirt")

      assert has_element?(view, "#host-reporting", "1 agent reporting")
      assert has_element?(view, "#host-cpu [data-value]", "9%")
      assert has_element?(view, "#host-cpu [data-detail]", "8 cores")
      assert has_element?(view, "#host-storage [data-value].text-error", "100%")
      assert has_element?(view, "#compare-agent_linux")
      refute has_element?(view, "#compare-agent_studio")
    end

    test "a range longer than the samples are kept says where the charts start", %{conn: conn} do
      fleet()
      {:ok, view, _} = live(conn, ~p"/admin/metrics?range=7d")
      refute has_element?(view, "#host-kept")

      {:ok, view, _} = live(conn, ~p"/admin/metrics?range=30d")
      assert has_element?(view, "#host-kept", "14 days")
    end
  end

  describe "agent page" do
    test "shows the host's figures, its heartbeat and the chip", %{conn: conn} do
      fleet()
      # as the agent's first status would
      KuiperCoordinator.Agents.sync_metadata(
        "agent_studio",
        [],
        2,
        "0.9.0",
        Host.view(status(%{}).host)
      )

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_studio")
      assert has_element?(view, "#agent-kind", "Tart · Apple M2 Ultra · arm64")
      assert has_element?(view, "#agent-heartbeat", "Heartbeat · just now")
      assert has_element?(view, "#host-cpu [data-value]", "81%")
      assert has_element?(view, "#host-cpu [data-detail]", "24 cores")
      assert has_element?(view, "#host-memory [data-detail]", "98 GB / 128 GB")
      assert has_element?(view, "#host-storage [data-detail]", "1.57 TB / 2 TB")
    end

    test "an agent that doesn't report its host says so", %{conn: conn} do
      fleet()
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_old")
      assert has_element?(view, "#host-empty")
      assert has_element?(view, "#agent-heartbeat", "Heartbeat")
    end

    test "offline: no current figures, the history and the chip stay", %{conn: conn} do
      agent!("agent_gone", %{hostname: "mac-gone", cpu_model: "Apple M4", arch: "arm64"})
      Host.record("agent_gone", status(%{}), System.os_time(:millisecond) - 600_000)

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_gone?range=1h")
      assert has_element?(view, "#agent-kind", "Tart · Apple M4 · arm64")
      assert has_element?(view, "#agent-heartbeat", "Offline")
      assert has_element?(view, "#host-cpu [data-value]", "—")
      assert has_element?(view, "#host-cpu [data-detail]", "Not reported")
      assert has_element?(view, "#host-cpu-chart")
      refute has_element?(view, "#host-empty")
    end
  end
end
