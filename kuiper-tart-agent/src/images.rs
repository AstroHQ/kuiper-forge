//! Coordinator-driven image updates (UpdateImages). Only images the agent's config names are updated, each from its
//! source:
//!
//! - An OCI image (`ghcr.io/org/image:tag`) is its own source: `tart pull` refreshes the tag in tart's cache, and the
//!   next clone uses it.
//! - A local image with a source in `tart.image_sources` is rebuilt from it: pull the source, clone it to a staging
//!   name, then swap the staging clone in under the local name. The swap waits for any clone from the local image
//!   that's in progress, and new clones wait for the swap, so no runner is cloned from a half-swapped image. Running
//!   VMs are their own copies and aren't touched.
//! - A local image without a source can't be updated.
//!
//! Each update first looks up the source's digest in its registry and skips the image when it's already built from
//! that digest. An OCI image's current digest is the one tart's cache has for it; a local image's is recorded in a
//! state file when it's rebuilt, since tart doesn't keep what a clone came from. A local image with no record (set up
//! by hand) counts as out of date, so its first update rebuilds and records it. A check that fails (say, a private
//! registry the agent has no login for) doesn't stop the update: tart pulls with its own credentials.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use kuiper_agent_lib::vm_agent::ImageUpdateOutcome;
use kuiper_agent_proto::ImageInfo;
use serde::{Deserialize, Serialize};
use tokio::sync::{Notify, OwnedRwLockReadGuard, RwLock};
use tracing::{info, warn};

use crate::backend;
use crate::error::{Error, Result};
use crate::host_checks::is_oci_image;
use crate::registry::{self, Registry};

/// The tart commands an image update runs, so tests can fake them.
#[async_trait]
pub trait Tart: Send + Sync + 'static {
    /// `tart pull`
    async fn pull(&self, image: &str) -> Result<()>;
    /// `tart clone`
    async fn clone_image(&self, source: &str, target: &str) -> Result<()>;
    /// `tart rename`
    async fn rename(&self, from: &str, to: &str) -> Result<()>;
    /// `tart delete`
    async fn delete(&self, name: &str) -> Result<()>;
    /// Whether a local VM named `name` exists (`tart list`)
    async fn exists(&self, name: &str) -> Result<bool>;
    /// The manifest digest tart's cache has for the OCI ref `image`, None if it isn't pulled
    fn cached_digest(&self, image: &str) -> Option<String>;
}

/// The real tart CLI.
pub struct TartCli;

#[async_trait]
impl Tart for TartCli {
    async fn pull(&self, image: &str) -> Result<()> {
        backend::tart_pull(image).await
    }
    async fn clone_image(&self, source: &str, target: &str) -> Result<()> {
        backend::tart_clone(source, target).await
    }
    async fn rename(&self, from: &str, to: &str) -> Result<()> {
        backend::tart_rename(from, to).await
    }
    async fn delete(&self, name: &str) -> Result<()> {
        backend::tart_delete(name).await
    }
    async fn exists(&self, name: &str) -> Result<bool> {
        backend::tart_vm_exists(name).await
    }
    fn cached_digest(&self, image: &str) -> Option<String> {
        registry::cached_digest(&registry::tart_home()?, image)
    }
}

/// Where a local image's fresh clone is built before it's swapped in.
fn staging_name(image: &str) -> String {
    format!("{image}-kuiper-update")
}

/// Where a local image is moved during the swap, until the new one is in place.
fn old_name(image: &str) -> String {
    format!("{image}-kuiper-old")
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

#[derive(Default)]
struct UpdateState {
    updated_at: i64,
    last_error: String,
    updating: bool,
    /// The source's digest at the last check (or pull)
    latest_digest: String,
    checked_at: i64,
    check_error: String,
}

/// What a local image was last built from
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct BuiltFrom {
    source: String,
    digest: String,
}

/// The digest each local image was last built from, kept in a JSON file so it outlives the agent run.
struct BuiltDigests {
    path: Option<PathBuf>,
    images: HashMap<String, BuiltFrom>,
}

impl BuiltDigests {
    fn load(path: Option<PathBuf>) -> Self {
        let images = path
            .as_ref()
            .and_then(|path| match std::fs::read(path) {
                Ok(json) => serde_json::from_slice(&json)
                    .inspect_err(|e| warn!("Ignoring unreadable {}: {}", path.display(), e))
                    .ok(),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
                Err(e) => {
                    warn!("Couldn't read {}: {}", path.display(), e);
                    None
                }
            })
            .unwrap_or_default();
        Self { path, images }
    }

    /// The digest `name` was built from, if it was built from `source` (a changed source means a rebuild)
    fn get(&self, name: &str, source: &str) -> Option<&str> {
        self.images
            .get(name)
            .filter(|built| built.source == source)
            .map(|built| built.digest.as_str())
    }

    fn record(&mut self, name: &str, source: &str, digest: &str) {
        self.images.insert(
            name.to_string(),
            BuiltFrom {
                source: source.to_string(),
                digest: digest.to_string(),
            },
        );
        if let Some(path) = &self.path
            && let Err(e) = self.save(path)
        {
            warn!("Couldn't save image digests to {}: {}", path.display(), e);
        }
    }

    fn save(&self, path: &std::path::Path) -> std::io::Result<()> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, serde_json::to_vec_pretty(&self.images)?)?;
        std::fs::rename(tmp, path)
    }
}

struct Image {
    name: String,
    /// OCI ref to update from. The image itself for an OCI image, None for a local image without a source
    source: Option<String>,
    /// Clones take it shared, the swap exclusive
    clones: Arc<RwLock<()>>,
}

impl Image {
    fn is_oci(&self) -> bool {
        self.source.as_deref() == Some(self.name.as_str())
    }
}

/// Updates the agent's images from their sources and keeps how the last check and update of each went.
pub struct ImageUpdater {
    tart: Arc<dyn Tart>,
    registry: Arc<dyn Registry>,
    images: Vec<Image>,
    state: Mutex<HashMap<String, UpdateState>>,
    built: Mutex<BuiltDigests>,
    /// Fired when an image's update state changes, so status is re-sent
    changed: Arc<Notify>,
}

impl ImageUpdater {
    /// `images` are the images the config names (base image and mapping images), `sources` maps local image names to
    /// the OCI ref they're rebuilt from. Sources for images the config doesn't name are ignored. `digests_file` keeps
    /// the digest each local image was built from (None: kept in memory only).
    pub fn new(
        tart: Arc<dyn Tart>,
        registry: Arc<dyn Registry>,
        images: impl IntoIterator<Item = String>,
        sources: &HashMap<String, String>,
        digests_file: Option<PathBuf>,
        changed: Arc<Notify>,
    ) -> Self {
        let mut list: Vec<Image> = Vec::new();
        for name in images {
            if list.iter().any(|image| image.name == name) {
                continue;
            }
            let source = if is_oci_image(&name) {
                Some(name.clone())
            } else {
                sources.get(&name).cloned()
            };
            list.push(Image {
                name,
                source,
                clones: Arc::new(RwLock::new(())),
            });
        }
        for name in sources.keys() {
            if !list.iter().any(|image| &image.name == name) {
                warn!(
                    "tart.image_sources names '{}', which no image mapping or base_image uses; ignoring it",
                    name
                );
            }
        }
        Self {
            tart,
            registry,
            images: list,
            state: Mutex::new(HashMap::new()),
            built: Mutex::new(BuiltDigests::load(digests_file)),
            changed,
        }
    }

    fn image(&self, name: &str) -> Option<&Image> {
        self.images.iter().find(|image| image.name == name)
    }

    /// The image `name` and its source, if it's one this agent can update.
    fn updatable(&self, name: &str) -> Result<(&Image, &str)> {
        let image = self.image(name).ok_or_else(|| {
            Error::Tart(format!("'{name}' isn't an image this agent's config names"))
        })?;
        let source = image
            .source
            .as_deref()
            .ok_or_else(|| Error::Tart(format!("Image '{name}' has no source to update from")))?;
        Ok((image, source))
    }

    /// Hold while cloning a VM from `image`: an image swap waits for it, and it waits for a swap in progress.
    pub async fn clone_guard(&self, image: &str) -> Option<OwnedRwLockReadGuard<()>> {
        let image = self.image(image)?;
        Some(image.clones.clone().read_owned().await)
    }

    /// The source digest `image` was last pulled or built from, if known.
    fn current_digest(&self, image: &Image) -> Option<String> {
        let source = image.source.as_deref()?;
        if image.is_oci() {
            self.tart.cached_digest(source)
        } else {
            self.built
                .lock()
                .unwrap()
                .get(&image.name, source)
                .map(String::from)
        }
    }

    /// The images and how their last check and update went, for `AgentStatus`.
    pub fn infos(&self) -> Vec<ImageInfo> {
        let current: Vec<_> = self
            .images
            .iter()
            .map(|image| self.current_digest(image).unwrap_or_default())
            .collect();
        let state = self.state.lock().unwrap();
        self.images
            .iter()
            .zip(current)
            .map(|(image, current_digest)| {
                let state = state.get(&image.name);
                let latest_digest = state.map(|s| s.latest_digest.clone()).unwrap_or_default();
                ImageInfo {
                    name: image.name.clone(),
                    source: image.source.clone().unwrap_or_default(),
                    updated_at: state.map_or(0, |s| s.updated_at),
                    last_error: state.map(|s| s.last_error.clone()).unwrap_or_default(),
                    updating: state.is_some_and(|s| s.updating),
                    update_available: !latest_digest.is_empty() && latest_digest != current_digest,
                    current_digest,
                    latest_digest,
                    checked_at: state.map_or(0, |s| s.checked_at),
                    check_error: state.map(|s| s.check_error.clone()).unwrap_or_default(),
                }
            })
            .collect()
    }

    /// Look up `name`'s source digest in its registry, without pulling anything, and record it.
    pub async fn check(&self, name: &str) -> Result<()> {
        let (image, source) = self.updatable(name)?;
        self.check_source(&image.name, source).await.map(|_| ())
    }

    async fn check_source(&self, name: &str, source: &str) -> Result<String> {
        let result = self.registry.digest(source).await;
        self.set_state(name, |state| match &result {
            Ok(digest) => {
                state.latest_digest = digest.clone();
                state.checked_at = now();
                state.check_error.clear();
            }
            Err(e) => state.check_error = e.to_string(),
        });
        result
    }

    /// Update `name` from its source unless it's already current, and record how it went.
    pub async fn update(&self, name: &str) -> Result<ImageUpdateOutcome> {
        let (image, source) = self.updatable(name)?;

        self.set_state(name, |state| state.updating = true);
        let result = self.update_from(image, source).await;
        self.set_state(name, |state| {
            state.updating = false;
            match &result {
                Ok(outcome) => {
                    if *outcome == ImageUpdateOutcome::Updated {
                        state.updated_at = now();
                    }
                    state.last_error.clear();
                }
                Err(e) => state.last_error = e.to_string(),
            }
        });
        result
    }

    async fn update_from(&self, image: &Image, source: &str) -> Result<ImageUpdateOutcome> {
        let latest = match self.check_source(&image.name, source).await {
            Ok(latest) => Some(latest),
            Err(e) => {
                warn!(
                    "Couldn't look up {}'s digest, pulling it anyway: {}",
                    source, e
                );
                None
            }
        };
        if let Some(latest) = &latest
            && self.current_digest(image).as_ref() == Some(latest)
            // a local image that's gone (an interrupted swap) is rebuilt whatever its record says
            && (image.is_oci() || self.tart.exists(&image.name).await?)
        {
            info!("Image {} is already built from {}", image.name, latest);
            return Ok(ImageUpdateOutcome::AlreadyCurrent);
        }

        self.refresh(image, source).await?;

        // what was pulled; the checked digest if tart's cache can't say
        if let Some(digest) = self.tart.cached_digest(source).or(latest) {
            if !image.is_oci() {
                self.built
                    .lock()
                    .unwrap()
                    .record(&image.name, source, &digest);
            }
            self.set_state(&image.name, |state| state.latest_digest = digest);
        }
        Ok(ImageUpdateOutcome::Updated)
    }

    fn set_state(&self, name: &str, change: impl FnOnce(&mut UpdateState)) {
        change(
            self.state
                .lock()
                .unwrap()
                .entry(name.to_string())
                .or_default(),
        );
        self.changed.notify_one();
    }

    async fn refresh(&self, image: &Image, source: &str) -> Result<()> {
        info!("Pulling {} for image {}", source, image.name);
        self.tart.pull(source).await?;
        if image.is_oci() {
            // an OCI image: the pull was the update
            return Ok(());
        }
        let staging = staging_name(&image.name);
        // left over from an update that didn't finish
        let _ = self.tart.delete(&staging).await;
        info!("Cloning {} to {}", source, staging);
        if let Err(e) = self.tart.clone_image(source, &staging).await {
            let _ = self.tart.delete(&staging).await;
            return Err(e);
        }

        info!("Swapping {} in as {}", staging, image.name);
        let _swap = image.clones.write().await;
        let result = self.swap(&image.name, &staging).await;
        if result.is_err() {
            let _ = self.tart.delete(&staging).await;
        }
        result
    }

    /// Move `staging` in as `name`, keeping the old image until the new one is in place. When `name` is missing (a
    /// swap stopped between its renames, or a new host) the staging clone goes straight in, and a leftover old copy
    /// is only deleted once the new image is in place.
    async fn swap(&self, name: &str, staging: &str) -> Result<()> {
        let old = old_name(name);
        if !self.tart.exists(name).await? {
            self.tart.rename(staging, name).await?;
            let _ = self.tart.delete(&old).await;
            return Ok(());
        }
        let _ = self.tart.delete(&old).await;
        self.tart.rename(name, &old).await?;
        if let Err(e) = self.tart.rename(staging, name).await {
            if let Err(restore) = self.tart.rename(&old, name).await {
                warn!("Couldn't put {} back as {}: {}", old, name, restore);
            }
            return Err(e);
        }
        if let Err(e) = self.tart.delete(&old).await {
            warn!("Couldn't delete the old copy {} of {}: {}", old, name, e);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::time::Duration;

    /// Tart that keeps a set of local VMs and a log of the commands it ran. Commands named in `fail` fail. It's the
    /// registry too: `remote` is what each ref points at there (a lookup of any other ref fails), and a pull copies
    /// that into `cache`, tart's cache.
    #[derive(Default)]
    struct FakeTart {
        vms: Mutex<HashSet<String>>,
        log: Mutex<Vec<String>>,
        fail: Mutex<HashSet<String>>,
        remote: Mutex<HashMap<String, String>>,
        cache: Mutex<HashMap<String, String>>,
    }

    impl FakeTart {
        fn with_vms(vms: &[&str]) -> Arc<Self> {
            let tart = Self::default();
            tart.vms
                .lock()
                .unwrap()
                .extend(vms.iter().map(|v| v.to_string()));
            Arc::new(tart)
        }

        /// `image` now points at `digest` in its registry
        fn publish(&self, image: &str, digest: &str) {
            self.remote
                .lock()
                .unwrap()
                .insert(image.to_string(), digest.to_string());
        }

        fn fail_on(&self, command: &str) {
            self.fail.lock().unwrap().insert(command.to_string());
        }

        fn run(&self, command: String) -> Result<()> {
            let failed = self.fail.lock().unwrap().contains(&command);
            self.log.lock().unwrap().push(command.clone());
            if failed {
                return Err(Error::Tart(format!("{command} failed: boom")));
            }
            Ok(())
        }

        fn log(&self) -> Vec<String> {
            self.log.lock().unwrap().clone()
        }

        fn vms(&self) -> Vec<String> {
            let mut vms: Vec<_> = self.vms.lock().unwrap().iter().cloned().collect();
            vms.sort();
            vms
        }
    }

    #[async_trait]
    impl Tart for FakeTart {
        async fn pull(&self, image: &str) -> Result<()> {
            self.run(format!("pull {image}"))?;
            if let Some(digest) = self.remote.lock().unwrap().get(image) {
                self.cache
                    .lock()
                    .unwrap()
                    .insert(image.to_string(), digest.clone());
            }
            Ok(())
        }
        async fn clone_image(&self, source: &str, target: &str) -> Result<()> {
            self.run(format!("clone {source} {target}"))?;
            self.vms.lock().unwrap().insert(target.to_string());
            Ok(())
        }
        async fn rename(&self, from: &str, to: &str) -> Result<()> {
            self.run(format!("rename {from} {to}"))?;
            let mut vms = self.vms.lock().unwrap();
            if !vms.remove(from) {
                return Err(Error::Tart(format!("no VM {from}")));
            }
            vms.insert(to.to_string());
            Ok(())
        }
        async fn delete(&self, name: &str) -> Result<()> {
            self.run(format!("delete {name}"))?;
            if !self.vms.lock().unwrap().remove(name) {
                return Err(Error::Tart(format!("no VM {name}")));
            }
            Ok(())
        }
        async fn exists(&self, name: &str) -> Result<bool> {
            Ok(self.vms.lock().unwrap().contains(name))
        }
        fn cached_digest(&self, image: &str) -> Option<String> {
            self.cache.lock().unwrap().get(image).cloned()
        }
    }

    #[async_trait]
    impl Registry for FakeTart {
        async fn digest(&self, reference: &str) -> Result<String> {
            if self
                .fail
                .lock()
                .unwrap()
                .contains(&format!("digest {reference}"))
            {
                return Err(Error::Registry("registry down".into()));
            }
            self.remote
                .lock()
                .unwrap()
                .get(reference)
                .cloned()
                .ok_or_else(|| Error::Registry(format!("{reference}: HTTP 404 Not Found")))
        }
    }

    const OCI: &str = "ghcr.io/cirruslabs/macos-sequoia-xcode:16";
    const SOURCE: &str = "ghcr.io/org/xcode-base:latest";

    const D1: &str = "sha256:1111";
    const D2: &str = "sha256:2222";

    fn updater(tart: Arc<FakeTart>) -> ImageUpdater {
        updater_with_file(tart, None)
    }

    fn updater_with_file(tart: Arc<FakeTart>, digests_file: Option<PathBuf>) -> ImageUpdater {
        let sources = HashMap::from([("xcode".to_string(), SOURCE.to_string())]);
        ImageUpdater::new(
            tart.clone(),
            tart,
            [OCI, "xcode", "plain", OCI].map(String::from),
            &sources,
            digests_file,
            Arc::new(Notify::new()),
        )
    }

    fn temp_file(name: &str) -> PathBuf {
        std::env::temp_dir()
            .join(format!("kuiper-images-test-{}", uuid::Uuid::new_v4()))
            .join(name)
    }

    fn info(updater: &ImageUpdater, name: &str) -> ImageInfo {
        updater
            .infos()
            .into_iter()
            .find(|i| i.name == name)
            .unwrap()
    }

    #[test]
    fn test_infos_list_each_image_and_its_source() {
        let infos = updater(FakeTart::with_vms(&[])).infos();
        let sources: Vec<_> = infos
            .iter()
            .map(|i| (i.name.as_str(), i.source.as_str()))
            .collect();
        assert_eq!(sources, [(OCI, OCI), ("xcode", SOURCE), ("plain", "")]);
        assert!(infos.iter().all(|i| i.updated_at == 0 && !i.updating));
    }

    #[tokio::test]
    async fn test_oci_image_is_pulled() {
        let tart = FakeTart::with_vms(&[]);
        let updater = updater(tart.clone());
        updater.update(OCI).await.unwrap();
        assert_eq!(tart.log(), [format!("pull {OCI}")]);
        let info = &updater.infos()[0];
        assert!(info.updated_at > 0);
        assert!(info.last_error.is_empty());
    }

    #[tokio::test]
    async fn test_local_image_with_source_is_swapped() {
        let tart = FakeTart::with_vms(&["xcode"]);
        let updater = updater(tart.clone());
        updater.update("xcode").await.unwrap();
        assert_eq!(
            tart.log(),
            [
                format!("pull {SOURCE}"),
                "delete xcode-kuiper-update".to_string(),
                format!("clone {SOURCE} xcode-kuiper-update"),
                "delete xcode-kuiper-old".to_string(),
                "rename xcode xcode-kuiper-old".to_string(),
                "rename xcode-kuiper-update xcode".to_string(),
                "delete xcode-kuiper-old".to_string(),
            ]
        );
        // only the new image is left
        assert_eq!(tart.vms(), ["xcode"]);
        assert!(updater.infos()[1].updated_at > 0);
    }

    #[tokio::test]
    async fn test_local_image_without_source_is_refused() {
        let tart = FakeTart::with_vms(&["plain"]);
        let updater = updater(tart.clone());
        let err = updater.update("plain").await.unwrap_err();
        assert!(err.to_string().contains("no source"), "{err}");
        assert!(updater.update("other").await.is_err());
        assert!(tart.log().is_empty());
    }

    #[tokio::test]
    async fn test_swap_waits_for_clone_in_progress() {
        let tart = FakeTart::with_vms(&["xcode"]);
        let updater = Arc::new(updater(tart.clone()));

        // a runner is being cloned from xcode
        let clone = updater.clone_guard("xcode").await.unwrap();
        let update = {
            let updater = updater.clone();
            tokio::spawn(async move { updater.update("xcode").await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!update.is_finished(), "the swap must wait for the clone");
        assert!(
            updater.infos()[1].updating,
            "status shows the update running"
        );
        // pulling and staging happen meanwhile; the old image isn't touched yet
        assert_eq!(
            tart.log().last().unwrap(),
            &format!("clone {SOURCE} xcode-kuiper-update")
        );
        assert_eq!(tart.vms(), ["xcode", "xcode-kuiper-update"]);

        drop(clone);
        update.await.unwrap().unwrap();
        assert_eq!(tart.vms(), ["xcode"]);
        assert!(!updater.infos()[1].updating);
    }

    #[tokio::test]
    async fn test_failed_pull_is_reported_and_image_kept() {
        let tart = FakeTart::with_vms(&["xcode"]);
        tart.fail_on(&format!("pull {SOURCE}"));
        let updater = updater(tart.clone());
        let err = updater.update("xcode").await.unwrap_err();
        assert!(err.to_string().contains("boom"), "{err}");
        let info = &updater.infos()[1];
        assert!(info.last_error.contains("boom"), "{}", info.last_error);
        assert_eq!(info.updated_at, 0);
        assert_eq!(tart.vms(), ["xcode"]);
    }

    #[tokio::test]
    async fn test_failed_swap_puts_old_image_back() {
        let tart = FakeTart::with_vms(&["xcode"]);
        tart.fail_on("rename xcode-kuiper-update xcode");
        let updater = updater(tart.clone());
        assert!(updater.update("xcode").await.is_err());
        // the old image is back under its name and the staging clone is gone
        assert_eq!(tart.vms(), ["xcode"]);
        assert!(
            tart.log()
                .contains(&"rename xcode-kuiper-old xcode".to_string())
        );
        assert!(!updater.infos()[1].last_error.is_empty());

        // a later update clears the error
        tart.fail.lock().unwrap().clear();
        updater.update("xcode").await.unwrap();
        assert!(updater.infos()[1].last_error.is_empty());
    }

    /// Found in review (Nye): a local image that's missing under its own name (an agent stopped between the two
    /// renames of a swap, or a new host whose local image was never built) must still update from its source, and
    /// the only remaining copy (`-kuiper-old`) must not be deleted first.
    #[tokio::test]
    async fn test_update_rebuilds_a_missing_local_image() {
        // interrupted swap: only the old copy is left
        let tart = FakeTart::with_vms(&["xcode-kuiper-old"]);
        let images = updater(tart.clone());
        let result = images.update("xcode").await;
        assert!(
            tart.vms().contains(&"xcode".to_string()),
            "the image is gone after the update: vms {:?}, result {:?}, log {:?}",
            tart.vms(),
            result,
            tart.log()
        );
        result.unwrap();

        // new host: the local image was never built
        let tart = FakeTart::with_vms(&[]);
        let images = updater(tart.clone());
        images.update("xcode").await.unwrap();
        assert_eq!(tart.vms(), ["xcode"]);
    }

    #[tokio::test]
    async fn test_oci_image_is_skipped_until_its_digest_changes() {
        let tart = FakeTart::with_vms(&[]);
        tart.publish(OCI, D1);
        let updater = updater(tart.clone());

        assert_eq!(
            updater.update(OCI).await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert_eq!(tart.log(), [format!("pull {OCI}")]);
        let first = info(&updater, OCI);
        assert_eq!(
            (first.current_digest.as_str(), first.latest_digest.as_str()),
            (D1, D1)
        );
        assert!(!first.update_available);
        assert!(first.checked_at > 0);

        // nothing new: nothing pulled
        assert_eq!(
            updater.update(OCI).await.unwrap(),
            ImageUpdateOutcome::AlreadyCurrent
        );
        assert_eq!(tart.log().len(), 1, "{:?}", tart.log());
        assert_eq!(info(&updater, OCI).updated_at, first.updated_at);

        // a new push to the tag: a check shows it, and the next update pulls it
        tart.publish(OCI, D2);
        updater.check(OCI).await.unwrap();
        let checked = info(&updater, OCI);
        assert!(checked.update_available);
        assert_eq!(
            (
                checked.current_digest.as_str(),
                checked.latest_digest.as_str()
            ),
            (D1, D2)
        );
        assert_eq!(tart.log().len(), 1, "a check pulls nothing");
        assert_eq!(
            updater.update(OCI).await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert_eq!(tart.log().len(), 2);
        assert!(!info(&updater, OCI).update_available);
    }

    #[tokio::test]
    async fn test_local_image_records_its_digest_and_skips_after_a_restart() {
        let file = temp_file("image-digests.json");
        let tart = FakeTart::with_vms(&["xcode"]);
        tart.publish(SOURCE, D1);

        // set up by hand: no record, so an update is due and the first one rebuilds
        let updater = updater_with_file(tart.clone(), Some(file.clone()));
        updater.check("xcode").await.unwrap();
        let before = info(&updater, "xcode");
        assert!(before.update_available);
        assert_eq!(before.current_digest, "");
        assert_eq!(
            updater.update("xcode").await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert_eq!(tart.vms(), ["xcode"]);
        assert_eq!(info(&updater, "xcode").current_digest, D1);
        let rebuilt = tart.log().len();

        // the agent restarts: the record is read back, and an unchanged source is skipped
        let updater = updater_with_file(tart.clone(), Some(file.clone()));
        assert_eq!(info(&updater, "xcode").current_digest, D1);
        assert_eq!(
            updater.update("xcode").await.unwrap(),
            ImageUpdateOutcome::AlreadyCurrent
        );
        assert_eq!(tart.log().len(), rebuilt, "{:?}", tart.log());

        // a new source digest rebuilds it
        tart.publish(SOURCE, D2);
        assert_eq!(
            updater.update("xcode").await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert!(tart.log().len() > rebuilt);
        assert_eq!(info(&updater, "xcode").current_digest, D2);
        std::fs::remove_dir_all(file.parent().unwrap()).unwrap();
    }

    #[tokio::test]
    async fn test_record_for_another_source_or_a_missing_image_rebuilds() {
        let file = temp_file("image-digests.json");
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(
            &file,
            format!(r#"{{"xcode": {{"source": "ghcr.io/org/old-base:1", "digest": "{D1}"}}}}"#),
        )
        .unwrap();
        let tart = FakeTart::with_vms(&["xcode"]);
        tart.publish(SOURCE, D1);

        // built from another source than the config names now
        let updater = updater_with_file(tart.clone(), Some(file.clone()));
        assert_eq!(info(&updater, "xcode").current_digest, "");
        assert_eq!(
            updater.update("xcode").await.unwrap(),
            ImageUpdateOutcome::Updated
        );

        // recorded as current, but the image is gone (a swap stopped between its renames)
        tart.vms.lock().unwrap().clear();
        tart.vms.lock().unwrap().insert("xcode-kuiper-old".into());
        assert_eq!(
            updater.update("xcode").await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert_eq!(tart.vms(), ["xcode"]);
        std::fs::remove_dir_all(file.parent().unwrap()).unwrap();
    }

    #[tokio::test]
    async fn test_failed_check_is_reported_and_update_still_pulls() {
        let tart = FakeTart::with_vms(&[]);
        tart.publish(OCI, D1);
        tart.fail_on(&format!("digest {OCI}"));
        let updater = updater(tart.clone());

        let err = updater.check(OCI).await.unwrap_err();
        assert!(err.to_string().contains("registry down"), "{err}");
        let checked = info(&updater, OCI);
        assert!(checked.check_error.contains("registry down"));
        assert!(!checked.update_available);
        assert_eq!(checked.checked_at, 0);
        assert!(tart.log().is_empty());

        // tart may have a login the agent doesn't: the update pulls anyway
        assert_eq!(
            updater.update(OCI).await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert_eq!(tart.log(), [format!("pull {OCI}")]);
        assert_eq!(info(&updater, OCI).current_digest, D1);

        // a later check that works clears the error
        tart.fail.lock().unwrap().clear();
        updater.check(OCI).await.unwrap();
        assert!(info(&updater, OCI).check_error.is_empty());
    }

    #[tokio::test]
    async fn test_check_refuses_images_it_cant_update() {
        let updater = updater(FakeTart::with_vms(&["plain"]));
        assert!(updater.check("plain").await.is_err());
        assert!(updater.check("other").await.is_err());
    }

    /// Jeremy's setup: a local image used by a `[[tart.image_mappings]]` entry (not the base image), rebuilt from its
    /// `[tart.image_sources]` entry.
    #[tokio::test]
    async fn test_image_mapping_local_image_with_source_updates() {
        let config: crate::config::TartConfig = toml::from_str(
            r#"
base_image = "ghcr.io/cirruslabs/macos-sequoia-base:latest"

[[image_mappings]]
labels = ["xcode-16"]
image = "xcode-16-local"

[image_sources]
"xcode-16-local" = "ghcr.io/org/xcode-16:latest"
"#,
        )
        .unwrap();
        // the images TartBackend::new hands the updater
        let labels = vec!["self-hosted".to_string(), "macos".to_string()];
        let images = kuiper_agent_lib::labels::capabilities(
            &labels,
            &config.base_image,
            &config.image_mappings,
        )
        .into_iter()
        .map(|capability| capability.id);
        let tart = FakeTart::with_vms(&["xcode-16-local"]);
        tart.publish("ghcr.io/org/xcode-16:latest", D1);
        let updater = ImageUpdater::new(
            tart.clone(),
            tart.clone(),
            images,
            &config.image_sources,
            None,
            Arc::new(Notify::new()),
        );

        let mapped = info(&updater, "xcode-16-local");
        assert_eq!(mapped.source, "ghcr.io/org/xcode-16:latest");
        assert_eq!(
            updater.update("xcode-16-local").await.unwrap(),
            ImageUpdateOutcome::Updated
        );
        assert!(
            tart.log()
                .contains(&"rename xcode-16-local-kuiper-update xcode-16-local".to_string()),
            "{:?}",
            tart.log()
        );
        assert_eq!(tart.vms(), ["xcode-16-local"]);
        assert_eq!(info(&updater, "xcode-16-local").current_digest, D1);
    }
}
