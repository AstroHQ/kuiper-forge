defmodule KuiperCoordinator.ImageUpdates.SchedulerTest do
  @moduledoc "The image-update scheduler sends to due agents only, once per due run."
  use KuiperCoordinator.DataCase, async: false

  alias KuiperCoordinator.ImageUpdates
  alias KuiperCoordinator.ImageUpdates.Scheduler

  @t0 ~U[2026-12-07 12:00:00.000000Z]

  setup do
    test = self()

    send_fun = fn id ->
      send(test, {:sent, id}) &&
        case id do
          "down" -> {:error, :not_connected}
          "busy" -> {:error, :busy}
          "silent" -> Process.sleep(:infinity)
          _ -> :ok
        end
    end

    name = :"sched_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Scheduler, name: name, interval_ms: nil, send: send_fun, send_timeout_ms: 300}
    )

    Ecto.Adapters.SQL.Sandbox.allow(KuiperCoordinator.Repo, self(), Process.whereis(name))
    %{name: name}
  end

  test "sends to due agents, skips the rest, and doesn't resend until the next interval", %{
    name: name
  } do
    {:ok, _} = ImageUpdates.put_schedule("a1", %{interval_hours: 1}, @t0)
    {:ok, _} = ImageUpdates.put_schedule("a2", %{interval_hours: 6}, @t0)
    {:ok, _} = ImageUpdates.put_schedule("off", %{interval_hours: 1, enabled: false}, @t0)

    at = DateTime.add(@t0, 1, :hour)
    assert Scheduler.tick(name, at) == [{"a1", :ok}]
    assert_received {:sent, "a1"}
    refute_received {:sent, _}

    assert Scheduler.tick(name, DateTime.add(at, 30, :minute)) == []
  end

  test "an agent that isn't connected isn't counted as run: it's tried again next tick", %{
    name: name
  } do
    {:ok, _} = ImageUpdates.put_schedule("down", %{interval_hours: 24}, @t0)
    at = DateTime.add(@t0, 24, :hour)
    assert Scheduler.tick(name, at) == [{"down", {:error, :not_connected}}]
    s = ImageUpdates.get_schedule("down")
    assert s.next_run_at == at
    assert is_nil(s.last_run_at)

    assert Scheduler.tick(name, DateTime.add(at, 1, :minute)) == [
             {"down", {:error, :not_connected}}
           ]
  end

  test "a silent agent times out without holding up the others or crashing tick", %{name: name} do
    {:ok, _} = ImageUpdates.put_schedule("silent", %{interval_hours: 1}, @t0)
    {:ok, _} = ImageUpdates.put_schedule("a1", %{interval_hours: 1}, @t0)
    at = DateTime.add(@t0, 1, :hour)
    result = Scheduler.tick(name, at) |> Enum.sort()
    assert result == [{"a1", :ok}, {"silent", {:error, :timeout}}]
    assert ImageUpdates.get_schedule("silent").next_run_at == at
    assert ImageUpdates.get_schedule("a1").next_run_at == DateTime.add(at, 1, :hour)
  end

  test "a busy agent isn't counted as run: it's tried again next tick", %{name: name} do
    {:ok, _} = ImageUpdates.put_schedule("busy", %{interval_hours: 6}, @t0)
    at = DateTime.add(@t0, 6, :hour)
    assert Scheduler.tick(name, at) == [{"busy", {:error, :busy}}]
    s = ImageUpdates.get_schedule("busy")
    assert s.next_run_at == at
    assert is_nil(s.last_run_at)
    assert Scheduler.tick(name, DateTime.add(at, 1, :minute)) == [{"busy", {:error, :busy}}]
  end
end
