//! Keeps the agent's logs directory bounded.
//!
//! Three kinds of files pile up there:
//! - `runner-<vm>-<timestamp>.log`, one per job. Removed after `logging.retention_days`, and only the newest
//!   `logging.max_runner_logs` are kept, so a busy host doesn't hold thousands of them inside the retention window.
//! - `launchd-stdout.log` / `launchd-stderr.log`, written by launchd (see install.rs). launchd never rotates them and
//!   stdout gets a copy of every agent log line, so they grow forever. Once one is over [`LAUNCHD_LOG_MAX_BYTES`] it's
//!   emptied; launchd opens them with O_APPEND, so it keeps writing from the start. The same lines are in the daily
//!   agent logs.
//! - `kuiper-tart-agent.<date>.log`, the agent's own daily logs. tracing-appender's `max_log_files` prunes those.
//!
//! A runner log that a job is still writing to is registered with [`ActiveLog`] and never removed, so a quiet job's
//! log isn't unlinked while newer jobs push it past the limit.

use std::collections::BTreeSet;
use std::ffi::{OsStr, OsString};
use std::path::Path;
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, SystemTime};

use tracing::{info, warn};

/// launchd's stdout/stderr files are emptied once they're bigger than this.
pub const LAUNCHD_LOG_MAX_BYTES: u64 = 50 * 1024 * 1024;

const LAUNCHD_LOGS: [&str; 2] = ["launchd-stdout.log", "launchd-stderr.log"];

/// What to keep in the logs directory.
#[derive(Debug, Clone, Copy)]
pub struct LogPolicy {
    /// Runner logs older than this many days are removed
    pub retention_days: u32,
    /// At most this many finished runner logs are kept, newest first (logs still being written are never removed).
    /// 0 means no limit
    pub max_runner_logs: u32,
    /// launchd's stdout/stderr files are emptied once they're bigger than this
    pub launchd_max_bytes: u64,
}

/// What a prune did.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct PruneReport {
    pub expired: usize,
    pub over_limit: usize,
    pub truncated: usize,
}

/// File names of runner logs that a job is still writing to.
static ACTIVE_LOGS: Mutex<BTreeSet<OsString>> = Mutex::new(BTreeSet::new());

fn active_logs() -> MutexGuard<'static, BTreeSet<OsString>> {
    ACTIVE_LOGS.lock().unwrap_or_else(|e| e.into_inner())
}

fn is_active(name: &OsStr) -> bool {
    active_logs().contains(name)
}

/// Marks a runner log as in use until dropped; [`prune_logs`] leaves it alone meanwhile. Keyed by file name, which
/// carries the VM name and start time.
pub struct ActiveLog(Option<OsString>);

impl ActiveLog {
    pub fn register(path: &Path) -> Self {
        let name = path.file_name().map(OsStr::to_os_string);
        if let Some(name) = &name {
            active_logs().insert(name.clone());
        }
        Self(name)
    }
}

impl Drop for ActiveLog {
    fn drop(&mut self) {
        if let Some(name) = &self.0 {
            active_logs().remove(name);
        }
    }
}

fn is_runner_log(name: &str) -> bool {
    name.starts_with("runner-") && name.ends_with(".log")
}

/// Prune `log_dir` as of `now`.
pub fn prune_logs(log_dir: &Path, policy: &LogPolicy, now: SystemTime) -> PruneReport {
    let mut report = PruneReport::default();
    let entries = match std::fs::read_dir(log_dir) {
        Ok(e) => e,
        Err(e) => {
            warn!("Failed to read log directory for cleanup: {e}");
            return report;
        }
    };

    let cutoff = now - Duration::from_secs(policy.retention_days as u64 * 86400);
    let mut kept = Vec::new();
    for entry in entries.flatten() {
        let file_name = entry.file_name();
        let name = file_name.to_string_lossy();
        let Ok(meta) = entry.metadata() else { continue };
        if !meta.is_file() {
            continue;
        }
        if is_runner_log(&name) {
            if is_active(&file_name) {
                continue;
            }
            let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
            if modified < cutoff {
                if remove(&entry.path()) {
                    report.expired += 1;
                }
            } else {
                kept.push((modified, entry.path()));
            }
        } else if LAUNCHD_LOGS.contains(&name.as_ref()) && meta.len() > policy.launchd_max_bytes {
            match std::fs::OpenOptions::new()
                .write(true)
                .open(entry.path())
                .and_then(|f| f.set_len(0))
            {
                Ok(()) => report.truncated += 1,
                Err(e) => warn!("Failed to truncate {}: {e}", entry.path().display()),
            }
        }
    }

    let max = policy.max_runner_logs as usize;
    if max > 0 && kept.len() > max {
        // newest first, by mtime then name (names carry the start time)
        kept.sort_by(|a, b| b.cmp(a));
        for (_, path) in &kept[max..] {
            if remove(path) {
                report.over_limit += 1;
            }
        }
    }
    report
}

fn remove(path: &Path) -> bool {
    match std::fs::remove_file(path) {
        Ok(()) => true,
        Err(e) => {
            warn!("Failed to remove old log {}: {e}", path.display());
            false
        }
    }
}

/// Prune `log_dir` now and log what was removed.
pub fn cleanup_logs(log_dir: &Path, policy: &LogPolicy) {
    let report = prune_logs(log_dir, policy, SystemTime::now());
    if report.expired > 0 {
        info!(
            "Cleaned up {} runner log file(s) older than {} days",
            report.expired, policy.retention_days
        );
    }
    if report.over_limit > 0 {
        info!(
            "Cleaned up {} runner log file(s) over the limit of {}",
            report.over_limit, policy.max_runner_logs
        );
    }
    if report.truncated > 0 {
        info!(
            "Emptied {} launchd log file(s) over {} MiB",
            report.truncated,
            policy.launchd_max_bytes / (1024 * 1024)
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    const DAY: Duration = Duration::from_secs(86400);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new() -> Self {
            let dir =
                std::env::temp_dir().join(format!("kuiper-log-prune-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }

        /// Write `name` with `len` bytes, last modified `age` before `now`.
        fn file(&self, name: &str, len: usize, now: SystemTime, age: Duration) -> PathBuf {
            let path = self.0.join(name);
            std::fs::write(&path, vec![b'x'; len]).unwrap();
            let f = std::fs::File::options().write(true).open(&path).unwrap();
            f.set_modified(now - age).unwrap();
            path
        }

        fn names(&self) -> Vec<String> {
            let mut names: Vec<String> = std::fs::read_dir(&self.0)
                .unwrap()
                .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            names
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn policy(max_runner_logs: u32) -> LogPolicy {
        LogPolicy {
            retention_days: 14,
            max_runner_logs,
            launchd_max_bytes: 100,
        }
    }

    #[test]
    fn log_prune_removes_runner_logs_past_retention() {
        let dir = TempDir::new();
        let now = SystemTime::now();
        dir.file("runner-old-2026-11-01_000000.log", 10, now, 20 * DAY);
        dir.file("runner-new-2026-12-09_000000.log", 10, now, DAY);
        let report = prune_logs(&dir.0, &policy(0), now);
        assert_eq!(report.expired, 1);
        assert_eq!(dir.names(), vec!["runner-new-2026-12-09_000000.log"]);
    }

    #[test]
    fn log_prune_keeps_only_newest_runner_logs_over_the_limit() {
        let dir = TempDir::new();
        let now = SystemTime::now();
        for i in 0..10u64 {
            dir.file(
                &format!("runner-vm{i}-x.log"),
                10,
                now,
                Duration::from_secs(60 * (i + 1)),
            );
        }
        let report = prune_logs(&dir.0, &policy(3), now);
        assert_eq!(report.over_limit, 7);
        assert_eq!(
            dir.names(),
            vec!["runner-vm0-x.log", "runner-vm1-x.log", "runner-vm2-x.log"]
        );
    }

    #[test]
    fn log_prune_zero_limit_keeps_every_runner_log_in_retention() {
        let dir = TempDir::new();
        let now = SystemTime::now();
        for i in 0..5u64 {
            dir.file(
                &format!("runner-vm{i}-x.log"),
                10,
                now,
                Duration::from_secs(60 * (i + 1)),
            );
        }
        assert_eq!(prune_logs(&dir.0, &policy(0), now), PruneReport::default());
        assert_eq!(dir.names().len(), 5);
    }

    #[test]
    fn log_prune_empties_launchd_logs_over_the_cap() {
        let dir = TempDir::new();
        let now = SystemTime::now();
        let stdout = dir.file("launchd-stdout.log", 500, now, Duration::ZERO);
        let stderr = dir.file("launchd-stderr.log", 50, now, Duration::ZERO);
        let report = prune_logs(&dir.0, &policy(0), now);
        assert_eq!(report.truncated, 1);
        assert_eq!(std::fs::metadata(&stdout).unwrap().len(), 0);
        assert_eq!(std::fs::metadata(&stderr).unwrap().len(), 50);
    }

    #[test]
    fn log_prune_leaves_agent_logs_and_other_files_alone() {
        let dir = TempDir::new();
        let now = SystemTime::now();
        dir.file("kuiper-tart-agent.2026-11-01.log", 500, now, 40 * DAY);
        dir.file("notes.txt", 500, now, 40 * DAY);
        dir.file("runner-vm-x.txt", 500, now, 40 * DAY);
        std::fs::create_dir(dir.0.join("runner-dir.log")).unwrap();
        assert_eq!(prune_logs(&dir.0, &policy(1), now), PruneReport::default());
        assert_eq!(
            dir.names(),
            vec![
                "kuiper-tart-agent.2026-11-01.log",
                "notes.txt",
                "runner-dir.log",
                "runner-vm-x.txt"
            ]
        );
    }

    #[test]
    fn log_prune_keeps_active_runner_log_over_the_limit() {
        // A quiet job's log is older than a newer job's, but it's still being written to.
        let dir = TempDir::new();
        let now = SystemTime::now();
        let active = dir.file("runner-busy-x.log", 10, now, Duration::from_secs(600));
        let guard = ActiveLog::register(&active);
        dir.file("runner-new-x.log", 10, now, Duration::from_secs(60));
        let report = prune_logs(&dir.0, &policy(1), now);
        assert!(active.exists(), "active runner log was deleted");
        assert_eq!(report.over_limit, 0);

        // once the job is done it's an ordinary log again
        drop(guard);
        let report = prune_logs(&dir.0, &policy(1), now);
        assert_eq!(report.over_limit, 1);
        assert!(!active.exists());
    }
}
