defmodule KuiperCoordinator.HostMetrics do
  @moduledoc """
  CPU, memory and storage of the agents' hosts, as they report them in `AgentStatus.host`.

  What a host is doing now comes from its live connection (`current/1`), so an agent that is
  offline, predates the field or can't read its host has no figures, and nothing old stands in
  for them. Each new sample is also stored (`record/3`) for the charts (`series/4`) and kept
  for `retention_days/0`.

  Together, hosts are weighted by what they have: CPU by cores, memory and storage by size.
  """
  import Ecto.Query

  alias Cirunner.Agent.AgentStatus
  alias Cirunner.Agent.HostMetrics, as: Reading
  alias KuiperCoordinator.{AgentRegistry, Repo}
  alias KuiperCoordinator.HostMetrics.Sample

  @points 60
  @default_retention_days 14
  @day 86_400_000

  # bigger than any real machine, and small enough for the columns
  @max_bytes 1_000_000_000_000_000_000
  @max_cores 100_000
  @max_text 100

  @kinds [:cpu, :memory, :storage]

  def kinds, do: @kinds

  ## what an agent reports

  @doc """
  A reading as the pages use it: `cpu` 0 to 1, `memory` and `storage` as `%{used:, total:}` in
  bytes, nil for whatever the agent couldn't tell. Nil without a reading.
  """
  def view(%Reading{} = r) do
    %{
      sampled_at: r.sampled_at_ms,
      cpu: ratio(r.cpu_usage),
      cores: count(r.cpu_cores),
      memory: usage(r.memory_used_bytes, r.memory_total_bytes),
      storage: usage(r.storage_used_bytes, r.storage_total_bytes),
      model: text(r.cpu_model),
      arch: text(r.arch)
    }
  end

  def view(_none), do: nil

  # a NaN or an infinity arrives as an atom
  defp ratio(v) when is_float(v), do: v |> max(0.0) |> min(1.0)
  defp ratio(_), do: nil

  defp count(n) when is_integer(n) and n > 0 and n <= @max_cores, do: n
  defp count(_), do: nil

  defp usage(used, total)
       when is_integer(used) and is_integer(total) and total > 0 and total <= @max_bytes,
       do: %{used: used |> max(0) |> min(total), total: total}

  defp usage(_, _), do: nil

  defp text(s) when is_binary(s) do
    case s |> String.replace_invalid("") |> String.trim() |> String.slice(0, @max_text) do
      "" -> nil
      s -> s
    end
  end

  defp text(_), do: nil

  @doc "Percent in use, 0 to 100, of `:cpu`, `:memory` or `:storage`. Nil when the view lacks it."
  def pct(nil, _kind), do: nil
  def pct(%{cpu: nil}, :cpu), do: nil
  def pct(%{cpu: cpu}, :cpu), do: cpu * 100
  def pct(view, kind) when kind in [:memory, :storage], do: used_pct(Map.fetch!(view, kind))

  defp used_pct(nil), do: nil
  defp used_pct(%{used: used, total: total}), do: 100 * used / total

  @doc """
  The connected agents' current readings as `%{agent_id => view}`, for `agent_ids` or `:all`.
  """
  def current(agent_ids \\ :all) do
    for %{agent_id: id, status: %AgentStatus{host: %Reading{} = r}} <- AgentRegistry.list(),
        agent_ids == :all or id in agent_ids,
        into: %{},
        do: {id, view(r)}
  end

  @doc """
  Readings added up: `%{reporting:, cpu: %{pct:, cores:}, memory: %{pct:, used:, total:},
  storage: ...}`. A figure no host gave is nil.
  """
  def total(views) do
    views = Enum.reject(views, &is_nil/1)
    cpus = for %{cpu: cpu} = v when cpu != nil <- views, do: {cpu, v.cores || 1}

    %{
      reporting: length(views),
      cpu:
        if cpus != [] do
          cores = cpus |> Enum.map(&elem(&1, 1)) |> Enum.sum()
          %{pct: 100 * Enum.sum(for({cpu, n} <- cpus, do: cpu * n)) / cores, cores: cores}
        end,
      memory: sum_usage(for(%{memory: m} when m != nil <- views, do: m)),
      storage: sum_usage(for(%{storage: s} when s != nil <- views, do: s))
    }
  end

  defp sum_usage([]), do: nil

  defp sum_usage(usages) do
    used = usages |> Enum.map(& &1.used) |> Enum.sum()
    total = usages |> Enum.map(& &1.total) |> Enum.sum()
    %{pct: 100 * used / total, used: used, total: total}
  end

  ## history

  @doc """
  Stores the status's host sample. The same sample comes with every status until the agent
  takes its next one, and a sample already stored is left alone. Always `:ok`.
  """
  def record(agent_id, status, now_ms \\ System.os_time(:millisecond))

  def record(agent_id, %AgentStatus{host: %Reading{} = r}, now_ms) do
    v = view(r)

    row = %{
      agent_id: agent_id,
      sampled_at: r.sampled_at_ms,
      at: now_ms,
      cpu_usage: v.cpu,
      cpu_cores: v.cores,
      memory_used: v.memory && v.memory.used,
      memory_total: v.memory && v.memory.total,
      storage_used: v.storage && v.storage.used,
      storage_total: v.storage && v.storage.total
    }

    Repo.insert_all(Sample, [row], on_conflict: :nothing)
    :ok
  end

  def record(_agent_id, _status, _now_ms), do: :ok

  @doc """
  Percent in use from `since` to `now` in `points` steps: `%{times:, bucket_ms:, cpu:, memory:,
  storage:}`, each a list with nil where no host reported. For `agent_ids` or `:all`.
  `kept_days` is the retention when `since` is before it, so the start of the range is pruned.
  """
  def series(since, now, agent_ids \\ :all, points \\ @points) do
    size = max(div(now - since, points), 1)

    query =
      from s in Sample,
        where: s.at >= ^since and s.at <= ^now,
        group_by: [s.agent_id, selected_as(:bucket)],
        select: %{
          bucket:
            selected_as(
              fragment(
                "LEAST((? - ?) / ?, ?)",
                s.at,
                type(^since, :integer),
                type(^size, :integer),
                type(^(points - 1), :integer)
              ),
              :bucket
            ),
          cpu: avg(s.cpu_usage),
          cores: max(s.cpu_cores),
          memory_used: type(avg(s.memory_used), :float),
          memory_total: max(s.memory_total),
          storage_used: type(avg(s.storage_used), :float),
          storage_total: max(s.storage_total)
        }

    query = if agent_ids == :all, do: query, else: where(query, [s], s.agent_id in ^agent_ids)
    by_bucket = query |> Repo.all() |> Enum.group_by(& &1.bucket)
    rows = for i <- 0..(points - 1), do: Map.get(by_bucket, i, [])

    %{
      times: for(i <- 0..(points - 1), do: since + i * size),
      bucket_ms: size,
      kept_days: if(now - since > retention_days() * @day, do: retention_days()),
      cpu: Enum.map(rows, &cpu_pct/1),
      memory: Enum.map(rows, &used_pct(&1, :memory_used, :memory_total)),
      storage: Enum.map(rows, &used_pct(&1, :storage_used, :storage_total))
    }
  end

  defp cpu_pct(rows) do
    case for(%{cpu: cpu} = r when cpu != nil <- rows, do: {cpu, r.cores || 1}) do
      [] ->
        nil

      cpus ->
        cores = cpus |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        Float.round(100 * Enum.sum(for({cpu, n} <- cpus, do: cpu * n)) / cores, 1)
    end
  end

  defp used_pct(rows, used, total) do
    case for(r <- rows, r[total] != nil, r[used] != nil, do: {r[used], r[total]}) do
      [] ->
        nil

      pairs ->
        totals = pairs |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        Float.round(100 * (pairs |> Enum.map(&elem(&1, 0)) |> Enum.sum()) / totals, 1)
    end
  end

  @doc "Days of samples kept (`config :kuiper_coordinator, :metrics, host_retention_days:`)."
  def retention_days do
    Application.get_env(:kuiper_coordinator, :metrics, [])
    |> Keyword.get(:host_retention_days, @default_retention_days)
  end

  @doc "Deletes samples older than `retention_days/0` (the hourly janitor); returns the count."
  def prune_expired(now_ms \\ System.os_time(:millisecond)) do
    cutoff = now_ms - retention_days() * @day
    {count, _} = Repo.delete_all(from(s in Sample, where: s.at < ^cutoff))
    count
  end

  ## formatting

  @doc "`63%`, and a dash for none."
  def fmt_pct(nil), do: "—"
  def fmt_pct(pct), do: "#{round(pct)}%"

  @doc """
  A size as hardware is sold: `:memory` in units of 1024 (`128 GB`), `:storage` in units of
  1000 (`2 TB`).
  """
  def fmt_bytes(bytes, :memory), do: fmt_size(bytes, 1024)
  def fmt_bytes(bytes, :storage), do: fmt_size(bytes, 1000)

  defp fmt_size(bytes, base) do
    {value, unit} =
      Enum.find_value(
        [{4, "TB"}, {3, "GB"}, {2, "MB"}],
        {bytes / base, "KB"},
        fn {power, unit} ->
          size = base ** power
          if bytes >= size, do: {bytes / size, unit}
        end
      )

    digits =
      cond do
        unit == "TB" -> 2
        value < 10 -> 1
        true -> 0
      end

    number = value |> Float.round(digits) |> :erlang.float_to_binary(decimals: digits)
    "#{trim_zeros(number)} #{unit}"
  end

  defp trim_zeros(number) do
    if String.contains?(number, "."),
      do: number |> String.trim_trailing("0") |> String.trim_trailing("."),
      else: number
  end
end
