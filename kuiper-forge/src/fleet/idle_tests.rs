//! The idle runner check against a real fleet manager: a fake Forgejo answers job
//! status and a fake agent records the DestroyRunner commands it gets (#49, #48).

use super::*;
use crate::config::DatabaseConfig;
use crate::db::{Database, DbPool};
use crate::forgejo::ForgejoClient;
use axum::routing::get;
use axum::{Json, Router};
use kuiper_agent_proto::{AgentMessage, CommandAck, RunnerEvent};
use serde_json::json;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use tempfile::TempDir;

const AGENT: &str = "agent-1";
const FORGE: &str = "fj";

/// The org's job list: `h-wait` is held back (waiting), `h-run` is running. Each
/// request for it is counted in `lookups`.
async fn serve_forgejo(lookups: Arc<AtomicUsize>) -> String {
    let org_jobs = move || {
        lookups.fetch_add(1, Ordering::SeqCst);
        async {
            Json(json!([
                {"id": 1, "handle": "h-wait", "repo_id": 7, "runs_on": ["linux"], "status": "waiting", "name": "build"},
                {"id": 2, "handle": "h-run", "repo_id": 7, "runs_on": ["linux"], "status": "running", "name": "test"}
            ]))
        }
    };
    let app = Router::new().route("/api/v1/orgs/lodge/actions/runners/jobs", get(org_jobs));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    format!("http://{addr}/")
}

struct Harness {
    fleet: FleetManager,
    pool: DbPool,
    /// VMs the agent was told to destroy
    destroyed: Arc<Mutex<Vec<String>>>,
    /// Requests for the org's job list
    lookups: Arc<AtomicUsize>,
    _temp: TempDir,
}

/// A fleet manager with the minimum idle timeout (120 s), one Forgejo forge scoped to
/// the `lodge` org and one connected agent that accepts every DestroyRunner.
async fn harness() -> Harness {
    harness_with_timeout(120).await
}

/// [`harness`] with `idle_runner_timeout_secs` set to `idle_timeout_secs` (0 turns the
/// idle check off).
async fn harness_with_timeout(idle_timeout_secs: u64) -> Harness {
    let temp = TempDir::new().unwrap();
    let lookups = Arc::new(AtomicUsize::new(0));
    let url = serve_forgejo(lookups.clone()).await;
    let config_path = temp.path().join("config.toml");
    std::fs::write(
        &config_path,
        format!(
            r#"
[tls]
ca_cert = "/etc/ci-runner/ca.crt"
ca_key = "/etc/ci-runner/ca.key"
server_cert = "/etc/ci-runner/server.crt"
server_key = "/etc/ci-runner/server.key"

[[forges]]
name = "{FORGE}"
type = "forgejo"
url = "{url}"
token = "secret"
scopes = ["lodge"]

[provisioning]
mode = "polling"
idle_runner_timeout_secs = {idle_timeout_secs}
"#
        ),
    )
    .unwrap();
    let config = Config::load(&config_path).unwrap();

    let forgejo = ForgejoClient::new(&crate::config::ForgejoConfig {
        url,
        token: Some("secret".into()),
        token_path: None,
        token_env: None,
        scopes: vec!["lodge".into()],
    })
    .unwrap();
    let forges = Arc::new(
        ForgeRegistry::new(vec![(
            FORGE.to_string(),
            Arc::new(forgejo) as Arc<dyn Forge>,
        )])
        .unwrap(),
    );

    let db = Database::new(&DatabaseConfig::default(), temp.path())
        .await
        .unwrap();
    let pool = db.pool();

    let registry = Arc::new(AgentRegistry::new());
    let (tx, mut rx) = mpsc::channel::<CoordinatorMessage>(16);
    registry
        .register(
            AGENT.into(),
            crate::agent_registry::AgentType::TART,
            "mac-mini".into(),
            4,
            0,
            vec!["linux".into()],
            vec![],
            tx,
        )
        .await;
    let destroyed = Arc::new(Mutex::new(Vec::new()));
    {
        let registry = registry.clone();
        let destroyed = destroyed.clone();
        tokio::spawn(async move {
            while let Some(msg) = rx.recv().await {
                if let Some(CoordinatorPayload::DestroyRunner(cmd)) = msg.payload {
                    destroyed.lock().unwrap().push(cmd.vm_id.clone());
                    let ack = AgentMessage {
                        payload: Some(AgentPayload::Ack(CommandAck {
                            command_id: cmd.command_id.clone(),
                            accepted: true,
                            error: String::new(),
                        })),
                    };
                    registry.handle_response(AGENT, &cmd.command_id, ack).await;
                }
            }
        });
    }

    let (fleet, _notifier, _webhook) = FleetManager::new(
        config,
        forges,
        registry,
        Arc::new(RunnerStateStore::new(pool.clone())),
        Arc::new(PendingJobStore::new(pool.clone())),
        Arc::new(AgentFailureStore::new(pool.clone())),
        Arc::new(MetricsStore::new(pool.clone())),
    );
    Harness {
        fleet,
        pool,
        destroyed,
        lookups,
        _temp: temp,
    }
}

impl Harness {
    /// A runner bound to job `handle`, created `minutes_ago`.
    async fn runner(
        &self,
        name: &str,
        scope: RunnerScope,
        repository: Option<&str>,
        handle: &str,
        minutes_ago: i64,
    ) {
        self.fleet
            .runner_state
            .add_runner(
                name.into(),
                AGENT.into(),
                name.into(),
                scope,
                FORGE,
                Some(JobKey::new(FORGE, handle)),
                None,
                repository.map(str::to_string),
                None,
                None,
            )
            .await;
        let created = chrono::Utc::now() - chrono::Duration::minutes(minutes_ago);
        sqlx::query("UPDATE active_runners SET created_at = ? WHERE runner_name = ?")
            .bind(created.to_rfc3339())
            .bind(name)
            .execute(&self.pool)
            .await
            .unwrap();
    }

    /// The agent reports the runner `Started` (registered, about to take its job).
    async fn started(&self, name: &str) {
        self.fleet
            .handle_runner_event(AgentRunnerEvent {
                agent_id: AGENT.into(),
                event: RunnerEvent {
                    runner_name: name.into(),
                    vm_id: name.into(),
                    event_type: RunnerEventType::Started as i32,
                    ..Default::default()
                },
            })
            .await;
    }

    fn lookups(&self) -> usize {
        self.lookups.load(Ordering::SeqCst)
    }

    fn destroyed(&self) -> Vec<String> {
        let mut destroyed = self.destroyed.lock().unwrap().clone();
        destroyed.sort();
        destroyed
    }
}

fn lodge() -> RunnerScope {
    RunnerScope::Organization {
        name: "lodge".into(),
    }
}

#[tokio::test]
async fn idle_clock_starts_when_the_runner_starts() {
    // #49: created long ago (a slow clone or boot), but only just registered
    let h = harness().await;
    h.runner("slow-boot", lodge(), Some("lodge/app"), "h-wait", 30)
        .await;
    h.started("slow-boot").await;
    h.fleet.check_idle_runners().await;
    assert_eq!(h.destroyed(), Vec::<String>::new());
}

#[tokio::test]
async fn never_started_runner_gets_a_boot_grace() {
    // #49: inside the 10 min boot grace it's still booting, not idle; past grace plus the
    // timeout, a VM stuck booting still goes
    let h = harness().await;
    h.runner("booting", lodge(), Some("lodge/app"), "h-wait", 5)
        .await;
    h.runner("stuck", lodge(), Some("lodge/app"), "h-wait", 13)
        .await;
    h.fleet.check_idle_runners().await;
    assert_eq!(h.destroyed(), vec!["stuck".to_string()]);
}

#[tokio::test]
async fn runner_without_repository_is_checked_in_its_scope() {
    // #48: an org runner with no repository recorded is looked up in the org's job list
    let h = harness().await;
    h.runner("org-waiting", lodge(), None, "h-wait", 30).await;
    h.runner("org-running", lodge(), None, "h-run", 30).await;
    h.runner("org-gone", lodge(), None, "h-cancelled", 30).await;
    h.fleet.check_idle_runners().await;
    assert_eq!(
        h.destroyed(),
        vec!["org-gone".to_string(), "org-waiting".to_string()]
    );
    // a runner whose job was seen running isn't looked up again, and the two being
    // destroyed aren't either
    let lookups = h.lookups();
    assert!(lookups > 0);
    h.fleet.check_idle_runners().await;
    assert_eq!(h.destroyed().len(), 2);
    assert_eq!(h.lookups(), lookups);
}

#[tokio::test]
async fn started_runner_isnt_remembered_when_idle_check_is_off() {
    // Only the idle check prunes its bookkeeping, so with it off a Started must not
    // record the runner: its name would stay for the coordinator's lifetime
    let h = harness_with_timeout(0).await;
    h.runner("pool-1", lodge(), Some("lodge/app"), "h-wait", 1)
        .await;
    h.started("pool-1").await;
    h.fleet.runner_state.remove_runner("pool-1").await;
    h.fleet.check_idle_runners().await;
    assert!(h.fleet.idle.lock().unwrap().active_since.is_empty());
}

#[test]
fn idle_time_counts_from_started_else_creation_less_grace() {
    let now = chrono::Utc::now();
    let created = now - chrono::Duration::minutes(30);
    // started: from then, whatever the creation time
    let since = std::time::Instant::now() - Duration::from_secs(60);
    assert!(idle_for(Some(since), created, now) < Duration::from_secs(120));
    // never started: from creation, less the boot grace
    assert_eq!(idle_for(None, created, now), Duration::from_secs(20 * 60));
    assert_eq!(
        idle_for(None, now - chrono::Duration::minutes(5), now),
        Duration::ZERO
    );
}
