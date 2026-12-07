//! Admin UI for coordinator-managed image updates (#47): the Images card on the agent page, Update now, and the
//! per-agent schedule.

use crate::admin::middleware::AdminState;
use crate::admin::routes::check_auth;
use crate::admin::templates::{
    ImageResultView, ImageRow, ImageScheduleView, ImagesNotice, ImagesView,
};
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
            })
            .collect(),
        last_result: live.last_result.map(|r| ImageResultView {
            finished_at: r.finished_at,
            success: r.success && r.images.iter().all(|i| i.success),
            error: r.error,
            images: r.images,
        }),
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

impl ImagesNotice {
    /// The message for an `images=<code>` redirect. Unknown codes show nothing.
    pub fn from_code(code: &str) -> Option<Self> {
        let (text, error) = match code {
            "sent" => (
                "Image update sent. The agent pulls in the background; refresh to see progress.",
                false,
            ),
            "busy" => ("The agent is already updating its images.", true),
            "offline" => ("The agent isn't connected.", true),
            "unsupported" => (
                "This agent can't update its images. Update the agent first.",
                true,
            ),
            "timeout" => ("The agent didn't answer in time.", true),
            "failed" => (
                "The agent refused the image update. See the coordinator log.",
                true,
            ),
            "schedule_saved" => ("Schedule saved.", false),
            _ => return None,
        };
        Some(Self { text, error })
    }
}

fn notice_code(result: &Result<(), SendError>) -> &'static str {
    match result {
        Ok(()) => "sent",
        Err(SendError::Busy) => "busy",
        Err(SendError::NotConnected) => "offline",
        Err(SendError::Unsupported) => "unsupported",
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
    back_to_agent(&agent_id, notice_code(&result))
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
            images: vec![
                ImageRow {
                    name: "macos-sequoia-xcode".into(),
                    source: "ghcr.io/cirruslabs/macos-sequoia-xcode:latest".into(),
                    updating: true,
                    updated_at: Some(t("2026-12-06T03:00:00Z")),
                    last_error: String::new(),
                },
                ImageRow {
                    name: "macos-runner-base".into(),
                    source: "ghcr.io/astrohq/macos-runner:15".into(),
                    updating: false,
                    updated_at: None,
                    last_error: "pull failed: unauthorized".into(),
                },
                ImageRow {
                    name: "scratch-local".into(),
                    source: String::new(),
                    updating: false,
                    updated_at: None,
                    last_error: String::new(),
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
                ],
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
        assert_eq!(html.matches(r#"name="image" value="#).count(), 2);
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
    fn test_notice_codes() {
        assert_eq!(notice_code(&Ok(())), "sent");
        for e in [
            SendError::Busy,
            SendError::NotConnected,
            SendError::Unsupported,
            SendError::Timeout,
            SendError::Failed("x".into()),
        ] {
            let code = notice_code(&Err(e));
            assert!(ImagesNotice::from_code(code).unwrap().error, "{code}");
        }
    }
}
