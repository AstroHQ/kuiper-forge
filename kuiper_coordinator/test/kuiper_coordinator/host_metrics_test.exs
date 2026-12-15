defmodule KuiperCoordinator.HostMetricsTest do
  use KuiperCoordinator.DataCase, async: false

  alias Cirunner.Agent.{AgentStatus, HostMetrics}
  alias KuiperCoordinator.HostMetrics, as: Host
  alias KuiperCoordinator.HostMetrics.Sample
  alias KuiperCoordinator.Repo

  @gb 1_000_000_000

  defp reading(attrs \\ %{}) do
    struct(
      %HostMetrics{
        sampled_at_ms: 1_000,
        cpu_cores: 8,
        cpu_usage: 0.5,
        memory_used_bytes: 4 * @gb,
        memory_total_bytes: 16 * @gb,
        storage_used_bytes: 100 * @gb,
        storage_total_bytes: 400 * @gb,
        cpu_model: "Apple M2 Ultra",
        arch: "arm64"
      },
      attrs
    )
  end

  defp status(attrs \\ %{}), do: %AgentStatus{host: reading(attrs)}

  describe "view/1" do
    test "a reading as percentages and sizes" do
      v = Host.view(reading())
      assert v.cpu == 0.5 and v.cores == 8
      assert v.memory == %{used: 4 * @gb, total: 16 * @gb}
      assert {v.model, v.arch} == {"Apple M2 Ultra", "arm64"}
      assert Host.pct(v, :cpu) == 50.0
      assert Host.pct(v, :memory) == 25.0
      assert Host.pct(v, :storage) == 25.0
    end

    test "no reading is nil, and so are its percentages" do
      assert Host.view(nil) == nil
      assert Host.pct(nil, :cpu) == nil
    end

    test "what the agent couldn't tell is nil, not zero" do
      v =
        Host.view(
          reading(%{
            cpu_usage: nil,
            cpu_cores: 0,
            memory_total_bytes: 0,
            memory_used_bytes: 0,
            cpu_model: "  ",
            arch: ""
          })
        )

      assert {v.cpu, v.cores, v.memory, v.model, v.arch} == {nil, nil, nil, nil, nil}
      assert Host.pct(v, :cpu) == nil
      assert Host.pct(v, :memory) == nil
      assert Host.pct(v, :storage) == 25.0
    end

    test "values no machine has are dropped or cut, so the database always takes them" do
      v =
        Host.view(
          reading(%{
            # how a NaN decodes
            cpu_usage: :nan,
            cpu_cores: 4_000_000_000,
            memory_total_bytes: 18_446_744_073_709_551_615,
            storage_used_bytes: 900 * @gb,
            cpu_model: String.duplicate("x", 300) <> <<0xFF>>
          })
        )

      assert {v.cpu, v.cores, v.memory} == {nil, nil, nil}
      assert v.storage == %{used: 400 * @gb, total: 400 * @gb}
      assert String.length(v.model) == 100

      assert Host.view(reading(%{cpu_usage: 7.5})).cpu == 1.0
    end
  end

  describe "total/1" do
    test "weights CPU by cores and sizes by capacity" do
      small = Host.view(reading(%{cpu_cores: 2, cpu_usage: 1.0}))

      big =
        Host.view(
          reading(%{cpu_cores: 6, cpu_usage: 0.0, memory_used_bytes: 16 * @gb, cpu_model: ""})
        )

      t = Host.total([small, big, nil])
      assert t.reporting == 2
      assert t.cpu == %{pct: 25.0, cores: 8}
      assert t.memory == %{pct: 62.5, used: 20 * @gb, total: 32 * @gb}
      assert t.storage.pct == 25.0
    end

    test "a figure no host gave is nil" do
      t = Host.total([Host.view(reading(%{cpu_usage: nil, storage_total_bytes: 0}))])
      assert {t.reporting, t.cpu, t.storage} == {1, nil, nil}
      assert t.memory.pct == 25.0

      assert Host.total([]) == %{reporting: 0, cpu: nil, memory: nil, storage: nil}
    end
  end

  describe "record/3" do
    test "stores a sample once, however often the status repeats it" do
      assert :ok = Host.record("a1", status(), 50_000)
      assert :ok = Host.record("a1", status(), 80_000)
      assert [%Sample{at: 50_000, sampled_at: 1_000} = s] = Repo.all(Sample)
      assert {s.cpu_usage, s.cpu_cores} == {0.5, 8}
      assert {s.memory_used, s.memory_total} == {4 * @gb, 16 * @gb}

      assert :ok = Host.record("a1", status(%{sampled_at_ms: 61_000}), 110_000)
      assert :ok = Host.record("a2", status(), 110_000)
      assert Repo.aggregate(Sample, :count) == 3
    end

    test "a status without a host stores nothing" do
      assert :ok = Host.record("a1", %AgentStatus{})
      assert Repo.all(Sample) == []
    end

    test "unknown figures are stored as null" do
      Host.record("a1", status(%{cpu_usage: nil, storage_total_bytes: 0}), 1)
      assert [%Sample{cpu_usage: nil, storage_used: nil, storage_total: nil}] = Repo.all(Sample)
    end
  end

  describe "series/4" do
    test "one percentage per step, hosts weighted, nil where nothing reported" do
      # 4 steps of 1000 ms from 10_000
      Host.record("a1", status(%{sampled_at_ms: 1, cpu_usage: 0.2}), 10_100)
      Host.record("a1", status(%{sampled_at_ms: 2, cpu_usage: 0.4}), 10_900)
      Host.record("a2", status(%{sampled_at_ms: 1, cpu_usage: 0.9, cpu_cores: 24}), 10_500)
      Host.record("a1", status(%{sampled_at_ms: 3, cpu_usage: 1.0}), 14_000)
      Host.record("a1", status(%{sampled_at_ms: 4}), 9_000)

      s = Host.series(10_000, 14_000, :all, 4)
      assert s.times == [10_000, 11_000, 12_000, 13_000]
      assert s.bucket_ms == 1000

      # a1 averages 0.3 on 8 cores, a2 0.9 on 24: (2.4 + 21.6) / 32. The sample at `now`
      # itself belongs to the last step
      assert s.cpu == [75.0, nil, nil, 100.0]
      assert s.memory == [25.0, nil, nil, 25.0]
      assert s.storage == [25.0, nil, nil, 25.0]

      assert Host.series(10_000, 14_000, ["a1"], 4).cpu == [30.0, nil, nil, 100.0]
      assert Host.series(10_000, 14_000, [], 4).cpu == [nil, nil, nil, nil]
    end

    test "a host that left a figure out doesn't count toward it" do
      Host.record("a1", status(%{cpu_usage: nil, memory_total_bytes: 0}), 10_100)
      Host.record("a2", status(%{cpu_usage: 0.4}), 10_200)

      s = Host.series(10_000, 12_000, :all, 2)
      assert hd(s.cpu) == 40.0
      assert hd(s.memory) == 25.0
    end
  end

  test "prune_expired/1 drops samples past the retention" do
    day = 86_400_000
    now = 100 * day
    Host.record("a1", status(%{sampled_at_ms: 1}), now - (Host.retention_days() + 1) * day)
    Host.record("a1", status(%{sampled_at_ms: 2}), now - day)

    assert Host.prune_expired(now) == 1
    assert [%Sample{sampled_at: 2}] = Repo.all(Sample)
  end

  test "sizes read the way hardware is sold" do
    assert Host.fmt_bytes(128 * 1024 ** 3, :memory) == "128 GB"
    assert Host.fmt_bytes(98 * 1024 ** 3, :memory) == "98 GB"
    assert Host.fmt_bytes(8 * 1024 ** 3 + 512 * 1024 ** 2, :memory) == "8.5 GB"
    assert Host.fmt_bytes(2_000_000_000_000, :storage) == "2 TB"
    assert Host.fmt_bytes(1_570_000_000_000, :storage) == "1.57 TB"
    assert Host.fmt_bytes(494_384_795_648, :storage) == "494 GB"
    assert Host.fmt_bytes(512_000_000, :storage) == "512 MB"
    assert Host.fmt_pct(62.5) == "63%"
    assert Host.fmt_pct(nil) == "—"
  end
end
