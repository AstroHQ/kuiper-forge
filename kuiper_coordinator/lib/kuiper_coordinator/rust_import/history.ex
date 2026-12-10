defmodule KuiperCoordinator.RustImport.History do
  @moduledoc """
  Copies a Rust coordinator's history into Phoenix: agent logs, agent failures and the run
  history behind the metrics page (`runner_runs`, `job_runs`).

  Rows are read in chunks and matched by key (log line: agent, ts, seq; failure: id; run: runner
  name; job: job key). A row Phoenix already has is left as it is, so a rerun only adds what is
  new on the Rust side. Rows past Phoenix's own retention aren't copied, since the janitor would
  delete them within the hour.

  A dry run does the same reads and counts, and writes nothing.
  """
  import Ecto.Query
  import KuiperCoordinator.RustImport.Value

  alias KuiperCoordinator.{AgentFailures, Agents, Repo, RunHistory}
  alias KuiperCoordinator.AgentFailures.Failure
  alias KuiperCoordinator.Agents.LogLine
  alias KuiperCoordinator.RunHistory.{JobRun, RunnerRun}
  alias KuiperCoordinator.RustImport.Source

  @chunk 500

  # Phoenix's `:string` columns are varchar(255), Rust's are TEXT; one long job name would fail the import
  @max_string 255

  @type tally :: %{
          kind: atom(),
          new: non_neg_integer(),
          unchanged: non_neg_integer(),
          skipped: non_neg_integer(),
          notes: [String.t()]
        }

  @doc "Copies each history table the Rust database has. Returns a tally per table."
  @spec copy(Source.t(), boolean()) :: [tally()]
  def copy(source, dry_run) do
    tables = Source.tables(source)

    for {table, fun} <- [
          {"agent_logs", &logs/2},
          {"agent_failures", &failures/2},
          {"runner_runs", &runner_runs/2},
          {"job_runs", &job_runs/2}
        ],
        MapSet.member?(tables, table),
        do: fun.(source, dry_run)
  end

  defp logs(source, dry_run) do
    now = System.os_time(:microsecond)
    days = Agents.log_retention_days()
    cutoff = now - days * 86_400_000_000

    # Phoenix caps an agent's lines by row id, oldest id first. a rerun must not bring back lines
    # older than the ones Phoenix holds: they'd get the newest ids and push the real newest out
    newest =
      Repo.all(from(l in LogLine, group_by: l.agent_id, select: {l.agent_id, max(l.ts)}))
      |> Map.new()

    tally =
      copy_rows(
        source,
        "SELECT agent_id, ts, seq, level, target, message FROM agent_logs WHERE ts >= #{cutoff} ORDER BY ts, seq",
        dry_run,
        LogLine,
        row: fn r ->
          if r["ts"] < Map.get(newest, r["agent_id"], cutoff) do
            :have
          else
            %{
              agent_id: r["agent_id"],
              ts: r["ts"],
              seq: r["seq"],
              level: r["level"],
              target: text(r["target"]),
              message: text(r["message"]),
              # retention goes by this. Rust has no insert time, so the agent's clock stands in
              inserted_at: DateTime.from_unix!(min(r["ts"], now), :microsecond)
            }
          end
        end,
        key: &{&1.agent_id, &1.ts, &1.seq},
        existing: &existing_logs/1
      )

    old = count(source, "SELECT count(*) AS n FROM agent_logs WHERE ts < #{cutoff}")
    note(%{tally | kind: :agent_logs}, old > 0, "#{old} older than #{days} days not copied")
  end

  defp existing_logs(keys) do
    {agents, tss, seqs} = :lists.unzip3(keys)

    Repo.query!(
      """
      SELECT l.agent_id, l.ts, l.seq
      FROM unnest($1::text[], $2::bigint[], $3::bigint[]) AS k(agent_id, ts, seq)
      JOIN agent_logs l ON l.agent_id = k.agent_id AND l.ts = k.ts AND l.seq = k.seq
      """,
      [agents, tss, seqs]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  defp failures(source, dry_run) do
    tally =
      copy_rows(
        source,
        "SELECT id, agent_id, occurred_at, kind, runner_name, job_id, message FROM agent_failures ORDER BY occurred_at",
        dry_run,
        Failure,
        row: fn r ->
          case Ecto.UUID.cast(r["id"]) do
            {:ok, id} ->
              %{
                id: id,
                agent_id: r["agent_id"],
                occurred_at: time(r["occurred_at"]),
                kind: r["kind"],
                runner_name: r["runner_name"],
                job_key: r["job_id"],
                message: text(r["message"])
              }

            :error ->
              :skip
          end
        end,
        key: & &1.id,
        existing: fn ids -> Repo.all(from(f in Failure, where: f.id in ^ids, select: f.id)) end
      )

    # Phoenix may hold failures of its own for these agents
    trimmed =
      if dry_run or tally.new == 0 do
        0
      else
        Repo.all(from(f in Failure, distinct: true, select: f.agent_id))
        |> Enum.reduce(0, &(AgentFailures.prune(&1) + &2))
      end

    %{tally | kind: :agent_failures}
    |> note(tally.skipped > 0, "#{tally.skipped} with an id Phoenix can't read")
    |> note(trimmed > 0, "#{trimmed} over the per-agent cap trimmed, oldest first")
  end

  defp runner_runs(source, dry_run) do
    cutoff = run_cutoff()

    tally =
      copy_rows(
        source,
        "SELECT * FROM runner_runs WHERE requested_at >= #{cutoff} ORDER BY requested_at",
        dry_run,
        RunnerRun,
        row: fn r ->
          %{
            runner_name: r["runner_name"],
            agent_id: r["agent_id"],
            hostname: r["hostname"],
            agent_type: r["agent_type"],
            forge: r["forge"],
            job_key: r["job_id"],
            repository: short(r["repository"]),
            workflow_name: short(r["workflow_name"]),
            job_name: short(r["job_name"]),
            pool: r["pool"],
            labels: labels(r["labels"]),
            requested_at: r["requested_at"],
            acked_at: r["acked_at"],
            started_at: r["started_at"],
            job_started_at: r["job_started_at"],
            finished_at: r["finished_at"],
            outcome: r["outcome"],
            error: text(r["error"]),
            image: short(r["image"]),
            failed_phase: r["failed_phase"],
            install_source: r["install_source"],
            steps: json_map(r["steps"])
          }
        end,
        key: & &1.runner_name,
        existing: fn names ->
          Repo.all(from(r in RunnerRun, where: r.runner_name in ^names, select: r.runner_name))
        end
      )

    old = count(source, "SELECT count(*) AS n FROM runner_runs WHERE requested_at < #{cutoff}")
    past_retention(%{tally | kind: :runner_runs}, old)
  end

  defp job_runs(source, dry_run) do
    cutoff = run_cutoff()

    tally =
      copy_rows(
        source,
        "SELECT * FROM job_runs WHERE seen_at >= #{cutoff} ORDER BY seen_at",
        dry_run,
        JobRun,
        row: fn r ->
          %{
            job_key: r["job_id"],
            forge: r["forge"],
            repository: short(r["repository"]),
            workflow_name: short(r["workflow_name"]),
            job_name: short(r["job_name"]),
            labels: labels(r["labels"]),
            queued_at: r["queued_at"],
            seen_at: r["seen_at"],
            first_runner_at: r["first_runner_at"],
            started_at: r["started_at"],
            completed_at: r["completed_at"],
            conclusion: r["conclusion"],
            runner_name: r["runner_name"],
            attempts: r["attempts"],
            outcome: r["outcome"]
          }
        end,
        key: & &1.job_key,
        existing: fn keys ->
          Repo.all(from(j in JobRun, where: j.job_key in ^keys, select: j.job_key))
        end
      )

    old = count(source, "SELECT count(*) AS n FROM job_runs WHERE seen_at < #{cutoff}")
    past_retention(%{tally | kind: :job_runs}, old)
  end

  defp run_cutoff,
    do: System.os_time(:millisecond) - RunHistory.retention_days() * 86_400_000

  defp past_retention(tally, old),
    do:
      note(
        tally,
        old > 0,
        "#{old} older than the #{RunHistory.retention_days()} day retention not copied"
      )

  # `row` turns a Rust row into the Phoenix row, `:have` (Phoenix is past it) or `:skip` (unreadable)
  defp copy_rows(source, sql, dry_run, schema, opts) do
    row = Keyword.fetch!(opts, :row)
    key = Keyword.fetch!(opts, :key)
    existing = Keyword.fetch!(opts, :existing)
    start = %{kind: nil, new: 0, unchanged: 0, skipped: 0, notes: []}

    Source.reduce_chunks(source, sql, @chunk, start, fn chunk, acc ->
      rows = Enum.map(chunk, row)
      wanted = rows |> Enum.filter(&is_map/1) |> Enum.uniq_by(key)
      have = wanted |> Enum.map(key) |> existing.() |> MapSet.new()
      fresh = Enum.reject(wanted, &MapSet.member?(have, key.(&1)))

      if not dry_run and fresh != [], do: Repo.insert_all(schema, fresh, on_conflict: :nothing)

      skipped = Enum.count(rows, &(&1 == :skip))

      %{
        acc
        | new: acc.new + length(fresh),
          skipped: acc.skipped + skipped,
          unchanged: acc.unchanged + length(rows) - skipped - length(fresh)
      }
    end)
  end

  defp count(source, sql), do: source |> Source.all(sql) |> hd() |> Map.fetch!("n")

  defp note(tally, true, text), do: %{tally | notes: tally.notes ++ [text]}
  defp note(tally, false, _text), do: tally

  defp short(nil), do: nil
  defp short(s), do: s |> text() |> String.slice(0, @max_string)
end
