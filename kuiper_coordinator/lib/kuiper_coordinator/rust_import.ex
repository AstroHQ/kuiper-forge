defmodule KuiperCoordinator.RustImport do
  @moduledoc """
  Brings a Rust coordinator's identities, config and history into Phoenix, so switching over
  needs no re-registration and the admin pages keep their past (`mix kuiper.import_rust`,
  `KuiperCoordinator.Release.import_rust/2`).

  From the Rust database: registered agents (revocations kept, so existing certs from the shared
  CA keep working and revoked ones stay revoked), unexpired registration tokens, admin users
  (their Argon2id hashes verify as they are), API tokens (the same SHA-256), image-update
  schedules, and the history: agent logs, agent failures and run history
  (`KuiperCoordinator.RustImport.History`). From config.toml, if given: forges with their
  secrets, provisioning settings and label mappings (`KuiperCoordinator.RustImport.Config`).
  Runners, pending jobs and admin sessions are left behind: the import expects a Rust
  coordinator with no runners, and Phoenix finds queued jobs again on its own scan.

  It can be rerun: rows are matched by natural key (agent id, token, username, token hash, forge
  name). A row Phoenix already has is left as it is; if it differs it's reported as a conflict.
  The one change a rerun makes to an existing row is a revocation done on the Rust side since.
  What an import brought over is kept in `rust_imports` (as hashes), so a rerun never brings
  back what Phoenix removed since: a used token, a deleted user or forge, a purged agent.

  Nothing in the report is a secret: tokens show as their prefix.
  """
  import Ecto.Query
  import KuiperCoordinator.RustImport.Value
  require Logger

  alias KuiperCoordinator.{Agents, Forges, Repo}
  alias KuiperCoordinator.Admin.{ApiToken, User}
  alias KuiperCoordinator.Agents.{Agent, RegistrationToken}
  alias KuiperCoordinator.Forges.{Forge, Settings}
  alias KuiperCoordinator.ImageUpdates.Schedule
  alias KuiperCoordinator.RustImport.{Config, History, Source}

  @kinds [
    agents: "agents",
    registration_tokens: "registration tokens",
    admin_users: "admin users",
    api_tokens: "api tokens",
    image_schedules: "image schedules",
    forges: "forges",
    settings: "provisioning settings",
    label_mappings: "label mappings"
  ]

  @history [
    agent_logs: "agent log lines",
    agent_failures: "agent failures",
    runner_runs: "runner runs",
    job_runs: "job runs"
  ]

  @type item :: %{
          kind: atom(),
          label: String.t(),
          action: :new | :revoked | :unchanged | :skipped | :conflict,
          note: String.t() | nil,
          apply: (-> any()) | nil,
          ledger: String.t() | nil
        }

  @doc """
  Runs the import. Options: `:from` (the Rust database URL, required), `:config` (config.toml),
  `:dry_run`. Returns `{:ok, report}` (see `format_report/1`) or `{:error, message}`.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    from = opts[:from]
    dry_run = opts[:dry_run] == true

    with {:from, from} when is_binary(from) and from != "" <- {:from, from},
         {:ok, config} <- Config.load(opts[:config], opts[:env] || System.get_env()),
         {:ok, source} <- Source.open(from) do
      try do
        with {:ok, items} <- plan(source, config),
             {:ok, history} <- write(items, source, dry_run) do
          {:ok,
           %{
             from: Source.describe(from),
             config: opts[:config],
             env_config: config != nil,
             dry_run: dry_run,
             items: items,
             history: history,
             left: left_behind(source)
           }}
        end
      after
        Source.close(source)
      end
    else
      {:from, _} ->
        {:error,
         "give the Rust coordinator's database with --from (sqlite://PATH or postgres://...)"}

      {:error, msg} ->
        {:error, msg}
    end
  end

  @doc """
  Runs the import for the CLI (the mix task, the release): starts what it needs that a bare
  repo doesn't (the vault for forge secrets, PubSub), prints the report, and calls `fail` with
  a message on an error. Returns the report; `System.halt(2)` style exits are the caller's.
  """
  def cli(opts, fail) do
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

    for child <- [KuiperCoordinator.Vault, {Phoenix.PubSub, name: KuiperCoordinator.PubSub}] do
      case Supervisor.start_child(cli_sup(), child) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        {:error, {{:already_started, _}, _}} -> :ok
        {:error, :already_present} -> :ok
      end
    end

    # Ecto's debug query log shows a forge's secrets before they're encrypted: keep it quiet
    level = Logger.level()
    if Logger.compare_levels(level, :info) == :lt, do: Logger.configure(level: :info)

    try do
      run(opts)
    after
      Logger.configure(level: level)
    end
    |> case do
      {:ok, report} ->
        IO.write(format_report(report))
        report

      {:error, msg} ->
        fail.(msg)
    end
  end

  defp cli_sup do
    case Process.whereis(__MODULE__.CliSup) do
      nil ->
        {:ok, pid} = Supervisor.start_link([], strategy: :one_for_one, name: __MODULE__.CliSup)
        Process.unlink(pid)
        pid

      pid ->
        pid
    end
  end

  @doc """
  Parses the command line the mix task and the release's `bin/import_rust` take:
  `--sqlite PATH` or `--from URL`, `--config PATH`, `--dry-run`.
  """
  @spec parse_args([String.t()]) :: {:ok, keyword()} | {:error, String.t()}
  def parse_args(argv) do
    {opts, rest, invalid} =
      OptionParser.parse(argv,
        strict: [from: :string, sqlite: :string, config: :string, dry_run: :boolean]
      )

    cond do
      invalid != [] or rest != [] ->
        {:error,
         "unknown arguments: " <>
           Enum.join(Enum.map(invalid, &elem(&1, 0)) ++ rest, " ")}

      opts[:sqlite] && opts[:from] ->
        {:error, "give either --sqlite PATH or --from URL, not both"}

      opts[:sqlite] not in [nil, ""] ->
        {:ok,
         [{:from, "sqlite://" <> Path.expand(opts[:sqlite])} | Keyword.delete(opts, :sqlite)]}

      opts[:from] in [nil, ""] ->
        {:error,
         "give the Rust coordinator's database with --sqlite PATH or --from sqlite://PATH|postgres://..."}

      true ->
        {:ok, opts}
    end
  end

  ## planning

  defp plan(source, config) do
    tables = Source.tables(source)

    if MapSet.member?(tables, "registered_agents") do
      ledger = Repo.all(from(r in "rust_imports", select: r.key)) |> MapSet.new()

      rows = fn table ->
        if MapSet.member?(tables, table),
          do: Source.all(source, "SELECT * FROM #{table}"),
          else: []
      end

      items =
        Enum.map(rows.("registered_agents"), &plan_agent(&1, ledger)) ++
          Enum.map(rows.("registration_tokens"), &plan_token(&1, ledger)) ++
          Enum.map(rows.("admin_users"), &plan_admin(&1, ledger)) ++
          Enum.map(rows.("api_tokens"), &plan_api_token(&1, ledger))

      # a skipped agent is one Phoenix removed
      agents =
        for %{kind: :agents, label: id, action: a} <- items,
            a != :skipped,
            into: MapSet.new(),
            do: id

      items =
        items ++
          Enum.map(rows.("agent_image_schedules"), &plan_schedule(&1, agents)) ++
          plan_config(config, ledger)

      {:ok, items}
    else
      {:error, "that database isn't a Rust coordinator's: it has no registered_agents table"}
    end
  rescue
    e in [Exqlite.Error, Postgrex.Error, ArgumentError] ->
      {:error, "reading the Rust database failed: #{Exception.message(e)}"}
  end

  defp plan_agent(row, ledger) do
    id = row["agent_id"]
    key = ledger_key("agent", id)
    revoked_at = if truthy(row["revoked"]), do: time(row["revoked_at"]) || time(row["created_at"])
    serial = row["serial_number"]

    case Repo.get(Agent, id) do
      nil ->
        if MapSet.member?(ledger, key) do
          item(:agents, id, :skipped, "removed in Phoenix since the last import")
        else
          created = time(row["created_at"])

          agent = %Agent{
            agent_id: id,
            hostname: row["hostname"],
            agent_type: row["agent_type"],
            labels: labels(row["labels"]),
            max_vms: row["max_vms"],
            serial_number: row["serial_number"],
            expires_at: time(row["expires_at"]),
            revoked_at: revoked_at,
            agent_version: row["agent_version"],
            unavailable_at: time(row["unavailable_at"]),
            inserted_at: created,
            updated_at: created
          }

          item(:agents, id, :new, nil, fn -> Repo.insert!(agent) end, key)
        end

      %Agent{serial_number: ^serial} = a ->
        if revoked_at && a.revoked_at == nil do
          item(:agents, id, :revoked, nil, fn ->
            Repo.update_all(from(x in Agent, where: x.agent_id == ^id and is_nil(x.revoked_at)),
              set: [revoked_at: revoked_at, updated_at: DateTime.utc_now()]
            )
          end)
        else
          item(:agents, id, :unchanged)
        end

      _ ->
        item(:agents, id, :conflict, "Phoenix has another certificate for it; kept Phoenix's")
    end
  end

  defp plan_token(row, ledger) do
    token = row["token"]
    label = Agents.token_prefix(token)
    key = ledger_key("registration_token", token)
    expires = time(row["expires_at"])

    cond do
      DateTime.compare(expires, DateTime.utc_now()) != :gt ->
        item(:registration_tokens, label, :skipped, "expired")

      Repo.exists?(from(t in RegistrationToken, where: t.token == ^token), log: false) ->
        item(:registration_tokens, label, :unchanged)

      MapSet.member?(ledger, key) ->
        item(
          :registration_tokens,
          label,
          :skipped,
          "used or deleted in Phoenix since the last import"
        )

      true ->
        rec = %RegistrationToken{
          token: token,
          expires_at: expires,
          created_by: row["created_by"],
          inserted_at: time(row["created_at"])
        }

        item(:registration_tokens, label, :new, nil, fn -> Repo.insert!(rec, log: false) end, key)
    end
  end

  defp plan_admin(row, ledger) do
    name = row["username"]
    key = ledger_key("admin_user", name)

    note =
      if row["totp_secret"] not in [nil, ""],
        do: "its TOTP secret isn't imported (Phoenix has no TOTP)"

    rust_hash = row["password_hash"]

    case Repo.get_by(User, username: name) do
      nil ->
        if MapSet.member?(ledger, key) do
          item(:admin_users, name, :skipped, "deleted in Phoenix since the last import")
        else
          created = time(row["created_at"])

          user = %User{
            username: name,
            password_hash: row["password_hash"],
            last_login_at: time(row["last_login"]),
            inserted_at: created,
            updated_at: created
          }

          item(:admin_users, name, :new, note, fn -> Repo.insert!(user) end, key)
        end

      %User{password_hash: ^rust_hash} ->
        item(:admin_users, name, :unchanged)

      _ ->
        item(:admin_users, name, :conflict, "its password differs in Phoenix; kept Phoenix's")
    end
  end

  defp plan_api_token(row, ledger) do
    label = "#{row["name"]} (#{row["token_prefix"]}…)"

    with {:ok, hash} <- Base.decode16(row["token_hash"] || "", case: :mixed),
         {:ok, id} <- Ecto.UUID.cast(row["id"]) do
      key = ledger_key("api_token", row["token_hash"])

      cond do
        Repo.exists?(from(t in ApiToken, where: t.token_hash == ^hash)) ->
          item(:api_tokens, label, :unchanged)

        MapSet.member?(ledger, key) ->
          item(:api_tokens, label, :skipped, "deleted in Phoenix since the last import")

        Repo.get(ApiToken, id) ->
          item(
            :api_tokens,
            label,
            :conflict,
            "Phoenix has another token with its id; kept Phoenix's"
          )

        true ->
          rec = %ApiToken{
            id: id,
            name: row["name"],
            token_hash: hash,
            token_prefix: row["token_prefix"],
            created_by: row["created_by"],
            last_used_at: time(row["last_used_at"]),
            inserted_at: time(row["created_at"])
          }

          item(:api_tokens, label, :new, nil, fn -> Repo.insert!(rec) end, key)
      end
    else
      _ -> item(:api_tokens, label, :skipped, "its stored hash or id isn't one Phoenix can read")
    end
  end

  defp plan_schedule(row, agents) do
    id = row["agent_id"]
    attrs = %{enabled: truthy(row["enabled"]), interval_hours: row["interval_hours"]}
    cs = Schedule.changeset(%Schedule{agent_id: id}, attrs)
    wanted = Ecto.Changeset.apply_changes(cs)

    case Repo.get(Schedule, id) do
      nil ->
        cond do
          # Phoenix can hold an agent the Rust database has since purged
          not (MapSet.member?(agents, id) or
                   Repo.exists?(from(a in Agent, where: a.agent_id == ^id))) ->
            item(:image_schedules, id, :skipped, "its agent isn't in Phoenix")

          not cs.valid? ->
            item(:image_schedules, id, :conflict, "not valid in Phoenix: #{errors(cs)}")

          true ->
            times = [last_run_at: time(row["last_run_at"]), next_run_at: time(row["next_run_at"])]
            item(:image_schedules, id, :new, nil, fn -> Repo.insert!(struct!(wanted, times)) end)
        end

      %Schedule{enabled: e, interval_hours: h}
      when e == wanted.enabled and h == wanted.interval_hours ->
        item(:image_schedules, id, :unchanged)

      _ ->
        item(:image_schedules, id, :conflict, "Phoenix has its own; kept Phoenix's")
    end
  end

  defp plan_config(nil, _ledger), do: []

  defp plan_config(config, ledger) do
    Enum.map(config.forges, &plan_forge(&1, ledger)) ++
      Enum.reject(
        [plan_settings(config.settings, ledger), plan_mappings(config.label_mappings, ledger)],
        &is_nil/1
      )
  end

  @compare [
    :type,
    :app_id,
    :private_key,
    :url,
    :token,
    :scopes,
    :webhook_secret,
    :mode,
    :runner_scope
  ]

  defp plan_forge(attrs, ledger) do
    name = attrs.name
    key = ledger_key("forge", name)
    label = "#{name} (#{attrs.type}, #{attrs.mode})"
    cs = Forge.changeset(%Forge{}, attrs)

    case Forges.get_forge_by_name(name) do
      nil ->
        cond do
          MapSet.member?(ledger, key) ->
            item(:forges, label, :skipped, "deleted in Phoenix since the last import")

          not cs.valid? ->
            item(:forges, label, :conflict, "not valid in Phoenix: #{errors(cs)}")

          true ->
            item(
              :forges,
              label,
              :new,
              nil,
              fn ->
                case Forges.create_forge(attrs, validate: false) do
                  {:ok, _} -> :ok
                  {:error, cs} -> Repo.rollback("forge #{name}: #{errors(cs)}")
                end
              end,
              key
            )
        end

      forge ->
        wanted = Ecto.Changeset.apply_changes(cs)
        differs = Enum.reject(@compare, &(Map.get(forge, &1) == Map.get(wanted, &1)))

        if differs == [],
          do: item(:forges, label, :unchanged),
          else:
            item(
              :forges,
              label,
              :conflict,
              "differs in Phoenix (#{Enum.join(differs, ", ")}); kept Phoenix's"
            )
    end
  end

  defp plan_settings(attrs, ledger) do
    key = ledger_key("settings", "1")
    # compare what Phoenix would store (a short idle timeout is raised to 120 s, say)
    cs = Settings.changeset(%Settings{}, attrs)
    wanted = Ecto.Changeset.apply_changes(cs)

    case Repo.get(Settings, 1) do
      nil ->
        cond do
          MapSet.member?(ledger, key) ->
            item(:settings, "settings", :skipped, "reset in Phoenix since the last import")

          not cs.valid? ->
            item(:settings, "settings", :conflict, "not valid in Phoenix: #{errors(cs)}")

          true ->
            item(
              :settings,
              "settings",
              :new,
              nil,
              fn ->
                case Forges.update_settings(attrs) do
                  {:ok, _} -> :ok
                  {:error, cs} -> Repo.rollback("provisioning settings: #{errors(cs)}")
                end
              end,
              key
            )
        end

      s ->
        if Enum.all?(Map.keys(attrs), &(Map.get(s, &1) == Map.get(wanted, &1))),
          do: item(:settings, "settings", :unchanged),
          else: item(:settings, "settings", :conflict, "Phoenix's differ; kept Phoenix's")
    end
  end

  defp plan_mappings([], _ledger), do: nil

  defp plan_mappings(mappings, ledger) do
    key = ledger_key("label_mappings", "all")
    label = "#{length(mappings)} mapping(s)"
    fields = [:labels, :runner_scope, :runner_group, :forge]
    existing = Forges.list_label_mappings()

    cond do
      Enum.map(existing, &Map.take(&1, fields)) == Enum.map(mappings, &Map.take(&1, fields)) ->
        item(:label_mappings, label, :unchanged)

      existing != [] ->
        item(:label_mappings, label, :conflict, "Phoenix has its own; kept Phoenix's")

      MapSet.member?(ledger, key) ->
        item(:label_mappings, label, :skipped, "deleted in Phoenix since the last import")

      true ->
        item(
          :label_mappings,
          label,
          :new,
          nil,
          fn ->
            for m <- mappings do
              case Forges.create_label_mapping(m) do
                {:ok, _} -> :ok
                {:error, cs} -> Repo.rollback("label mapping #{inspect(m.labels)}: #{errors(cs)}")
              end
            end
          end,
          key
        )
    end
  end

  defp item(kind, label, action, note \\ nil, apply \\ nil, ledger \\ nil),
    do: %{kind: kind, label: label, action: action, note: note, apply: apply, ledger: ledger}

  ## applying

  defp write(items, source, dry_run) do
    if dry_run, do: {:ok, History.copy(source, true)}, else: commit(items, source)
  rescue
    e in [Exqlite.Error, ArgumentError] ->
      {:error, "reading the Rust database failed, nothing written: #{Exception.message(e)}"}
  end

  defp commit(items, source) do
    # the history can take minutes, past the default transaction timeout
    result =
      Repo.transaction(
        fn ->
          for %{apply: f} when is_function(f) <- items, do: f.()

          keys =
            for %{action: a, ledger: k} when a == :new and is_binary(k) <- items, do: %{key: k}

          keys
          |> Enum.chunk_every(1000)
          |> Enum.each(&Repo.insert_all("rust_imports", &1, on_conflict: :nothing))

          History.copy(source, false)
        end,
        timeout: :infinity
      )

    case result do
      {:ok, history} -> {:ok, history}
      {:error, msg} -> {:error, "import rolled back, nothing written: #{msg}"}
    end
  end

  # what the Rust database holds that no import brings over
  defp left_behind(source) do
    tables = Source.tables(source)

    for {table, name} <- [{"active_runners", "runners"}, {"pending_webhook_jobs", "pending jobs"}],
        MapSet.member?(tables, table),
        [%{"n" => n}] = Source.all(source, "SELECT count(*) AS n FROM #{table}"),
        n > 0,
        do: {name, n}
  end

  ## report

  @doc "The report as text: counts per kind, then each conflict, skip and note."
  @spec format_report(map()) :: iodata()
  def format_report(%{items: items} = r) do
    config =
      cond do
        r.config -> " and #{Path.expand(r.config)} (with KUIPER_* environment)"
        r[:env_config] -> " and the KUIPER_* environment"
        true -> ""
      end

    head = "Rust import from #{r.from}#{config}"
    head = if r.dry_run, do: head <> " (dry run: nothing written)", else: head

    counts =
      for {kind, name} <- @kinds, its = Enum.filter(items, &(&1.kind == kind)), its != [] do
        by = Enum.frequencies_by(its, & &1.action)

        parts =
          for a <- [:new, :revoked, :unchanged, :skipped, :conflict], n = by[a], do: "#{n} #{a}"

        "#{name}: #{Enum.join(parts, ", ")}"
      end

    history =
      for %{kind: kind} = t <- r[:history] || [] do
        parts = for a <- [:new, :unchanged, :skipped], t[a] > 0, do: "#{t[a]} #{a}"
        parts = if parts == [], do: ["none"], else: parts
        notes = if t.notes == [], do: "", else: " (#{Enum.join(t.notes, "; ")})"
        "#{@history[kind]}: #{Enum.join(parts, ", ")}#{notes}"
      end

    left =
      case r[:left] || [] do
        [] ->
          []

        left ->
          [
            "not imported: " <>
              Enum.map_join(left, ", ", fn {name, n} -> "#{name} (#{n})" end) <>
              "; the import expects a Rust coordinator with no runners"
          ]
      end

    details =
      for %{note: n} = i <- items, n != nil or i.action == :conflict do
        "  #{i.action} #{singular(i.kind)} #{i.label}: #{n}"
      end

    forges = for %{kind: :forges, action: :new, label: l} <- items, do: "  new forge #{l}"

    Enum.intersperse([head | counts] ++ history ++ left ++ forges ++ details, "\n") ++ ["\n"]
  end

  defp singular(:agents), do: "agent"
  defp singular(:registration_tokens), do: "token"
  defp singular(:admin_users), do: "admin user"
  defp singular(:api_tokens), do: "api token"
  defp singular(:image_schedules), do: "image schedule"
  defp singular(:forges), do: "forge"
  defp singular(:settings), do: "settings"
  defp singular(:label_mappings), do: "label mappings"

  @doc "True when the report has a conflict (the CLI exits non-zero then)."
  def conflicts?(%{items: items}), do: Enum.any?(items, &(&1.action == :conflict))

  ## helpers

  defp ledger_key(kind, natural),
    do: kind <> ":" <> (:crypto.hash(:sha256, natural) |> Base.encode16(case: :lower))

  defp errors(%Ecto.Changeset{} = cs) do
    cs
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc -> String.replace(acc, "%{#{k}}", to_string(v)) end)
    end)
    |> Enum.map_join("; ", fn {f, msgs} -> "#{f} #{Enum.join(List.wrap(msgs), ", ")}" end)
  end
end
