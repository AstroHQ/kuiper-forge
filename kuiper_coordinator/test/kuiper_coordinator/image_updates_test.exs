defmodule KuiperCoordinator.ImageUpdatesTest do
  @moduledoc "Image-update schedules (#47): next run, due, and one catch-up run after downtime."
  use KuiperCoordinator.DataCase, async: true

  alias KuiperCoordinator.ImageUpdates

  @t0 ~U[2026-12-07 12:00:00.000000Z]

  test "a new schedule runs an interval from now" do
    {:ok, s} = ImageUpdates.put_schedule("a1", %{"interval_hours" => "6"}, @t0)
    assert s.enabled
    assert s.next_run_at == DateTime.add(@t0, 6, :hour)
    assert ImageUpdates.due(DateTime.add(@t0, 5, :hour)) == []
    assert [%{agent_id: "a1"}] = ImageUpdates.due(DateTime.add(@t0, 6, :hour))
  end

  test "switching off clears the next run; switching on sets it again" do
    {:ok, _} = ImageUpdates.put_schedule("a1", %{interval_hours: 1}, @t0)
    {:ok, off} = ImageUpdates.put_schedule("a1", %{enabled: false}, @t0)
    assert off.next_run_at == nil
    assert ImageUpdates.due(DateTime.add(@t0, 48, :hour)) == []

    later = DateTime.add(@t0, 10, :hour)
    {:ok, on} = ImageUpdates.put_schedule("a1", %{enabled: true}, later)
    assert on.next_run_at == DateTime.add(later, 1, :hour)
  end

  test "saving an unchanged schedule keeps its next run" do
    {:ok, s} = ImageUpdates.put_schedule("a1", %{interval_hours: 2}, @t0)

    {:ok, same} =
      ImageUpdates.put_schedule("a1", %{interval_hours: 2}, DateTime.add(@t0, 1, :hour))

    assert same.next_run_at == s.next_run_at
  end

  test "rejects intervals under an hour or over 30 days" do
    assert {:error, _} = ImageUpdates.put_schedule("a1", %{interval_hours: 0}, @t0)
    assert {:error, _} = ImageUpdates.put_schedule("a1", %{interval_hours: 24 * 31}, @t0)
  end

  test "an enabled schedule with an empty interval is an invalid changeset, not a crash" do
    assert {:error, cs} =
             ImageUpdates.put_schedule("a1", %{"enabled" => "true", "interval_hours" => ""}, @t0)

    assert %{interval_hours: ["can't be blank"]} = errors_on(cs)
    assert ImageUpdates.get_schedule("a1") == nil
  end

  test "a run after downtime moves the next run an interval past now, not past the missed one" do
    {:ok, s} = ImageUpdates.put_schedule("a1", %{interval_hours: 1}, @t0)
    late = DateTime.add(@t0, 5, :hour)
    {:ok, ran} = ImageUpdates.mark_run(s, late)
    assert ran.last_run_at == late
    assert ran.next_run_at == DateTime.add(late, 1, :hour)
    assert ImageUpdates.due(late) == []
  end
end
