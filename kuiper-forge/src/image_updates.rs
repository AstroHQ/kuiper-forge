//! Coordinator-managed VM image updates (#47): per-agent schedules, and telling an agent to refresh its images now or
//! when its schedule comes due. The agent refreshes only images its own config names; the coordinator just says when.
//!
//! Mirrors the Phoenix coordinator's `KuiperCoordinator.ImageUpdates`: the same schedule rules, the same "busy"
//! handling, and a scheduler that ticks every minute.

use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use chrono::{DateTime, SecondsFormat, Utc};
use kuiper_agent_proto::{
    AgentPayload, CoordinatorMessage, CoordinatorPayload, UpdateImagesCommand,
};
use sqlx::Row;
use tracing::{info, warn};

use crate::agent_registry::AgentRegistry;
use crate::db::{DbPool, DbRow};
use crate::sql;

/// Shortest and longest schedule interval, in hours (the same bounds as Phoenix).
pub const MIN_INTERVAL_HOURS: u32 = 1;
pub const MAX_INTERVAL_HOURS: u32 = 24 * 30;
/// Interval a new schedule starts with.
pub const DEFAULT_INTERVAL_HOURS: u32 = 24;

/// How often the scheduler looks for due schedules.
const TICK: Duration = Duration::from_secs(60);
/// How long to wait for an agent to ack an update command. The pull itself runs on the agent and reports later.
const ACK_TIMEOUT: Duration = Duration::from_secs(15);
/// Cap on one scheduled send, so one silent agent can't hold up the others.
const SEND_TIMEOUT: Duration = Duration::from_secs(20);

/// An agent's image update schedule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImageSchedule {
    pub agent_id: String,
    pub enabled: bool,
    pub interval_hours: u32,
    pub last_run_at: Option<DateTime<Utc>>,
    /// None while switched off
    pub next_run_at: Option<DateTime<Utc>>,
}

/// Why an update wasn't sent, or the agent turned it down.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SendError {
    NotConnected,
    /// The agent doesn't report `supports_image_updates` (older agent, or a backend without it)
    Unsupported,
    /// Check now for an agent that doesn't report `supports_image_checks`: it predates check_only and would run the
    /// check as a full update
    ChecksUnsupported,
    /// The agent is already updating
    Busy,
    /// No ack in time
    Timeout,
    /// The agent refused, or the send failed
    Failed(String),
}

impl SendError {
    /// Not counted as a scheduled run, so the scheduler tries again on its next tick.
    pub fn retry(&self) -> bool {
        matches!(
            self,
            SendError::NotConnected | SendError::Busy | SendError::Timeout
        )
    }
}

impl std::fmt::Display for SendError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SendError::NotConnected => write!(f, "agent isn't connected"),
            SendError::Unsupported => write!(f, "agent can't update its images"),
            SendError::ChecksUnsupported => {
                write!(f, "agent can't check its images without updating them")
            }
            SendError::Busy => write!(f, "agent is already updating its images"),
            SendError::Timeout => write!(f, "agent didn't answer in time"),
            SendError::Failed(e) => write!(f, "{e}"),
        }
    }
}

/// Database-backed image update schedules.
pub struct ImageScheduleStore {
    pool: DbPool,
}

impl ImageScheduleStore {
    pub fn new(pool: DbPool) -> Self {
        Self { pool }
    }

    /// The agent's schedule, or None when it has none.
    pub async fn get(&self, agent_id: &str) -> Result<Option<ImageSchedule>, sqlx::Error> {
        let row = sqlx::query(sql::SELECT_IMAGE_SCHEDULE)
            .bind(agent_id)
            .fetch_optional(&self.pool)
            .await?;
        Ok(row.as_ref().map(row_to_schedule))
    }

    /// Creates or changes the agent's schedule. The next run is an interval from `now` whenever the interval changes
    /// or the schedule is switched on; switching off clears it. Saving it unchanged keeps the next run.
    pub async fn put(
        &self,
        agent_id: &str,
        enabled: bool,
        interval_hours: u32,
        now: DateTime<Utc>,
    ) -> anyhow::Result<ImageSchedule> {
        anyhow::ensure!(
            (MIN_INTERVAL_HOURS..=MAX_INTERVAL_HOURS).contains(&interval_hours),
            "interval must be {MIN_INTERVAL_HOURS} to {MAX_INTERVAL_HOURS} hours"
        );
        let current = self.get(agent_id).await?;
        let changed = current
            .as_ref()
            .is_none_or(|c| c.enabled != enabled || c.interval_hours != interval_hours);
        let next_run_at = match &current {
            _ if !enabled => None,
            Some(c) if !changed && c.next_run_at.is_some() => c.next_run_at,
            _ => Some(after_hours(now, interval_hours)),
        };
        let schedule = ImageSchedule {
            agent_id: agent_id.to_owned(),
            enabled,
            interval_hours,
            last_run_at: current.and_then(|c| c.last_run_at),
            next_run_at,
        };
        self.save(&schedule).await?;
        Ok(schedule)
    }

    /// Enabled schedules whose next run is at or before `now`, soonest first.
    pub async fn due(&self, now: DateTime<Utc>) -> Result<Vec<ImageSchedule>, sqlx::Error> {
        let rows = sqlx::query(sql::SELECT_DUE_IMAGE_SCHEDULES)
            .bind(stamp(now))
            .fetch_all(&self.pool)
            .await?;
        Ok(rows.iter().map(row_to_schedule).collect())
    }

    /// Marks a run at `now` and moves the next one an interval on, so a coordinator that was down runs a missed
    /// schedule once, not once per missed interval. Reads the schedule as it is now and only touches the run times,
    /// so switching it off or changing its interval while a scheduled send waits on the agent sticks.
    pub async fn mark_run(&self, agent_id: &str, now: DateTime<Utc>) -> Result<(), sqlx::Error> {
        let Some(current) = self.get(agent_id).await?.filter(|s| s.enabled) else {
            return Ok(());
        };
        sqlx::query(sql::MARK_IMAGE_SCHEDULE_RUN)
            .bind(stamp(now))
            .bind(stamp(after_hours(now, current.interval_hours)))
            .bind(agent_id)
            .bind(current.interval_hours as i32)
            .execute(&self.pool)
            .await?;
        Ok(())
    }

    async fn save(&self, s: &ImageSchedule) -> Result<(), sqlx::Error> {
        sqlx::query(sql::UPSERT_IMAGE_SCHEDULE)
            .bind(&s.agent_id)
            .bind(s.enabled as i32)
            .bind(s.interval_hours as i32)
            .bind(s.last_run_at.map(stamp))
            .bind(s.next_run_at.map(stamp))
            .execute(&self.pool)
            .await?;
        Ok(())
    }
}

fn after_hours(t: DateTime<Utc>, hours: u32) -> DateTime<Utc> {
    t + chrono::Duration::hours(hours.into())
}

/// Fixed-width so comparing the text column compares times.
fn stamp(t: DateTime<Utc>) -> String {
    t.to_rfc3339_opts(SecondsFormat::Micros, true)
}

fn parse_stamp(row: &DbRow, column: &str) -> Option<DateTime<Utc>> {
    let s: Option<String> = row.try_get(column).ok()?;
    Some(DateTime::parse_from_rfc3339(&s?).ok()?.with_timezone(&Utc))
}

fn row_to_schedule(row: &DbRow) -> ImageSchedule {
    // INTEGER on SQLite, INT4 on Postgres: read as i32
    ImageSchedule {
        agent_id: row.get("agent_id"),
        enabled: row.get::<i32, _>("enabled") != 0,
        interval_hours: row
            .get::<i32, _>("interval_hours")
            .try_into()
            .unwrap_or(DEFAULT_INTERVAL_HOURS),
        last_run_at: parse_stamp(row, "last_run_at"),
        next_run_at: parse_stamp(row, "next_run_at"),
    }
}

/// Sends an UpdateImagesCommand for `names` (empty = every image the agent can update) to a connected agent that
/// reports `supports_image_updates`, and waits for its ack. The pull runs on the agent; its UpdateImagesResult
/// arrives later and is kept on the registry (see [`AgentRegistry::record_image_result`]). The agent skips images
/// whose source digest hasn't changed.
pub async fn send_update(
    registry: &AgentRegistry,
    agent_id: &str,
    names: Vec<String>,
) -> Result<(), SendError> {
    send_command(registry, agent_id, names, false).await
}

/// Asks the agent to check its images' source digests without pulling anything (Check now). Refuses like
/// [`send_update`], and also when the agent doesn't report `supports_image_checks`. The check's result is kept as the agent's last check; what it found arrives in the agent's next
/// AgentStatus, on each image's digests and `update_available`.
pub async fn send_check(
    registry: &AgentRegistry,
    agent_id: &str,
    names: Vec<String>,
) -> Result<(), SendError> {
    send_command(registry, agent_id, names, true).await
}

async fn send_command(
    registry: &AgentRegistry,
    agent_id: &str,
    names: Vec<String>,
    check_only: bool,
) -> Result<(), SendError> {
    // one lookup: what's checked here is what the command reaches, even if the agent reconnects meanwhile
    let agent = registry
        .get(agent_id)
        .await
        .ok_or(SendError::NotConnected)?;
    let command_id = uuid::Uuid::new_v4().to_string();
    {
        let mut agent = agent.write().await;
        if !agent.images.supported {
            return Err(SendError::Unsupported);
        }
        // an agent from before check_only ignores it and would pull
        if check_only && !agent.images.checks_supported {
            return Err(SendError::ChecksUnsupported);
        }
        if check_only {
            agent.images.pending_checks.insert(command_id.clone());
        }
    }

    info!(
        agent_id = %agent_id,
        command_id = %command_id,
        images = %if names.is_empty() { "all".to_owned() } else { names.join(", ") },
        "Sending image {}",
        if check_only { "check" } else { "update" }
    );
    let command = CoordinatorMessage {
        payload: Some(CoordinatorPayload::UpdateImages(UpdateImagesCommand {
            command_id: command_id.clone(),
            images: names,
            check_only,
        })),
    };
    let sent = AgentRegistry::send_command_to(&agent, command, &command_id, ACK_TIMEOUT)
        .await
        .map_err(|e| {
            let e = e.to_string();
            if e.contains("timed out") {
                SendError::Timeout
            } else if e.contains("not found") {
                SendError::NotConnected
            } else {
                SendError::Failed(e)
            }
        })
        .and_then(|reply| match reply.payload {
            Some(AgentPayload::Ack(ack)) if ack.accepted => Ok(()),
            Some(AgentPayload::Ack(ack)) => Err(refusal(ack.error)),
            Some(AgentPayload::Result(r)) if r.success => Ok(()),
            Some(AgentPayload::Result(r)) => Err(refusal(r.error)),
            other => Err(SendError::Failed(format!("unexpected reply: {other:?}"))),
        });
    // a check that was turned down never reports; one that timed out may still, so keep waiting for it
    if check_only
        && sent
            .as_ref()
            .is_err_and(|e| !matches!(e, SendError::Timeout))
    {
        agent
            .write()
            .await
            .images
            .pending_checks
            .remove(&command_id);
    }
    sent
}

/// An agent already updating answers "already running" (older wording: "busy").
fn refusal(error: String) -> SendError {
    let lower = error.to_lowercase();
    if lower.contains("busy") || lower.contains("already running") {
        SendError::Busy
    } else {
        SendError::Failed(error)
    }
}

/// Sends an update to every agent whose schedule is due at `now`, concurrently, each capped at `send_timeout`.
/// A run counts (next run moves an interval on) unless the agent was offline, busy or silent; those are tried again
/// next tick, so an agent that reconnects gets its update within a minute. `send` is the agent id to send result
/// (swapped out in tests).
pub async fn run_due<F, Fut>(
    store: &ImageScheduleStore,
    now: DateTime<Utc>,
    send_timeout: Duration,
    send: F,
) -> anyhow::Result<Vec<(String, Result<(), SendError>)>>
where
    F: Fn(String) -> Fut,
    Fut: Future<Output = Result<(), SendError>> + Send + 'static,
{
    let due = store.due(now).await?;
    let mut sends = tokio::task::JoinSet::new();
    for (i, s) in due.iter().enumerate() {
        let sent = send(s.agent_id.clone());
        sends.spawn(async move {
            let result = tokio::time::timeout(send_timeout, sent)
                .await
                .unwrap_or(Err(SendError::Timeout));
            (i, result)
        });
    }
    let mut results: Vec<Result<(), SendError>> = vec![Err(SendError::Timeout); due.len()];
    while let Some(joined) = sends.join_next().await {
        match joined {
            Ok((i, result)) => results[i] = result,
            Err(e) => warn!("Scheduled image update send panicked: {e}"),
        }
    }

    let mut out = Vec::with_capacity(due.len());
    for (schedule, result) in due.into_iter().zip(results) {
        match &result {
            Ok(()) => info!(agent_id = %schedule.agent_id, "Scheduled image update sent"),
            Err(e) => warn!(
                agent_id = %schedule.agent_id,
                retry = e.retry(),
                "Scheduled image update skipped: {e}"
            ),
        }
        if !result.as_ref().is_err_and(SendError::retry) {
            store.mark_run(&schedule.agent_id, now).await?;
        }
        out.push((schedule.agent_id, result));
    }
    Ok(out)
}

/// Check the schedules every minute, forever.
pub async fn run_scheduler(store: Arc<ImageScheduleStore>, registry: Arc<AgentRegistry>) {
    let mut tick = tokio::time::interval(TICK);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tick.tick().await;
        let sent = run_due(&store, Utc::now(), SEND_TIMEOUT, |agent_id| {
            let registry = registry.clone();
            async move { send_update(&registry, &agent_id, Vec::new()).await }
        })
        .await;
        if let Err(e) = sent {
            warn!("Image update scheduler couldn't check schedules: {e:#}");
        }
    }
}

#[cfg(all(test, feature = "sqlite"))]
mod tests {
    use super::*;
    use crate::agent_registry::{AgentType, ImageUpdateReport};
    use crate::config::DatabaseConfig;
    use crate::db::Database;
    use kuiper_agent_proto::{AgentMessage, AgentStatus, CommandAck, ImageInfo, ImageUpdate};
    use std::sync::Mutex;
    use tempfile::TempDir;
    use tokio::sync::mpsc;

    async fn store() -> (TempDir, ImageScheduleStore) {
        let temp = TempDir::new().unwrap();
        let db = Database::new(&DatabaseConfig::default(), temp.path())
            .await
            .unwrap();
        (temp, ImageScheduleStore::new(db.pool()))
    }

    fn t(h: i64) -> DateTime<Utc> {
        DateTime::parse_from_rfc3339("2026-12-07T12:00:00Z")
            .unwrap()
            .with_timezone(&Utc)
            + chrono::Duration::hours(h)
    }

    #[tokio::test]
    async fn test_put_schedule_rules() {
        let (_t, store) = store().await;
        assert_eq!(store.get("a1").await.unwrap(), None);

        // new: next run an interval from now
        let s = store.put("a1", true, 6, t(0)).await.unwrap();
        assert_eq!(s.next_run_at, Some(t(6)));
        assert_eq!(store.get("a1").await.unwrap(), Some(s));

        // saved unchanged later: keeps its next run
        let s = store.put("a1", true, 6, t(2)).await.unwrap();
        assert_eq!(s.next_run_at, Some(t(6)));

        // interval changed: an interval from now
        let s = store.put("a1", true, 12, t(3)).await.unwrap();
        assert_eq!(s.next_run_at, Some(t(15)));

        // off clears it, back on restarts it
        let s = store.put("a1", false, 12, t(4)).await.unwrap();
        assert_eq!(s.next_run_at, None);
        let s = store.put("a1", true, 12, t(5)).await.unwrap();
        assert_eq!(s.next_run_at, Some(t(17)));

        // out of range is refused and changes nothing
        assert!(store.put("a1", true, 0, t(6)).await.is_err());
        assert!(
            store
                .put("a1", true, MAX_INTERVAL_HOURS + 1, t(6))
                .await
                .is_err()
        );
        assert_eq!(store.get("a1").await.unwrap().unwrap().interval_hours, 12);
    }

    #[tokio::test]
    async fn test_due_and_mark_run() {
        let (_t, store) = store().await;
        store.put("a1", true, 1, t(0)).await.unwrap();
        store.put("a2", true, 24, t(0)).await.unwrap();
        store.put("off", false, 1, t(0)).await.unwrap();

        assert!(store.due(t(0)).await.unwrap().is_empty());
        let due = store.due(t(1)).await.unwrap();
        assert_eq!(
            due.iter().map(|s| s.agent_id.as_str()).collect::<Vec<_>>(),
            ["a1"]
        );

        // a coordinator that was down for days runs it once, then an interval on from then
        store.mark_run(&due[0].agent_id, t(50)).await.unwrap();
        let s = store.get("a1").await.unwrap().unwrap();
        assert_eq!(s.last_run_at, Some(t(50)));
        assert_eq!(s.next_run_at, Some(t(51)));
        assert_eq!(
            store
                .due(t(50))
                .await
                .unwrap()
                .iter()
                .map(|s| s.agent_id.as_str())
                .collect::<Vec<_>>(),
            ["a2"]
        );
    }

    #[tokio::test]
    async fn test_run_due_retries_offline_busy_and_silent_agents() {
        let (_t, store) = store().await;
        for id in ["ok", "offline", "busy", "silent", "unsupported", "refused"] {
            store.put(id, true, 2, t(0)).await.unwrap();
        }
        let sent = Arc::new(Mutex::new(Vec::new()));
        let log = sent.clone();
        let results = run_due(&store, t(2), Duration::from_millis(200), move |id| {
            log.lock().unwrap().push(id.clone());
            async move {
                match id.as_str() {
                    "ok" => Ok(()),
                    "offline" => Err(SendError::NotConnected),
                    "busy" => Err(SendError::Busy),
                    "silent" => {
                        tokio::time::sleep(Duration::from_secs(60)).await;
                        Ok(())
                    }
                    "unsupported" => Err(SendError::Unsupported),
                    _ => Err(SendError::Failed("disk full".into())),
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(sent.lock().unwrap().len(), 6);
        let silent = results.iter().find(|(id, _)| id == "silent").unwrap();
        assert_eq!(silent.1, Err(SendError::Timeout));

        // counted as run: next run moves on
        for id in ["ok", "unsupported", "refused"] {
            let s = store.get(id).await.unwrap().unwrap();
            assert_eq!(s.last_run_at, Some(t(2)), "{id}");
            assert_eq!(s.next_run_at, Some(t(4)), "{id}");
        }
        // not counted: still due, tried again next tick
        let mut due: Vec<_> = store
            .due(t(2))
            .await
            .unwrap()
            .into_iter()
            .map(|s| s.agent_id)
            .collect();
        due.sort();
        assert_eq!(due, ["busy", "offline", "silent"]);
    }

    #[tokio::test]
    async fn test_run_due_keeps_a_schedule_edited_during_the_send() {
        // turning the schedule off (or changing its interval) while a scheduled send is waiting on the agent's ack
        // must stick: the run is marked on the row as it is now, not on the copy read before the send
        let (_t, store) = store().await;
        store.put("a1", true, 2, t(0)).await.unwrap();
        let store = Arc::new(store);
        let edit = store.clone();
        run_due(&store, t(2), Duration::from_secs(5), move |_id| {
            let edit = edit.clone();
            async move {
                edit.put("a1", false, 2, t(2)).await.unwrap();
                Ok(())
            }
        })
        .await
        .unwrap();
        let s = store.get("a1").await.unwrap().unwrap();
        assert!(
            !s.enabled,
            "schedule switched off during the send came back on: {s:?}"
        );
        assert_eq!(s.next_run_at, None);
    }

    /// A connected agent whose commands go to the returned receiver.
    async fn agent(
        registry: &AgentRegistry,
        supported: bool,
    ) -> mpsc::Receiver<CoordinatorMessage> {
        agent_with(registry, supported, supported).await
    }

    /// [`agent`], for an agent that may update images but not check them (one from before check_only).
    async fn agent_with(
        registry: &AgentRegistry,
        updates: bool,
        checks: bool,
    ) -> mpsc::Receiver<CoordinatorMessage> {
        let (tx, rx) = mpsc::channel(4);
        registry
            .register(
                "a1".into(),
                AgentType::TART,
                "a1.local".into(),
                2,
                0,
                vec![],
                vec![],
                tx,
            )
            .await;
        registry
            .set_images(
                "a1",
                &AgentStatus {
                    supports_image_updates: updates,
                    supports_image_checks: checks,
                    images: vec![ImageInfo {
                        name: "macos-15".into(),
                        source: "ghcr.io/cirruslabs/macos-sequoia-xcode:latest".into(),
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            )
            .await;
        rx
    }

    /// Answer the next command with an ack, and return the command.
    fn ack_next(
        registry: Arc<AgentRegistry>,
        mut rx: mpsc::Receiver<CoordinatorMessage>,
        accepted: bool,
        error: &str,
    ) -> tokio::task::JoinHandle<UpdateImagesCommand> {
        let error = error.to_owned();
        tokio::spawn(async move {
            let Some(CoordinatorPayload::UpdateImages(cmd)) = rx.recv().await.unwrap().payload
            else {
                panic!("expected UpdateImages");
            };
            let ack = CommandAck {
                command_id: cmd.command_id.clone(),
                accepted,
                error,
            };
            registry
                .handle_response(
                    "a1",
                    &cmd.command_id,
                    AgentMessage {
                        payload: Some(AgentPayload::Ack(ack)),
                    },
                )
                .await;
            cmd
        })
    }

    #[tokio::test]
    async fn test_send_update() {
        let registry = Arc::new(AgentRegistry::new());
        assert_eq!(
            send_update(&registry, "a1", vec![]).await,
            Err(SendError::NotConnected)
        );

        let rx = agent(&registry, true).await;
        let answered = ack_next(registry.clone(), rx, true, "");
        assert_eq!(
            send_update(&registry, "a1", vec!["macos-15".into()]).await,
            Ok(())
        );
        assert_eq!(answered.await.unwrap().images, ["macos-15"]);

        // the agent's refusal while one is running counts as busy
        let rx = agent(&registry, true).await;
        let answered = ack_next(registry.clone(), rx, false, "image update already running");
        assert_eq!(
            send_update(&registry, "a1", vec![]).await,
            Err(SendError::Busy)
        );
        assert!(answered.await.unwrap().images.is_empty());

        let rx = agent(&registry, true).await;
        ack_next(registry.clone(), rx, false, "can't update images");
        assert_eq!(
            send_update(&registry, "a1", vec![]).await,
            Err(SendError::Failed("can't update images".into()))
        );

        // older agent: nothing sent
        let mut rx = agent(&registry, false).await;
        assert_eq!(
            send_update(&registry, "a1", vec![]).await,
            Err(SendError::Unsupported)
        );
        assert!(rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn test_registry_keeps_images_and_last_result() {
        let registry = AgentRegistry::new();
        assert!(registry.images("a1").await.is_none());
        let _rx = agent(&registry, true).await;
        let images = registry.images("a1").await.unwrap();
        assert!(images.supported);
        assert_eq!(images.images[0].name, "macos-15");
        assert!(images.last_result.is_none());

        registry
            .record_image_result(
                "a1",
                "u1",
                ImageUpdateReport {
                    finished_at: t(0),
                    success: false,
                    error: String::new(),
                    images: vec![ImageUpdate {
                        name: "macos-15".into(),
                        success: false,
                        error: "pull failed".into(),
                        skipped: false,
                    }],
                },
            )
            .await;
        let last = registry.images("a1").await.unwrap().last_result.unwrap();
        assert_eq!(last.images[0].error, "pull failed");
    }

    fn report(error: &str) -> ImageUpdateReport {
        ImageUpdateReport {
            finished_at: t(0),
            success: error.is_empty(),
            error: error.to_owned(),
            images: vec![ImageUpdate {
                name: "macos-15".into(),
                success: error.is_empty(),
                error: error.to_owned(),
                skipped: false,
            }],
        }
    }

    #[tokio::test]
    async fn test_send_check() {
        let registry = Arc::new(AgentRegistry::new());
        assert_eq!(
            send_check(&registry, "a1", vec![]).await,
            Err(SendError::NotConnected)
        );

        // Check now sends a check_only command for every image
        let rx = agent(&registry, true).await;
        let answered = ack_next(registry.clone(), rx, true, "");
        assert_eq!(send_check(&registry, "a1", vec![]).await, Ok(()));
        let cmd = answered.await.unwrap();
        assert!(cmd.check_only);
        assert!(cmd.images.is_empty());

        // its result is the last check, and leaves the last update alone
        registry
            .record_image_result("a1", "an-update", report("pull failed"))
            .await;
        registry
            .record_image_result("a1", &cmd.command_id, report("registry unreachable"))
            .await;
        let images = registry.images("a1").await.unwrap();
        assert_eq!(images.last_result.unwrap().error, "pull failed");
        assert_eq!(images.last_check.unwrap().error, "registry unreachable");
        assert!(images.pending_checks.is_empty());

        // an update's result never lands on the last check
        let rx = agent(&registry, true).await;
        let answered = ack_next(registry.clone(), rx, true, "");
        assert_eq!(send_update(&registry, "a1", vec![]).await, Ok(()));
        let cmd = answered.await.unwrap();
        assert!(!cmd.check_only);
        registry
            .record_image_result("a1", &cmd.command_id, report(""))
            .await;
        let images = registry.images("a1").await.unwrap();
        assert!(images.last_result.unwrap().success);
        assert!(images.last_check.is_none());

        // a check the agent turns down isn't waited on
        let rx = agent(&registry, true).await;
        ack_next(registry.clone(), rx, false, "image update already running");
        assert_eq!(
            send_check(&registry, "a1", vec![]).await,
            Err(SendError::Busy)
        );
        assert!(
            registry
                .images("a1")
                .await
                .unwrap()
                .pending_checks
                .is_empty()
        );

        // older agent: nothing sent
        let mut rx = agent(&registry, false).await;
        assert_eq!(
            send_check(&registry, "a1", vec![]).await,
            Err(SendError::Unsupported)
        );
        assert!(rx.try_recv().is_err());

        // agent that updates images but predates check_only: it would pull, so nothing is sent, and updates still go
        let mut rx = agent_with(&registry, true, false).await;
        assert_eq!(
            send_check(&registry, "a1", vec![]).await,
            Err(SendError::ChecksUnsupported)
        );
        assert!(rx.try_recv().is_err());
        assert!(
            registry
                .images("a1")
                .await
                .unwrap()
                .pending_checks
                .is_empty()
        );
        ack_next(registry.clone(), rx, true, "");
        assert_eq!(send_update(&registry, "a1", vec![]).await, Ok(()));
    }
}
