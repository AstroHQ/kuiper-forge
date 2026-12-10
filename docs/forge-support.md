# Forge Support (GitHub, Forgejo, Gitea)

Status of the work to let kuiper-forge provision runners for forges other than GitHub,
starting with Forgejo. Design details for the polling side live in
[polling-mode.md](polling-mode.md).

## Goal

One coordinator serving several forges at once (for example GitHub plus a self-hosted
Forgejo), sharing the same agents, with each forge discovering jobs by webhook or by
polling, whichever it supports.

## Status

| # | Step | State |
|---|------|-------|
| 1 | Polling provisioning mode (GitHub) | **Done** |
| – | Webhook-mode recovery scan applies `label_mappings` | **Done** (fix) |
| 2 | Multi-forge groundwork: `Forge` trait, job keys, `[[forges]]` config, DB migration | **Done** |
| 3 | Forgejo backend + `forgejo-runner one-job --handle` on proxmox Linux VMs | **Done** |
| 4 | Idle runner timeout (job listed as waiting but never starts) | **Done** |
| 5 | End-to-end tests against Forgejo 16 and 17 in Docker | **Done** |
| 6 | Forgejo 17 job webhooks (`workflow_job_*`) into the same queue | **Done** (webhook mode with a Forgejo webhook forge) |
| – | Gitea backend (webhook, or polling via its 1.25+ jobs API) | Later, after this PR ships |
| – | Forgejo user (`@name`) and instance (`*`) scopes | **Done** |
| – | forgejo-runner builds for every platform, published on kuiper-forge | **Done** ([forgejo-runner-v13.2.0](https://github.com/AstroHQ/kuiper-forge/releases/tag/forgejo-runner-v13.2.0)) |
| – | macOS (tart) Forgejo runners | **Done**: a basic job ran on a real tart host polling a real Forgejo (2026-10-20) |
| – | Windows (proxmox) Forgejo runners | Built, untested on a real Windows VM; later, after this PR ships |

### Later, after this PR ships

This PR ships Forgejo support for Linux (proxmox) and macOS (tart) runners with polling.
These are tabled for follow-up work:

- **Windows runners.** The proxmox agent's Windows path is built and its PowerShell was
  tested under PowerShell for Linux, but it hasn't run on a real Windows VM. Testing it
  (and fixing what turns up) comes after this PR ships; see
  [Testing on real hosts](#testing-on-real-hosts).
- **Gitea.** A Gitea backend, by webhook or by polling its 1.25+ jobs API.

### Done

**Polling mode.** `provisioning.mode = "polling"` finds queued jobs by scanning each
forge every `interval_secs` (default 120, min 10, warning below 60) and feeds the same
DB-backed pending queue webhook mode uses. Label mappings are applied through
`webhook::resolve_runner_scope`, shared with the webhook handler. A pending job a scan
no longer lists is checked with its forge before it's dropped, because the GitHub scan
silently skips repos whose API calls fail. The GitHub scan reads every page of workflow
runs, of each run's jobs, and of App installations, so large matrix runs aren't stuck
behind the first page. See [polling-mode.md](polling-mode.md) and
[provisioning-flow.md](provisioning-flow.md).

**Forgejo webhook mode (step 6).** `mode = "webhook"` with `[provisioning.webhook]
forge = "<a Forgejo forge>"` (or a lone Forgejo forge, which is the default) takes
Forgejo 17's `workflow_job_*` deliveries into the same pending queue.

- `webhook.rs`: `WebhookSource` (GitHub, or Forgejo with the forge's scopes) picks the
  handler. Forgejo deliveries are checked against `X-Forgejo-Signature` (plain hex, constant
  time) and read `X-Forgejo-Event`; a missing or bad signature gets 401, and the GitHub-style
  headers Forgejo also sends aren't used. GitHub deliveries are handled as before.
- `waiting` queues the job keyed `<forge>:<handle>`, the same key the poller uses, so a
  redelivery or the recovery scan finding it too never queues it twice. Its scope is the
  configured scope covering the repository (the repo itself, else its org or user, else
  `*`); a repository no scope covers is ignored, since the token can't register runners
  there. `required_labels` and `label_mappings` apply through `resolve_runner_scope`.
  `blocked` waits for the job's `waiting` delivery.
- `running` sets the job's start in the history; `success`, `failure`, `cancelled` and
  `skipped` its finish and conclusion, and clean up as GitHub's `completed` does. Forgejo
  sends no times, so they're when the delivery arrives.
- The recovery scan keeps running every 5 minutes (and at startup) as the backup for
  missed deliveries, as it does for GitHub webhooks.
- `Config::webhook_forge` picks the forge (`forge`, else the first GitHub forge, else the
  first forge). `kuiper-forge setup` offers webhook mode for a Forgejo forge and prints
  how to add the hook.

Setting it up: in the org's (or user's, or repo's) Settings → Webhooks, add a **Forgejo**
webhook with target `https://<coordinator>/webhook`, POST, `application/json`, the config's
secret, and custom events: every Workflow job event. Forgejo 17 or newer.
The endpoint is on the coordinator's TLS port, so Forgejo has to trust its certificate:
put a proxy with a public certificate in front (as for GitHub), or add kuiper's CA to the
Forgejo host's trust store. The e2e below used `[webhook] SKIP_TLS_VERIFY = true` on a
throwaway instance.

**Tested.** 12 integration tests (`kuiper-forge/tests/forgejo_webhook.rs`) feed the
captured deliveries through the router. End to end on a fresh Forgejo 17.0.0 in Docker, the coordinator in webhook mode with an org
forge and the throwaway shell agent, 12/12: a job pushed while the coordinator was down
was recovered by the startup scan and succeeded; a `build` + `needs:` run went through
real signed deliveries (each job queued from its `waiting` delivery) and succeeded with
one runner per job; deliveries with a bad, missing or GitHub-only signature got 401 and
queued nothing; every job had a start, finish and conclusion in the history; nothing was
left pending or registered on Forgejo. An earlier run on an instance with older workflows
still in the repo ran 9 jobs at once, one runner each.

**Multi-forge groundwork.**

- `forge.rs`: the `Forge` trait (formerly `github::RunnerTokenProvider`, plus
  `scope_url`), `ForgeRegistry` keyed by configured name, and `MockForge` for dry-run.
  `GitHubClient` implements `Forge`.
- Jobs are identified by `JobKey`: the forge's configured name plus the forge's own job
  id, stored as text `forge:id` (`github:123456`). A bare id parses as the legacy
  `github` forge.
- `active_runners.forge` records which forge a runner is registered with (fixed-capacity
  runners have no job). `NULL` means the default forge.
- Config: a `[[forges]]` list (`name`, `type = "github"`, credentials). A legacy
  `[github]` section is a forge named `github`. The first forge is the default:
  fixed-capacity pools and `[runner_scope]` register there. Label mappings take an
  optional `forge`; `[provisioning.webhook]` takes an optional `forge` (default: the
  first GitHub forge). Webhooks are GitHub-only for now.
- Scans list every forge; a forge that fails to list drops none of its pending jobs.
- Admin UI shows each job's forge.

**Forgejo backend.**

- Config: `[[forges]]` entries with `type = "forgejo"`, `url`, a token (`token_env`,
  `token_path` or `token`, in that order) and `scopes`, where to poll and register
  runners (see [Scopes and tokens](#scopes-and-tokens)). Forgejo tokens can't list what
  they can reach, so scopes must be named. Startup checks the token in every scope: it
  lists jobs, then deletes runner id 0 (which can't exist). Forgejo picks the scope
  level by HTTP method, so a read-only token can list jobs; the delete needs `write:`
  and ownership, answering 404 when the token may manage runners and 403 when it may
  not.
- `[runner_scope]` is optional now and only used (and required) in fixed-capacity
  mode, for pool runners; a polling-only Forgejo config leaves it out.
- Polling or webhook mode: Forgejo can't be the first forge in fixed-capacity mode
  (pools register long-lived runners there). In webhook mode a Forgejo forge that
  isn't `[provisioning.webhook].forge` is only picked up by the 5-minute recovery scan
  (a warning says so); see Forgejo webhook mode above.
- `forgejo.rs`: `ForgejoClient` implements `Forge`. It lists
  `…/actions/runners/jobs` per scope and keeps `status == "waiting"`; a job's key is its
  `handle`. Repo names come from `/repositories/{id}`, cached. Forgejo answers `null`
  for an empty list, which counts as empty. A scope that fails is skipped (the others
  still count); if every scope fails the listing fails.
- Job status: the job's handle in its scope's list. `waiting` is reported as `queued`
  and `running` as `in_progress` (the fleet manager speaks GitHub's terms); a handle
  that's gone means the attempt finished or was cancelled. A repo under a configured
  org is asked at org scope, so an org-owner token works.
- Runners: `POST …/actions/runners {"name", "ephemeral": true}` per job; the coordinator
  sends the agent `CreateRunnerCommand.forgejo` (`ForgejoRunner`: instance URL, uuid,
  token, handle). Removal lists runners (paged) and deletes by name; Forgejo usually
  removes ephemeral runners itself first.
- `Forge::create_job_runner` replaces `generate_jitconfig` and returns a
  `RunnerLaunch` (GitHub JIT config or Forgejo runner). `Forge::runner_kind` says which
  runner program a forge needs.
- Agent protocol: agents list the runner programs they can start besides GitHub's in
  `AgentStatus.runner_kinds`. A Forgejo job only goes to an agent listing `forgejo`, so
  older agents never get one. The proxmox agent lists it; the tart agent doesn't (no
  macOS forgejo-runner release) and rejects Forgejo commands.
- Proxmox agent (`kuiper-agent-lib/src/forgejo_runner.rs`): on a Linux VM it installs
  forgejo-runner into `~/forgejo-runner` if missing (see [Runner binaries](#runner-binaries)),
  checks its sha256, writes the token to a mode-600 file and a `run-job.sh`, then runs
  `forgejo-runner one-job --url … --uuid … --token-url file:… --handle … --wait` with
  each label as `label:host`, so steps run on the VM itself. Windows VMs fail with a
  clear error.
- VM templates need `curl`, `sha256sum` and `bash`, plus whatever the workflows use.
  Jobs run on the host, so Docker-based steps (`container:`, `services:`) aren't
  supported, and JavaScript actions such as `actions/checkout` need `node` on the VM.
- `required_labels` (default `["self-hosted"]`) applies to every forge. GitHub gives
  self-hosted runners that label automatically; Forgejo has no such convention, so a
  job only has it if its workflow says so. Either write it in Forgejo workflows too
  (`runs-on: [self-hosted, linux]`) or choose required labels both forges' workflows
  use. Otherwise every Forgejo job is skipped. It's also what keeps kuiper from taking
  jobs meant for other runners on a shared Forgejo instance.
- Renamed: `scan_github` → `scan_forges`, `recover_queued_jobs_from_github` →
  `recover_queued_jobs`, `verify_pending_jobs_with_github` → `verify_pending_jobs`, and
  forge-neutral log messages.

**Idle runner timeout.** Forgejo keeps a job held back by a concurrency group
(`concurrency:` with `cancel-in-progress: false`) as `waiting` in the jobs API; the
concurrency check only happens when a runner asks for work
(`models/actions/task.go`, `getConcurrencyCondition`). So a one-job runner made for it
sits idle until the earlier run finishes, and one made for a job that's then cancelled
waits forever.

- `[provisioning] idle_runner_timeout_secs` (default 600, minimum 120, `0` disables).
  On each 30s tick the fleet manager checks job-bound runners idle longer than the
  timeout: if the job is running the runner is marked started and not checked again; if
  it's still waiting, or gone, the coordinator sends the agent `DestroyRunner` for the VM.
- The idle clock starts when the agent reports the runner `Started`, so a slow clone or
  boot isn't idle time. A runner that never reports `Started` is measured from its
  creation less a 10 min boot grace, so a VM stuck booting still goes. Org, user and
  instance runners with no repository recorded have their job looked up in the scope's
  job list.
- The job stays pending but gets no new runner until a backoff passes: the timeout the
  first time, doubling after each idle teardown, at most an hour. Idle teardowns don't
  count against the job's retries, and the agent's events for the destroyed VM aren't
  recorded as failures.
- Only Forgejo runners are checked. A GitHub JIT runner can take any queued job with
  matching labels, so "its job is still queued" doesn't mean it's idle, and destroying
  it could kill a job it picked up.
- The bookkeeping (started runners, teardowns, backoffs) is in memory; after a restart
  a held-back job may get one extra runner before the timeout catches it again.
- Proxmox agent: `DestroyRunner.vm_id` may now be the VM name as well as the VMID, and
  the `Destroyed` event names the runner, so the coordinator can match it. The
  coordinator only sends `DestroyRunner` for Forgejo runners, which only agents from
  this release run.
- Tested end to end against the local Forgejo 17 with the throwaway agent (now running
  jobs in parallel and killing a job on `DestroyRunner`): two runs in one concurrency
  group with a 200s job. The second run's runner was destroyed after 134s with its job
  still waiting, the job backed off 120s, then got a new runner after the first run
  finished and succeeded.

**End-to-end tests (step 5).** Run against Forgejo 16.0.5 and 17.0.0 in Docker with
the coordinator in polling mode, two Forgejo forges on one instance (an org scope with an
org-owner token, a repo scope with a repo-limited token), `required_labels =
["self-hosted"]`, a 120s idle timeout, and the throwaway agent running jobs in a local
shell. Results: 17 passed 13/13, 16 passed 12/12 (16 has no rerun API).

- A read-only token stops startup with the ownership hint. This failed at first: the
  check only listed jobs, which `read:` scopes allow, so the token would only have
  failed when registering runners. Fixed with the write check above.
- A `needs:` chain at org scope: both jobs succeed, one runner each.
- At repo scope: a failing job is reported as failed, with one runner and no retries;
  a job without `self-hosted` isn't taken.
- Three runs in one concurrency group: the first succeeds; the second is torn down
  while waiting, backs off, gets a new runner and succeeds; the third is cancelled
  while held and its runner torn down as gone.
- On 17, a job rerun gets a new attempt handle and its own runner.
- Across all of it: one runner per job attempt (two for the retried run), no lost
  runners, abandoned jobs or errors in the coordinator log, and no runners left
  registered on Forgejo.

**Tested.** Unit tests cover the client against a fake Forgejo API, the config, agent
selection by runner kind, and the generated VM commands. End to end against a local
Forgejo 17.0.0 in Docker: the coordinator in polling mode with a Forgejo forge and a
throwaway agent speaking the real agent protocol that ran the agent library's
install/prepare/run commands in a local shell instead of a VM. A one-job workflow and a
two-job (`needs:`) workflow each got exactly one runner per job, every job succeeded,
and the pending and runner records were cleared afterwards. The proxmox agent's own
wiring (`run_forgejo_job`, destroy by name) is only compile- and unit-tested; it hasn't
run on a real Proxmox VM yet.

### Migration notes

`20261017000000_job_keys` converts `job_id` to text in `pending_webhook_jobs`,
`active_runners` and `agent_failures`, rewriting existing values to `github:<id>`, and
adds `active_runners.forge`.

- SQLite can't change column types, so it rebuilds the three tables. SQLite now runs a
  second migration set (`migrations/sqlite/`) after `migrations/shared/`, like Postgres
  already did; both use `set_ignore_missing` since they share `_sqlx_migrations`.
- Postgres alters the column types in place (`migrations/postgres/`).
- Tested: a unit test upgrades an old-format SQLite database with rows; the Postgres path
  was tested by migrating a database created by the previous release.
- If a forge is later renamed (or a `[github]` section is replaced by a `[[forges]]`
  entry with another name), old `github:` rows won't match a configured forge. Runner
  cleanup then falls back to the default forge, and such pending jobs are dropped after
  their retries. Queue data is short-lived, so this is accepted.

## Forgejo findings

Verified against Forgejo source (v16.0.5, v17.0.0) and a live 17.0.0 instance.

- **Jobs API (≥ 15):** `GET …/actions/runners/jobs` at repo, org, user and admin scope.
  Returns waiting **and** running jobs (filter on `status == "waiting"`), unpaginated,
  with `id`, `attempt`, `handle`, `repo_id`, `runs_on`, `status`. No repo name, only
  `repo_id`.
- **Ephemeral runners (≥ 15):** `POST …/actions/runners {"name", "ephemeral": true}`
  returns `uuid` and `token`; the VM runs
  `forgejo-runner one-job --uuid … --token-url file:… --handle <handle> --wait`.
  `JobKey` for Forgejo will be the `handle` (one per attempt, so reruns are new jobs).
- **Job webhooks:** only from Forgejo 17.0 (events `workflow_job_waiting`, `_running`,
  `_success`, `_failure`, `_cancelled`, `_blocked`, `_skipped`). 15/16 need polling.
  Captured from a live 17.0.0 (`kuiper-forge/tests/fixtures/forgejo-17/`):
  - Headers: `X-Forgejo-Event` (and `X-Gitea-`/`X-Gogs-`/`X-GitHub-Event`, all the same
    `workflow_job_<status>`), `X-Forgejo-Signature` = plain hex HMAC-SHA256 of the body
    (same value in `X-Gitea-`/`X-Gogs-Signature`), plus GitHub-style
    `X-Hub-Signature-256: sha256=<hex>` and `X-Hub-Signature: sha1=…`.
  - Body `{action, job, run}`: `action` is `new_job_attempt`, `job_status_changed` or
    `job_completed`; `job` has `id`, `run_id`, `attempt`, `handle`, `name`, `runs_on`,
    `needs`, `task_id`, `status`, and no timestamps or runner name; `run` has the
    `repository` (with `owner.login`, `full_name`), `workflow_id` (the file), `title`.
  - A job held by `needs:` arrives as `new_job_attempt` + `blocked`, then
    `job_status_changed` + `waiting`; a job with no `needs` as `new_job_attempt` +
    `waiting`. So `waiting` is what queues a job, whatever the action.
  - The API's hook `events` field ignores `workflow_job_*` (it comes back `[]`); make
    the hook in the web UI (Settings → Webhooks → Add webhook → Forgejo, custom events,
    every Workflow job event).
- **Token permissions** (tested, 8 tokens × 8 endpoints):

  | Runners at | Token scope | User must be |
  |------------|-------------|--------------|
  | Repository | `write:repository` (repo-limited tokens work) | repo owner (admin collaborators get 403) |
  | Organization | `write:organization` | org owner |
  | User | `write:user` | the token's own user |
  | Instance | `write:admin` | site admin |

  Looking up repositories by id (to name a job's repository) also needs
  `read:repository`, for every one of these but repository scope.

  Creating webhooks needs a full (not repo-limited) `write:repository` token, or
  `write:organization` for org hooks. There is no GitHub App equivalent.

## Scopes and tokens

A Forgejo runner belongs to exactly one owner, and a job is only listed at its own
repository's owner: a user scope covers the repositories the user owns, not those of
orgs the user belongs to or owns. kuiper registers each job's runner in the scope it
found the job in, so one forge entry can mix scopes.

| `scopes` entry | Covers | Token's user must be | Token scopes |
|----------------|--------|----------------------|--------------|
| `"owner/repo"` | that repository | its owner | `write:repository` |
| `"org"` | the org's repositories | an org owner | `write:organization` + `read:repository` |
| `"@user"` | repositories the user owns | that user (the token's own) | `write:user` + `read:repository` |
| `"*"` | every repository on the instance | a site admin | `write:admin` + `read:repository` |

- Two common setups: your own repos and your org's, with one token from your user:
  `scopes = ["@jfro", "lodge"]` and `write:user` + `write:organization` +
  `read:repository`; or everything, with a site admin's token: `scopes = ["*"]` and
  `write:admin` + `read:repository`.
- `read:repository` is how kuiper names the repository a job came from (the jobs list
  only has `repo_id`); without it org, user and instance scopes can't check job status.
  Startup checks it by looking up repository id 0 (404 allowed, 403 not).
- Startup checks a `@user` scope belongs to the token's user (`GET /user`).
- Job status is asked at the scope that owns the repository: a configured org or user,
  else the instance if `*` is configured, else the repository itself.
- Overlapping scopes (`*` plus an org, say) list a job once.
- The `user` and `instance` runner scopes are stored like the others
  (`{"type":"user","name":…}`, `{"type":"instance"}`); GitHub forges refuse them.
- Tested end to end on Forgejo 16.0.5 and 17.0.0 with both setups: jobs in an org repo
  and a user repo, idle teardown in the user repo, and a token missing
  `read:repository` stopping startup.

## Runner binaries

Upstream only releases forgejo-runner for Linux (amd64, arm64) and only supports Linux,
though its CI compiles macOS and Windows builds and its job runner (act) handles both in
host mode (`pwsh` default shell and case-insensitive environment on Windows, `runner.os`
of `macOS`/`Windows`). The only community build found, for Windows, is still on v12,
which lacks `one-job --handle`. So kuiper publishes its own builds for every platform
and all agents use them, one pinned version everywhere.

- `.github/workflows/forgejo-runner.yml`, on a `forgejo-runner-v<version>` tag (or run by
  hand with a version): downloads the upstream source archive for that tag, builds it
  unmodified with `CGO_ENABLED=0`, tags `netgo osusergo` and upstream's version stamp,
  for linux amd64/arm64, darwin arm64/amd64 and windows amd64, writes a `.sha256` per
  binary, and publishes a release marked not-latest (the install script and agent
  updater already pick kuiper's releases by tag prefix). Assets are named like
  upstream's: `forgejo-runner-<version>-<os>-<arch>[.exe]`.
- forgejo-runner is GPLv3, so each release carries the upstream source archive it was
  built from and `LICENSE-forgejo-runner`.
- Agents (`kuiper-agent-lib/src/forgejo_runner.rs`) install `DEFAULT_VERSION` (13.2.0)
  from `DEFAULT_URL_TEMPLATE`, the kuiper-forge release. Proxmox:
  `vm.forgejo_runner_version` (`latest`, the default, means the pinned version; there's
  no "latest" lookup) and `vm.forgejo_runner_url`, a template with `{version}`, `{os}`,
  `{arch}`, `{ext}` for a mirror. The install script checks the `.sha256` with
  `sha256sum`, or `shasum -a 256` on macOS, and refuses a mismatch.
- To move agents to a new runner version: cut its `forgejo-runner-v*` release, then
  bump `DEFAULT_VERSION` in an agent release.
- The workflow's build and checksum steps were run locally for v13.2.0 (all five build;
  the Linux binary reports `forgejo-runner version v13.2.0`, matching upstream), and the
  install script was tested against those files over HTTP, including a bad checksum and
  a `shasum`-only PATH. The workflow itself hasn't run on GitHub yet.

## macOS and Windows runners

Both agents now advertise `forgejo` and run Forgejo jobs. A basic job has run on a real
tart Mac against a real Forgejo in polling mode (2026-10-20); Windows hasn't run on a real
VM yet (see [Testing on real hosts](#testing-on-real-hosts)).

**Tart (macOS, and tart Linux guests).**

- Step 3 of a CreateRunner with `forgejo` set: install forgejo-runner into
  `~/forgejo-runner` if missing (darwin or linux build by guest OS, arch from `uname -m`,
  checksum via `shasum -a 256` on macOS), then write the token file and `run-job.sh`
  (the same `prepare_command` as proxmox Linux).
- Step 4 uploads `run_forgejo_job_wrapper.sh` as `~/start-runner.sh`, which follows the
  GitHub runner wrapper's protocol (`~/runner.log`, `~/runner-exit-status`) and is
  launched the same way: `open -a Terminal` on macOS, so jobs get the GUI session (code
  signing, keychain) like GitHub jobs do; detached on Linux guests.
- Config: `tart.forgejo_runner_version` and `tart.forgejo_runner_url`, as for proxmox.
- Waiting for a runner now ends as soon as its VM is destroyed (a `DestroyRunner` from
  the idle timeout, say) instead of polling the gone VM until the 6-hour job limit.
  This applies to GitHub runners too.

**Proxmox Windows VMs.**

- After the clock sync Windows VMs already get, the agent runs PowerShell scripts sent as
  `powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand …`, so
  they work whether the VM's SSH shell is cmd.exe or PowerShell:
  - install: download `forgejo-runner-<v>-windows-amd64.exe` and its `.sha256` with
    `Invoke-WebRequest` (TLS 1.2 enabled), compare with `Get-FileHash`, install as
    `C:\forgejo-runner\forgejo-runner.exe`, run `--version`, and remove the binary again
    if that fails;
  - prepare: write `C:\forgejo-runner\.runner-token` (`icacls` limits it to the current
    user) and `run-job.ps1`, which runs `one-job` with
    `--token-url file:///C:/forgejo-runner/.runner-token` and `label:host` labels;
  - run: `powershell … -File C:\forgejo-runner\run-job.ps1`, exiting with
    forgejo-runner's exit code.
- Each script catches its own errors and prints one `ERROR: …` line: with stderr
  redirected, as over SSH, PowerShell otherwise prints errors as CLIXML.
- x64 Windows only, like the GitHub runner path. Steps default to `pwsh`, falling back
  to `powershell`; `bash` steps need Git Bash on the VM, and JavaScript actions need
  `node`.

**Tested here.**

- Windows scripts, under PowerShell 7.6 for Linux: install from a release-shaped HTTP
  server (checksum mismatch refused with a clean error, failed `--version` leaves
  nothing installed), then prepare and run a real Forgejo 17 job end to end with the
  token file and `file://` token URL; a bad token comes back as exit code 1. Not covered:
  Windows PowerShell 5.1, cmd.exe as the SSH shell, `icacls`, and the install's success
  path (Linux can't run the Windows binary).
- Tart, with the real tart agent on Linux, a fake `tart` command and "VMs" that are
  this machine over SSH (Linux guest OS): the agent installed forgejo-runner from the
  published v13.2.0 release, ran a Forgejo 17 job through the wrapper and cleaned up.
  Not covered: Terminal.app launch, macOS `shasum`, the darwin binary.

### Testing on real hosts

1. Coordinator: a `[[forges]]` entry with `type = "forgejo"`, `[provisioning] mode =
   "polling"`, and `required_labels` that the test workflows carry.
2. Agents built from this branch (the coordinator only sends Forgejo jobs to agents that
   advertise `forgejo`).
3. macOS: a workflow with `runs-on: [self-hosted, <tart agent labels>]` and a step like
   `run: sw_vers && security list-keychains`; then one that signs something, to check
   the GUI session.
4. Windows: a proxmox Windows template whose VMs have outbound HTTPS to GitHub, and a
   workflow targeting it with a `pwsh` step (`run: $PSVersionTable; whoami`), plus
   `shell: bash` and `actions/checkout` if the image has Git Bash and node.
5. For each: the job succeeds, the agent log shows the forgejo-runner install (first
   run) and the job, the VM is destroyed, and no runner stays registered on Forgejo.
6. Idle timeout: two runs in one `concurrency` group with a long first job; the second
   run's VM is destroyed after `idle_runner_timeout_secs`, then retried.

## Open questions

- macOS and Windows host mode is lightly tested upstream; see
  [Testing on real hosts](#testing-on-real-hosts).
