//! Reads the CPU, memory and VM storage of the machine the agent runs on, for `AgentStatus.host`.
//!
//! For backends whose VMs run on the agent's own machine (tart, libvirt). A backend that drives another machine
//! asks that machine instead.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;

use kuiper_agent_proto::HostMetrics;
use sysinfo::{
    CpuRefreshKind, MINIMUM_CPU_UPDATE_INTERVAL, MemoryRefreshKind, RefreshKind, System,
};

/// The machine the agent runs on.
#[derive(Clone)]
pub struct LocalHost(Arc<Inner>);

struct Inner {
    /// sysinfo's state and when its CPU counters were last read: usage is the change between two reads.
    /// None if sysinfo can't read this machine, then only storage is reported
    system: Option<Mutex<(System, Instant)>>,
    /// Somewhere on the volume the VM disks are on
    storage: PathBuf,
    /// A read is running. The caller can give up on one that hangs, its thread goes on
    reading: AtomicBool,
    cpu_model: String,
    arch: String,
}

impl LocalHost {
    /// `storage` is any path on the volume the VM disks are on. It doesn't have to exist yet.
    pub fn new(storage: impl Into<PathBuf>) -> Self {
        let system = System::new_with_specifics(
            RefreshKind::nothing().with_cpu(CpuRefreshKind::nothing().with_usage()),
        )
        .inspect_err(|e| tracing::warn!("can't read this host's CPU and memory: {e}"))
        .ok();
        let cpu_model = system
            .as_ref()
            .and_then(|system| system.cpus().first())
            .map(|cpu| cpu.brand().trim().to_string())
            .unwrap_or_default();
        Self(Arc::new(Inner {
            system: system.map(|system| Mutex::new((system, Instant::now()))),
            storage: storage.into(),
            reading: AtomicBool::new(false),
            cpu_model,
            arch: arch_name(&System::cpu_arch()),
        }))
    }

    /// CPU usage since the last sample (since [`Self::new`] for the first), memory and storage as they are now.
    /// `sampled_at_ms` is left for the caller. None if the read panicked, or if an earlier read is still stuck.
    pub async fn sample(&self) -> Option<HostMetrics> {
        // asked again too soon, sysinfo keeps its last CPU figure, which is 0 before the first real one
        if let Some(system) = &self.0.system {
            let since = system.lock().unwrap_or_else(PoisonError::into_inner).1;
            tokio::time::sleep(MINIMUM_CPU_UPDATE_INTERVAL.saturating_sub(since.elapsed())).await;
        }

        // statvfs can hang on a dead network mount. one stuck thread is enough, so no new read until it returns
        if self.0.reading.swap(true, Ordering::AcqRel) {
            return None;
        }
        let inner = self.0.clone();
        tokio::task::spawn_blocking(move || {
            let _done = Reading(&inner.reading);
            inner.read()
        })
        .await
        .ok()
    }
}

/// Clears the flag when the read ends, however it ends.
struct Reading<'a>(&'a AtomicBool);

impl Drop for Reading<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

impl Inner {
    fn read(&self) -> HostMetrics {
        let (storage_used_bytes, storage_total_bytes) =
            volume_usage(&self.storage).unwrap_or_default();
        let mut sample = HostMetrics {
            storage_used_bytes,
            storage_total_bytes,
            cpu_model: self.cpu_model.clone(),
            arch: self.arch.clone(),
            ..Default::default()
        };

        if let Some(system) = &self.system {
            let mut guard = system.lock().unwrap_or_else(PoisonError::into_inner);
            let (system, read_at) = &mut *guard;
            system.refresh_cpu_usage();
            *read_at = Instant::now();
            system.refresh_memory_specifics(MemoryRefreshKind::nothing().with_ram());

            sample.cpu_cores = system.cpus().len() as u32;
            sample.cpu_usage = Some((system.global_cpu_usage() / 100.0).clamp(0.0, 1.0));
            sample.memory_used_bytes = system.used_memory();
            sample.memory_total_bytes = system.total_memory();
        }
        sample
    }
}

/// One name per architecture, whatever the OS calls it.
pub fn arch_name(arch: &str) -> String {
    match arch {
        "aarch64" => "arm64",
        "amd64" => "x86_64",
        other => other,
    }
    .to_string()
}

/// Used and total bytes of the volume `path` is on. `path` itself may not exist yet, its nearest parent that does
/// is on the same volume.
#[cfg(unix)]
fn volume_usage(path: &Path) -> Option<(u64, u64)> {
    use std::os::unix::ffi::OsStrExt;

    let existing = path.ancestors().find(|p| p.exists())?;
    let c_path = std::ffi::CString::new(existing.as_os_str().as_bytes()).ok()?;
    let mut stat = std::mem::MaybeUninit::<libc::statvfs>::uninit();

    // SAFETY: `c_path` is NUL-terminated and `stat` is room for one statvfs, read only once the call succeeded
    let stat = unsafe {
        if libc::statvfs(c_path.as_ptr(), stat.as_mut_ptr()) != 0 {
            return None;
        }
        stat.assume_init()
    };

    // `as`: the fields' widths differ between platforms
    let block = stat.f_frsize as u64;
    let total = (stat.f_blocks as u64).saturating_mul(block);

    // f_bavail and not f_bfree: blocks kept back for root aren't room for VM disks
    let free = (stat.f_bavail as u64).saturating_mul(block);
    (total > 0).then(|| (total.saturating_sub(free), total))
}

#[cfg(not(unix))]
fn volume_usage(_path: &Path) -> Option<(u64, u64)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn test_sample_reads_this_machine() {
        let dir = tempfile::tempdir().unwrap();
        let host = LocalHost::new(dir.path().join("not/made/yet"));
        let sample = host.sample().await.unwrap();

        assert!(sample.cpu_cores > 0);
        let cpu = sample.cpu_usage.unwrap();
        assert!((0.0..=1.0).contains(&cpu), "{cpu}");
        assert!(sample.memory_total_bytes > 0);
        assert!(sample.memory_used_bytes > 0);
        assert!(sample.memory_used_bytes <= sample.memory_total_bytes);
        assert!(!sample.arch.is_empty());

        #[cfg(unix)]
        {
            assert!(sample.storage_total_bytes > 0);
            assert!(sample.storage_used_bytes <= sample.storage_total_bytes);
        }
    }

    #[tokio::test]
    async fn test_no_second_read_while_one_is_stuck() {
        let host = LocalHost::new("/");
        host.0.reading.store(true, Ordering::Release);
        assert!(host.sample().await.is_none());

        host.0.reading.store(false, Ordering::Release);
        assert!(host.sample().await.is_some());
        assert!(host.sample().await.is_some());
    }

    #[test]
    fn test_arch_name() {
        assert_eq!(arch_name("aarch64"), "arm64");
        assert_eq!(arch_name("arm64"), "arm64");
        assert_eq!(arch_name("amd64"), "x86_64");
        assert_eq!(arch_name("x86_64"), "x86_64");
        assert_eq!(arch_name("riscv64"), "riscv64");
    }
}
