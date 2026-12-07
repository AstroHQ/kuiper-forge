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

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use kuiper_agent_proto::ImageInfo;
use tokio::sync::{Notify, OwnedRwLockReadGuard, RwLock};
use tracing::{info, warn};

use crate::backend;
use crate::error::{Error, Result};
use crate::host_checks::is_oci_image;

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
}

/// Where a local image's fresh clone is built before it's swapped in.
fn staging_name(image: &str) -> String {
    format!("{image}-kuiper-update")
}

/// Where a local image is moved during the swap, until the new one is in place.
fn old_name(image: &str) -> String {
    format!("{image}-kuiper-old")
}

#[derive(Default)]
struct UpdateState {
    updated_at: i64,
    last_error: String,
    updating: bool,
}

struct Image {
    name: String,
    /// OCI ref to update from. The image itself for an OCI image, None for a local image without a source
    source: Option<String>,
    /// Clones take it shared, the swap exclusive
    clones: Arc<RwLock<()>>,
}

/// Updates the agent's images from their sources and keeps how the last update of each went.
pub struct ImageUpdater {
    tart: Arc<dyn Tart>,
    images: Vec<Image>,
    state: Mutex<HashMap<String, UpdateState>>,
    /// Fired when an image's update state changes, so status is re-sent
    changed: Arc<Notify>,
}

impl ImageUpdater {
    /// `images` are the images the config names (base image and mapping images), `sources` maps local image names to
    /// the OCI ref they're rebuilt from. Sources for images the config doesn't name are ignored.
    pub fn new(
        tart: Arc<dyn Tart>,
        images: impl IntoIterator<Item = String>,
        sources: &HashMap<String, String>,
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
            images: list,
            state: Mutex::new(HashMap::new()),
            changed,
        }
    }

    fn image(&self, name: &str) -> Option<&Image> {
        self.images.iter().find(|image| image.name == name)
    }

    /// Hold while cloning a VM from `image`: an image swap waits for it, and it waits for a swap in progress.
    pub async fn clone_guard(&self, image: &str) -> Option<OwnedRwLockReadGuard<()>> {
        let image = self.image(image)?;
        Some(image.clones.clone().read_owned().await)
    }

    /// The images and how their last update went, for `AgentStatus`.
    pub fn infos(&self) -> Vec<ImageInfo> {
        let state = self.state.lock().unwrap();
        self.images
            .iter()
            .map(|image| {
                let state = state.get(&image.name);
                ImageInfo {
                    name: image.name.clone(),
                    source: image.source.clone().unwrap_or_default(),
                    updated_at: state.map_or(0, |s| s.updated_at),
                    last_error: state.map(|s| s.last_error.clone()).unwrap_or_default(),
                    updating: state.is_some_and(|s| s.updating),
                    ..Default::default()
                }
            })
            .collect()
    }

    /// Update `name` from its source and record how it went.
    pub async fn update(&self, name: &str) -> Result<()> {
        let image = self.image(name).ok_or_else(|| {
            Error::Tart(format!("'{name}' isn't an image this agent's config names"))
        })?;
        let source = image
            .source
            .as_deref()
            .ok_or_else(|| Error::Tart(format!("Image '{name}' has no source to update from")))?;

        self.set_state(name, |state| state.updating = true);
        let result = self.refresh(image, source).await;
        self.set_state(name, |state| {
            state.updating = false;
            match &result {
                Ok(()) => {
                    state.updated_at = SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .map_or(0, |d| d.as_secs() as i64);
                    state.last_error.clear();
                }
                Err(e) => state.last_error = e.to_string(),
            }
        });
        result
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
        if source == image.name {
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

    /// Tart that keeps a set of local VMs and a log of the commands it ran. Commands named in `fail` fail; a pull waits
    /// for a permit when `gate` is set.
    #[derive(Default)]
    struct FakeTart {
        vms: Mutex<HashSet<String>>,
        log: Mutex<Vec<String>>,
        fail: Mutex<HashSet<String>>,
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
            self.run(format!("pull {image}"))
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
    }

    const OCI: &str = "ghcr.io/cirruslabs/macos-sequoia-xcode:16";
    const SOURCE: &str = "ghcr.io/org/xcode-base:latest";

    fn updater(tart: Arc<FakeTart>) -> ImageUpdater {
        let sources = HashMap::from([("xcode".to_string(), SOURCE.to_string())]);
        ImageUpdater::new(
            tart,
            [OCI, "xcode", "plain", OCI].map(String::from),
            &sources,
            Arc::new(Notify::new()),
        )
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
}
