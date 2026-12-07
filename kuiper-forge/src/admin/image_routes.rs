//! Admin UI for coordinator-managed image updates (#47): the Images card on the agent page, Update now, and the
//! per-agent schedule.

use crate::admin::middleware::AdminState;
use crate::admin::routes::check_auth;
use crate::admin::templates::{
    ImageResultView, ImageRow, ImageScheduleView, ImagesNotice, ImagesView,
};
use crate::agent_registry::ImageUpdateReport;
use crate::image_updates::{self, DEFAULT_INTERVAL_HOURS, SendError};
use axum::{
    Form,
    extract::{Path, State},
    http::StatusCode,
    response::{IntoResponse, Redirect, Response},
};
use axum_extra::extract::CookieJar;
use chrono::{DateTime, Utc};
use serde::Deserialize;
use std::sync::Arc;
use tracing::{error, info};

/// What the Images card shows for an agent. `notice` is the `images` query param the actions redirect back with.
pub(crate) async fn images_view(
    state: &AdminState,
    agent_id: &str,
    notice: Option<&str>,
) -> ImagesView {
    let live = state.agent_registry.images(agent_id).await;
    let schedule = state
        .image_schedules
        .get(agent_id)
        .await
        .unwrap_or_else(|e| {
            error!(agent_id = %agent_id, "Failed to load image schedule: {e}");
            None
        });
    let online = live.is_some();
    let live = live.unwrap_or_default();
    ImagesView {
        online,
        supported: live.supported,
        checks_supported: live.checks_supported,
        images: live
            .images
            .into_iter()
            .map(|i| ImageRow {
                updated_at: (i.updated_at > 0)
                    .then(|| DateTime::<Utc>::from_timestamp(i.updated_at, 0))
                    .flatten(),
                name: i.name,
                source: i.source,
                updating: i.updating,
                last_error: i.last_error,
                checked_at: (i.checked_at > 0)
                    .then(|| DateTime::<Utc>::from_timestamp(i.checked_at, 0))
                    .flatten(),
                current_digest: i.current_digest,
                latest_digest: i.latest_digest,
                update_available: i.update_available,
                check_error: i.check_error,
            })
            .collect(),
        last_result: live.last_result.map(result_view),
        last_check: live.last_check.map(result_view),
        schedule: match schedule {
            Some(s) => ImageScheduleView {
                enabled: s.enabled,
                interval_hours: s.interval_hours,
                last_run_at: s.last_run_at,
                next_run_at: s.next_run_at,
            },
            None => ImageScheduleView {
                enabled: false,
                interval_hours: DEFAULT_INTERVAL_HOURS,
                last_run_at: None,
                next_run_at: None,
            },
        },
        notice: notice.and_then(ImagesNotice::from_code),
    }
}

fn result_view(r: ImageUpdateReport) -> ImageResultView {
    ImageResultView {
        finished_at: r.finished_at,
        success: r.success && r.images.iter().all(|i| i.success),
        error: r.error,
        images: r.images,
    }
}

impl ImagesNotice {
    /// The message for an `images=<code>` redirect. Unknown codes show nothing.
    pub fn from_code(code: &str) -> Option<Self> {
        let (text, error) = match code {
            "sent" => (
                "Image update sent. The agent pulls in the background; refresh to see progress.",
                false,
            ),
            "busy" => (
                "The agent is already checking or updating its images.",
                true,
            ),
            "offline" => ("The agent isn't connected.", true),
            "unsupported" => (
                "This agent can't update its images. Update the agent first.",
                true,
            ),
            "check_unsupported" => (
                "This agent version can't check its images without pulling them. Update the agent to use Check now.",
                true,
            ),
            "timeout" => ("The agent didn't answer in time.", true),
            "failed" => (
                "The agent refused the image update. See the coordinator log.",
                true,
            ),
            "check_sent" => (
                "Image check sent. Nothing is pulled; refresh in a moment to see what it found.",
                false,
            ),
            "schedule_saved" => ("Schedule saved.", false),
            _ => return None,
        };
        Some(Self { text, error })
    }
}

fn notice_code(result: &Result<(), SendError>, check: bool) -> &'static str {
    match result {
        Ok(()) if check => "check_sent",
        Ok(()) => "sent",
        Err(SendError::Busy) => "busy",
        Err(SendError::NotConnected) => "offline",
        Err(SendError::Unsupported) => "unsupported",
        Err(SendError::ChecksUnsupported) => "check_unsupported",
        Err(SendError::Timeout) => "timeout",
        Err(SendError::Failed(_)) => "failed",
    }
}

fn back_to_agent(agent_id: &str, code: &str) -> Response {
    Redirect::to(&format!("/admin/agents/{agent_id}?images={code}")).into_response()
}

/// Update now form data.
#[derive(Deserialize)]
pub struct UpdateImagesForm {
    /// One image to update; empty or missing for every image the agent can update
    #[serde(default)]
    image: String,
}

/// Tell the agent to refresh its images now.
pub(crate) async fn update_images(
    State(state): State<Arc<AdminState>>,
    jar: CookieJar,
    Path(agent_id): Path<String>,
    Form(form): Form<UpdateImagesForm>,
) -> Response {
    let Some(session) = check_auth(&state, &jar).await else {
        return Redirect::to("/admin/login").into_response();
    };
    let names: Vec<String> = Some(form.image.trim().to_owned())
        .filter(|n| !n.is_empty())
        .into_iter()
        .collect();
    let result = image_updates::send_update(&state.agent_registry, &agent_id, names.clone()).await;
    info!(
        agent_id = %agent_id,
        images = ?names,
        by = %session.username,
        result = %match &result { Ok(()) => "sent".to_owned(), Err(e) => e.to_string() },
        "Image update requested from admin UI"
    );
    back_to_agent(&agent_id, notice_code(&result, false))
}

/// Tell the agent to check whether its images' sources have changed (Check now). Nothing is pulled.
pub(crate) async fn check_images(
    State(state): State<Arc<AdminState>>,
    jar: CookieJar,
    Path(agent_id): Path<String>,
) -> Response {
    let Some(session) = check_auth(&state, &jar).await else {
        return Redirect::to("/admin/login").into_response();
    };
    let result = image_updates::send_check(&state.agent_registry, &agent_id, Vec::new()).await;
    info!(
        agent_id = %agent_id,
        by = %session.username,
        result = %match &result { Ok(()) => "sent".to_owned(), Err(e) => e.to_string() },
        "Image check requested from admin UI"
    );
    back_to_agent(&agent_id, notice_code(&result, true))
}

/// Schedule form data.
#[derive(Deserialize)]
pub struct ImageScheduleForm {
    /// A checkbox: present when on
    #[serde(default)]
    enabled: Option<String>,
    interval_hours: u32,
}

/// Save the agent's image update schedule.
pub(crate) async fn save_schedule(
    State(state): State<Arc<AdminState>>,
    jar: CookieJar,
    Path(agent_id): Path<String>,
    Form(form): Form<ImageScheduleForm>,
) -> Response {
    let Some(session) = check_auth(&state, &jar).await else {
        return Redirect::to("/admin/login").into_response();
    };
    let enabled = form.enabled.is_some();
    match state
        .image_schedules
        .put(&agent_id, enabled, form.interval_hours, Utc::now())
        .await
    {
        Ok(s) => {
            info!(
                agent_id = %agent_id,
                enabled = s.enabled,
                interval_hours = s.interval_hours,
                next_run_at = ?s.next_run_at,
                by = %session.username,
                "Image update schedule saved from admin UI"
            );
            back_to_agent(&agent_id, "schedule_saved")
        }
        Err(e) => (
            StatusCode::BAD_REQUEST,
            format!("Couldn't save schedule: {e}"),
        )
            .into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::admin::templates::{AgentDetailTemplate, AgentSummary, BaseContext};
    use askama::Template;
    use kuiper_agent_proto::ImageUpdate;

    fn t(s: &str) -> DateTime<Utc> {
        DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc)
    }

    pub(super) fn page(images: ImagesView) -> String {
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
                is_online: images.online,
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
            images: Some(images),
        }
        .render()
        .unwrap()
    }

    pub(super) fn sample() -> ImagesView {
        ImagesView {
            online: true,
            supported: true,
            checks_supported: true,
            images: vec![
                ImageRow {
                    name: "macos-sequoia-xcode".into(),
                    source: "ghcr.io/cirruslabs/macos-sequoia-xcode:latest".into(),
                    updating: true,
                    updated_at: Some(t("2026-12-06T03:00:00Z")),
                    last_error: String::new(),
                    current_digest: "sha256:0123456789abcdef0123".into(),
                    latest_digest: "sha256:fedcba9876543210fedc".into(),
                    update_available: true,
                    checked_at: Some(t("2026-12-07T08:00:00Z")),
                    check_error: String::new(),
                },
                ImageRow {
                    name: "macos-runner-base".into(),
                    source: "ghcr.io/astrohq/macos-runner:15".into(),
                    updating: false,
                    updated_at: None,
                    last_error: "pull failed: unauthorized".into(),
                    current_digest: String::new(),
                    latest_digest: String::new(),
                    update_available: false,
                    checked_at: Some(t("2026-12-07T08:00:00Z")),
                    check_error: "registry: 401 unauthorized".into(),
                },
                ImageRow {
                    name: "scratch-local".into(),
                    source: String::new(),
                    updating: false,
                    updated_at: None,
                    last_error: String::new(),
                    current_digest: String::new(),
                    latest_digest: String::new(),
                    update_available: false,
                    checked_at: None,
                    check_error: String::new(),
                },
                ImageRow {
                    name: "macos-tahoe".into(),
                    source: "ghcr.io/cirruslabs/macos-tahoe-base:latest".into(),
                    updating: false,
                    updated_at: None,
                    last_error: String::new(),
                    current_digest: "sha256:aaaabbbbccccdddd".into(),
                    latest_digest: "sha256:aaaabbbbccccdddd".into(),
                    update_available: false,
                    checked_at: Some(t("2026-12-07T08:00:00Z")),
                    check_error: String::new(),
                },
                ImageRow {
                    name: "macos-fresh".into(),
                    source: "ghcr.io/cirruslabs/macos-fresh:latest".into(),
                    updating: false,
                    updated_at: None,
                    last_error: String::new(),
                    current_digest: String::new(),
                    latest_digest: String::new(),
                    update_available: false,
                    checked_at: None,
                    check_error: String::new(),
                },
            ],
            last_result: Some(ImageResultView {
                finished_at: t("2026-12-07T09:12:00Z"),
                success: false,
                error: String::new(),
                images: vec![
                    ImageUpdate {
                        name: "macos-sequoia-xcode".into(),
                        success: true,
                        error: String::new(),
                        skipped: false,
                    },
                    ImageUpdate {
                        name: "macos-runner-base".into(),
                        success: false,
                        error: "pull failed: unauthorized".into(),
                        skipped: false,
                    },
                    ImageUpdate {
                        name: "macos-tahoe".into(),
                        success: true,
                        error: String::new(),
                        skipped: true,
                    },
                ],
            }),
            last_check: Some(ImageResultView {
                finished_at: t("2026-12-07T08:00:00Z"),
                success: false,
                error: String::new(),
                images: vec![ImageUpdate {
                    name: "macos-runner-base".into(),
                    success: false,
                    error: "registry: 401 unauthorized".into(),
                    skipped: false,
                }],
            }),
            schedule: ImageScheduleView {
                enabled: true,
                interval_hours: 24,
                last_run_at: Some(t("2026-12-07T09:00:00Z")),
                next_run_at: Some(t("2026-12-08T09:00:00Z")),
            },
            notice: ImagesNotice::from_code("sent"),
        }
    }

    #[test]
    fn test_images_card() {
        let html = page(sample());
        assert!(html.contains("Image update sent."));
        assert!(html.contains("ghcr.io/cirruslabs/macos-sequoia-xcode:latest"));
        // one Update per updatable image, plus Update all
        assert_eq!(html.matches(r#"name="image" value="#).count(), 4);
        assert!(html.contains("Update all now"));
        assert!(html.contains("local only, not updatable"));
        assert!(html.contains("macos-runner-base: pull failed: unauthorized"));
        assert!(html.contains(r#"name="enabled" value="on" checked"#));
        assert!(html.contains("/admin/agents/tart-0f3c/images/schedule"));

        // older agent: no buttons, but the schedule can still be set
        let html = page(ImagesView {
            supported: false,
            last_result: None,
            notice: ImagesNotice::from_code("nonsense"),
            ..sample()
        });
        assert!(html.contains("can't update its images"));
        assert!(!html.contains("Update all now"));
        assert!(!html.contains(r#"<div class="alert""#));
        assert!(html.contains("Save schedule"));
    }

    #[test]
    fn test_images_card_digest_check() {
        let html = page(sample());
        // each sourced image's check, short digests, and the header count
        assert!(html.contains("Update available"));
        assert!(html.contains("0123456789ab &rarr; fedcba987654"));
        assert!(html.contains("Check failed"));
        assert!(html.contains("registry: 401 unauthorized"));
        assert!(html.contains("Up to date"));
        assert!(html.contains("aaaabbbbcccc"));
        assert!(html.contains("Not checked"));
        assert!(html.contains("1 update available"));
        // Check now, and the schedule skipping unchanged images
        assert!(html.contains("/admin/agents/tart-0f3c/images/check"));
        assert!(html.contains("Check now"));
        assert!(html.contains("macos-tahoe: already current"));
        assert!(html.contains("macos-sequoia-xcode: updated"));
        assert!(html.contains("Last check"));
        assert!(html.contains("Update changed images every"));

        let html = page(ImagesView {
            notice: ImagesNotice::from_code("check_sent"),
            ..sample()
        });
        assert!(html.contains("Image check sent."));

        // agent from before check_only: Update still offered, Check now isn't
        let html = page(ImagesView {
            checks_supported: false,
            ..sample()
        });
        assert!(html.contains("Update all now"));
        assert!(!html.contains("/images/check"));
        assert!(html.contains("Update the agent to use Check now"));

        // nothing to update: no header count
        let mut quiet = sample();
        quiet.images.retain(|i| !i.update_available);
        assert!(!page(quiet).contains("images-available"));
    }

    #[test]
    fn test_short_digest() {
        use crate::admin::templates::short_digest;
        assert_eq!(short_digest("sha256:0123456789abcdef"), "0123456789ab");
        assert_eq!(short_digest("0123"), "0123");
        assert_eq!(short_digest(""), "-");
    }

    #[test]
    fn test_notice_codes() {
        assert_eq!(notice_code(&Ok(()), false), "sent");
        assert_eq!(notice_code(&Ok(()), true), "check_sent");
        for e in [
            SendError::Busy,
            SendError::NotConnected,
            SendError::Unsupported,
            SendError::ChecksUnsupported,
            SendError::Timeout,
            SendError::Failed("x".into()),
        ] {
            let code = notice_code(&Err(e), true);
            assert!(ImagesNotice::from_code(code).unwrap().error, "{code}");
        }
    }
}
