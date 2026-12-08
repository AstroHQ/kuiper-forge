//! Review follow-ups on the digest check (#115): admin text that matches what the agent can do, and image checks
//! the agent turned down after the coordinator stopped waiting.

use askama::Template;
use chrono::{DateTime, Utc};
use kuiper_agent_proto::{AgentMessage, AgentPayload, CommandAck};
use kuiper_forge::admin::templates::{
    AgentDetailTemplate, AgentSummary, BaseContext, ImageRow, ImageScheduleView, ImagesNotice,
    ImagesView,
};
use kuiper_forge::agent_registry::{AgentRegistry, AgentType};
use tokio::sync::mpsc;

fn t(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc)
}

fn card(online: bool, checks_supported: bool) -> String {
    AgentDetailTemplate {
        base: BaseContext {
            username: "admin".into(),
        },
        agent: AgentSummary {
            agent_id: "tart-0f3c".into(),
            hostname: "mac-mini-1".into(),
            agent_type: "tart".into(),
            base_labels: vec!["self-hosted".into(), "macos".into()],
            mapping_labels: vec![],
            max_vms: 2,
            limits: vec![],
            is_online: online,
            active_vms: 0,
            created_at: t("2026-11-02T10:00:00Z"),
            revoked: false,
            unavailable_at: None,
            version: Some("0.6.0".into()),
            update: None,
        },
        runners: vec![],
        failures: vec![],
        performance: None,
        tab: "overview",
        images: Some(ImagesView {
            online,
            supported: online,
            checks_supported,
            images: if online {
                vec![ImageRow {
                    name: "macos-15".into(),
                    source: "ghcr.io/cirruslabs/macos-sequoia-xcode:latest".into(),
                    updating: false,
                    updated_at: None,
                    last_error: String::new(),
                    current_digest: String::new(),
                    latest_digest: String::new(),
                    update_available: false,
                    checked_at: None,
                    check_error: String::new(),
                }]
            } else {
                vec![]
            },
            last_result: None,
            last_check: None,
            schedule: ImageScheduleView {
                enabled: true,
                interval_hours: 24,
                last_run_at: None,
                next_run_at: None,
            },
            notice: None,
        }),
    }
    .render()
    .unwrap()
}

const SKIPS: &str = "skips any whose source hasn't changed";
const CHANGED_ONLY: &str = "Update changed images every";

#[test]
fn card_promises_changed_only_updates_only_for_agents_that_check_digests() {
    // digest-aware agent: unchanged sources are skipped, and the card says so
    let html = card(true, true);
    assert!(html.contains(SKIPS));
    assert!(html.contains(CHANGED_ONLY));

    // agent from before digest checks pulls every source: no changed-only promise
    let html = card(true, false);
    assert!(!html.contains(SKIPS), "older agent card promises skipping");
    assert!(
        !html.contains(CHANGED_ONLY),
        "older agent schedule promises changed-only"
    );
    assert!(html.contains("Update images every"));

    // offline: what it can do isn't known, so neither is promised
    let html = card(false, false);
    assert!(!html.contains(SKIPS), "offline card promises skipping");
    assert!(
        !html.contains(CHANGED_ONLY),
        "offline schedule promises changed-only"
    );
    assert!(html.contains("Update images every"));
}

#[test]
fn busy_notice_covers_a_running_check() {
    let busy = ImagesNotice::from_code("busy").unwrap();
    assert!(busy.error);
    assert!(
        busy.text.contains("checking or updating"),
        "busy notice only mentions updating: {}",
        busy.text
    );
}

#[tokio::test]
async fn late_refusal_forgets_the_pending_check() {
    let registry = AgentRegistry::new();
    let (tx, _rx) = mpsc::channel(4);
    registry
        .register(
            "a1".into(),
            "tart".parse::<AgentType>().unwrap(),
            "a1.local".into(),
            2,
            0,
            vec![],
            vec![],
            tx,
        )
        .await;
    // a check was sent and its ack wait already timed out, so nobody is waiting on the reply
    registry.expect_image_check("a1", "c1").await;
    registry
        .handle_response(
            "a1",
            "c1",
            AgentMessage {
                payload: Some(AgentPayload::Ack(CommandAck {
                    command_id: "c1".into(),
                    accepted: false,
                    error: "image update already running".into(),
                })),
            },
        )
        .await;
    let images = registry.images("a1").await.unwrap();
    assert!(
        images.pending_checks.is_empty(),
        "refused check still pending: {:?}",
        images.pending_checks
    );

    // an accepted check stays pending until its result arrives
    registry.expect_image_check("a1", "c2").await;
    registry
        .handle_response(
            "a1",
            "c2",
            AgentMessage {
                payload: Some(AgentPayload::Ack(CommandAck {
                    command_id: "c2".into(),
                    accepted: true,
                    error: String::new(),
                })),
            },
        )
        .await;
    assert!(
        registry
            .images("a1")
            .await
            .unwrap()
            .pending_checks
            .contains("c2")
    );
}

fn report(error: &str) -> kuiper_forge::agent_registry::ImageUpdateReport {
    kuiper_forge::agent_registry::ImageUpdateReport {
        finished_at: Utc::now(),
        success: error.is_empty(),
        error: error.to_owned(),
        images: vec![],
    }
}

#[tokio::test]
async fn image_state_from_a_dropped_stream_stays_on_its_own_connection() {
    let registry = AgentRegistry::new();
    let register = || {
        let (tx, rx) = mpsc::channel(4);
        let registry = &registry;
        async move {
            let handle = registry
                .register(
                    "a1".into(),
                    "tart".parse::<AgentType>().unwrap(),
                    "a1.local".into(),
                    2,
                    0,
                    vec![],
                    vec![],
                    tx,
                )
                .await;
            (handle, rx)
        }
    };
    let (old, _old_rx) = register().await;
    old.write().await.images.pending_checks.insert("c1".into());
    // an older agent reconnects under the same ID while the first stream is still draining
    let (_new, _new_rx) = register().await;

    // the old stream's status, applied to its own connection, doesn't make the replacement look check-capable
    old.write()
        .await
        .images
        .apply_status(&kuiper_agent_proto::AgentStatus {
            supports_image_updates: true,
            supports_image_checks: true,
            ..Default::default()
        });
    let current = registry.images("a1").await.unwrap();
    assert!(
        !current.checks_supported,
        "stale status enabled Check now on the replacement"
    );

    // and the old stream's check result is its last check, not the replacement's last update
    old.write().await.images.record_result("c1", report(""));
    let current = registry.images("a1").await.unwrap();
    assert!(
        current.last_result.is_none(),
        "old check landed as the replacement's last update"
    );
    assert!(old.read().await.images.last_check.is_some());
}
