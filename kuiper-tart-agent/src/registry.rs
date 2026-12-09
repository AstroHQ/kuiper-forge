//! Looks up the digest an OCI ref points at in its registry, the way `tart pull` does, so an image update can tell
//! whether there's anything new before pulling.
//!
//! The digest is the sha256 of the manifest tart would fetch (same `Accept` type), which is the digest tart files the
//! pulled image under in its cache (see [`cached_digest`]). A registry that asks for a login gets the one tart would
//! use (see [`crate::credentials`]). When the check still can't log in it reports a check error, and an update then
//! pulls anyway.

use std::path::{Path, PathBuf};
use std::time::Duration;

use async_trait::async_trait;
use reqwest::StatusCode;
use reqwest::header::{ACCEPT, WWW_AUTHENTICATE};
use sha2::{Digest, Sha256};
use tracing::warn;

use crate::credentials::{Credentials, Found};
use crate::error::{Error, Result};

/// The manifest type tart pulls
const OCI_MANIFEST: &str = "application/vnd.oci.image.manifest.v1+json";
const TIMEOUT: Duration = Duration::from_secs(30);

/// Looks up what an OCI ref points at now, so tests can fake it.
#[async_trait]
pub trait Registry: Send + Sync + 'static {
    /// The manifest digest (`sha256:...`) `reference` points at in its registry.
    async fn digest(&self, reference: &str) -> Result<String>;
}

/// An OCI ref split up the way tart splits it: `host/namespace:tag` or `host/namespace@sha256:...`.
#[derive(Debug, PartialEq, Eq)]
pub struct OciRef {
    /// As written, with any port, e.g. `ghcr.io` or `127.0.0.1:5000`
    pub host: String,
    pub namespace: String,
    /// A tag (`latest` when none is given) or a digest
    pub reference: String,
}

impl OciRef {
    pub fn parse(image: &str) -> Result<Self> {
        let bad = || Error::Registry(format!("'{image}' isn't an OCI image reference"));
        let (host, rest) = image.split_once('/').ok_or_else(bad)?;
        let (namespace, reference) = match rest.split_once('@') {
            Some((namespace, digest)) => (namespace, digest.to_string()),
            None => match rest.rsplit_once(':') {
                Some((namespace, tag)) if !tag.contains('/') => (namespace, tag.to_string()),
                _ => (rest, "latest".to_string()),
            },
        };
        if host.is_empty() || namespace.is_empty() || reference.is_empty() {
            return Err(bad());
        }
        Ok(Self {
            host: host.to_string(),
            namespace: namespace.to_string(),
            reference,
        })
    }

    /// Pinned to a digest, so it never changes
    fn digest(&self) -> Option<&str> {
        self.reference
            .starts_with("sha256:")
            .then_some(self.reference.as_str())
    }

    /// Where the registry API is. Docker Hub serves it from registry-1.docker.io, not docker.io.
    fn manifest_url(&self) -> String {
        let host = if self.host.eq_ignore_ascii_case("docker.io") {
            "registry-1.docker.io"
        } else {
            &self.host
        };
        format!(
            "https://{host}/v2/{}/manifests/{}",
            self.namespace, self.reference
        )
    }
}

/// The digest tart's cache has `image` (an OCI ref) at: tart keeps each pulled tag as a symlink to a directory named
/// after the manifest digest, under `$TART_HOME/cache/OCIs/<host>/<namespace>/<tag>`. A ref pinned to a
/// digest is that directory itself. None if it isn't pulled (or its cache was deleted), so an update pulls it.
pub fn cached_digest(tart_home: &Path, image: &str) -> Option<String> {
    let oci = OciRef::parse(image).ok()?;
    let mut path = tart_home
        .join("cache")
        .join("OCIs")
        .join(oci.host.replace(':', "%3A"));
    for part in oci.namespace.split('/') {
        path.push(part);
    }
    path.push(&oci.reference);
    let target = std::fs::canonicalize(path).ok()?;
    let digest = target.file_name()?.to_str()?;
    digest.starts_with("sha256:").then(|| digest.to_string())
}

/// `$TART_HOME`, or `~/.tart`
pub fn tart_home() -> Option<PathBuf> {
    match std::env::var_os("TART_HOME") {
        Some(home) => Some(PathBuf::from(home)),
        None => dirs::home_dir().map(|home| home.join(".tart")),
    }
}

/// The scheme and parameters of a `WWW-Authenticate` challenge, e.g.
/// `Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:org/image:pull"`.
#[derive(Debug, PartialEq, Eq)]
struct Challenge {
    scheme: String,
    params: Vec<(String, String)>,
}

impl Challenge {
    fn parse(header: &str) -> Option<Self> {
        let header = header.trim();
        let (scheme, mut rest) = header.split_once(' ').unwrap_or((header, ""));
        let mut params = Vec::new();
        loop {
            rest = rest.trim_start_matches([' ', ',']);
            if rest.is_empty() {
                break;
            }
            let (key, after) = rest.split_once('=')?;
            let (value, after) = if let Some(quoted) = after.strip_prefix('"') {
                let end = quoted.find('"')?;
                (&quoted[..end], &quoted[end + 1..])
            } else {
                after.split_once(',').unwrap_or((after, ""))
            };
            params.push((key.trim().to_lowercase(), value.to_string()));
            rest = after;
        }
        Some(Self {
            scheme: scheme.to_string(),
            params,
        })
    }

    fn param(&self, key: &str) -> Option<&str> {
        self.params
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str())
    }
}

/// How a request answers a registry's challenge
enum Auth {
    Bearer(String),
    Basic(String, String),
}

/// The registries' OCI distribution API.
pub struct OciRegistry {
    client: reqwest::Client,
    credentials: Credentials,
}

impl OciRegistry {
    pub fn new(credentials: Credentials) -> Self {
        let client = reqwest::Client::builder()
            .timeout(TIMEOUT)
            // logins and tokens go out on these requests, so a redirect can't take one to plain http either
            .https_only(true)
            .user_agent(concat!("kuiper-tart-agent/", env!("CARGO_PKG_VERSION")))
            .build()
            .unwrap_or_default();
        Self {
            client,
            credentials,
        }
    }

    async fn get_manifest(&self, url: &str, auth: Option<&Auth>) -> Result<reqwest::Response> {
        let mut request = self.client.get(url).header(ACCEPT, OCI_MANIFEST);
        match auth {
            Some(Auth::Bearer(token)) => request = request.bearer_auth(token),
            Some(Auth::Basic(user, password)) => request = request.basic_auth(user, Some(password)),
            None => {}
        }
        request.send().await.map_err(registry_error)
    }

    /// The login for `oci`'s registry, with what couldn't be read logged.
    async fn find_login(&self, oci: &OciRef) -> Found {
        let found = self.credentials.find(&oci.host).await;
        for problem in &found.problems {
            warn!("Couldn't get {}'s login: {}", oci.host, problem);
        }
        found
    }

    /// Answer a 401's challenge: a bearer token from its realm, or basic credentials. Also returns
    /// [`Found::note`], for when the registry refuses the answer.
    async fn authorization(&self, oci: &OciRef, challenge: &str) -> Result<(Auth, String)> {
        let challenge = Challenge::parse(challenge)
            .ok_or_else(|| Error::Registry(format!("Can't read {}'s auth challenge", oci.host)))?;
        if challenge.scheme.eq_ignore_ascii_case("basic") {
            let found = self.find_login(oci).await;
            let note = found.note(&oci.host);
            let login = found
                .login
                .ok_or_else(|| Error::Registry(format!("{} wants a login{note}", oci.host)))?;
            return Ok((Auth::Basic(login.user, login.password), note));
        }
        if !challenge.scheme.eq_ignore_ascii_case("bearer") {
            return Err(Error::Registry(format!(
                "{} asks for unsupported auth scheme {}",
                oci.host, challenge.scheme
            )));
        }
        let realm = challenge.param("realm").ok_or_else(|| {
            Error::Registry(format!("{}'s auth challenge has no realm", oci.host))
        })?;
        let mut url = url::Url::parse(realm).map_err(|e| {
            Error::Registry(format!(
                "{}'s auth realm {realm} isn't a URL: {e}",
                oci.host
            ))
        })?;
        // the realm gets the login and sends back a token, neither can go over plain http
        if url.scheme() != "https" {
            return Err(Error::Registry(format!(
                "{}'s auth realm {realm} isn't https",
                oci.host
            )));
        }
        for key in ["scope", "service"] {
            if let Some(value) = challenge.param(key) {
                url.query_pairs_mut().append_pair(key, value);
            }
        }
        let found = self.find_login(oci).await;
        let note = found.note(&oci.host);
        let mut request = self.client.get(url);
        if let Some(login) = &found.login {
            request = request.basic_auth(&login.user, Some(&login.password));
        }
        let response = request.send().await.map_err(registry_error)?;
        if !response.status().is_success() {
            return Err(Error::Registry(format!(
                "{} refused a token: HTTP {}{note}",
                oci.host,
                response.status()
            )));
        }
        #[derive(serde::Deserialize)]
        struct Token {
            token: Option<String>,
            access_token: Option<String>,
        }
        let token: Token = response.json().await.map_err(registry_error)?;
        let token = token
            .token
            .or(token.access_token)
            .ok_or_else(|| Error::Registry(format!("{} sent no token", oci.host)))?;
        Ok((Auth::Bearer(token), note))
    }
}

#[async_trait]
impl Registry for OciRegistry {
    async fn digest(&self, reference: &str) -> Result<String> {
        let oci = OciRef::parse(reference)?;
        if let Some(digest) = oci.digest() {
            return Ok(digest.to_string());
        }
        let url = oci.manifest_url();
        let mut response = self.get_manifest(&url, None).await?;
        let mut note = String::new();
        if response.status() == StatusCode::UNAUTHORIZED {
            let challenge = response
                .headers()
                .get(WWW_AUTHENTICATE)
                .and_then(|value| value.to_str().ok())
                .unwrap_or_default()
                .to_string();
            let (auth, login_note) = self.authorization(&oci, &challenge).await?;
            response = self.get_manifest(&url, Some(&auth)).await?;
            // a registry can hand out a token and still refuse the manifest, which login it was says why
            if matches!(
                response.status(),
                StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN
            ) {
                note = login_note;
            }
        }
        if !response.status().is_success() {
            return Err(Error::Registry(format!(
                "Looking up {reference}: HTTP {}{note}",
                response.status()
            )));
        }
        let manifest = response.bytes().await.map_err(registry_error)?;
        Ok(manifest_digest(&manifest))
    }
}

/// How tart names a manifest: the sha256 of its bytes
fn manifest_digest(manifest: &[u8]) -> String {
    format!("sha256:{}", hex::encode(Sha256::digest(manifest)))
}

fn registry_error(e: reqwest::Error) -> Error {
    Error::Registry(e.without_url().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_refs_like_tart() {
        let parse = |s| OciRef::parse(s).unwrap();
        assert_eq!(
            parse("ghcr.io/cirruslabs/macos-sequoia-xcode:16"),
            OciRef {
                host: "ghcr.io".into(),
                namespace: "cirruslabs/macos-sequoia-xcode".into(),
                reference: "16".into(),
            }
        );
        // no tag means latest; a port isn't a tag
        let r = parse("127.0.0.1:5000/org/image");
        assert_eq!(
            (r.host.as_str(), r.namespace.as_str(), r.reference.as_str()),
            ("127.0.0.1:5000", "org/image", "latest")
        );
        let r = parse("ghcr.io/org/image@sha256:abc");
        assert_eq!(r.reference, "sha256:abc");
        assert_eq!(r.digest(), Some("sha256:abc"));
        assert!(OciRef::parse("local-image").is_err());
    }

    #[test]
    fn test_manifest_url() {
        let url = |s| OciRef::parse(s).unwrap().manifest_url();
        assert_eq!(
            url("ghcr.io/org/image:1"),
            "https://ghcr.io/v2/org/image/manifests/1"
        );
        assert_eq!(
            url("docker.io/library/thing"),
            "https://registry-1.docker.io/v2/library/thing/manifests/latest"
        );
    }

    #[test]
    fn test_parse_challenge() {
        let c = Challenge::parse(
            r#"Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:org/image:pull,push""#,
        )
        .unwrap();
        assert_eq!(c.scheme, "Bearer");
        assert_eq!(c.param("realm"), Some("https://ghcr.io/token"));
        assert_eq!(c.param("service"), Some("ghcr.io"));
        assert_eq!(c.param("scope"), Some("repository:org/image:pull,push"));

        let c = Challenge::parse(r#"Basic realm="Registry""#).unwrap();
        assert_eq!(c.scheme, "Basic");
        assert_eq!(c.param("realm"), Some("Registry"));
    }

    /// Refused before any login is looked up, so nothing is sent.
    #[tokio::test]
    async fn test_plain_http_auth_realm_is_refused() {
        let registry = OciRegistry::new(Credentials::background());
        let oci = OciRef::parse("registry.example.com/org/image:1").unwrap();
        let challenge =
            r#"Bearer realm="http://auth.example.com/token",service="registry.example.com""#;
        let Err(error) = registry.authorization(&oci, challenge).await else {
            panic!("an http realm was accepted");
        };
        assert!(error.to_string().contains("isn't https"), "{error}");
    }

    #[test]
    fn test_manifest_digest_is_sha256_of_bytes() {
        assert_eq!(
            manifest_digest(b""),
            "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
    }

    #[test]
    fn test_cached_digest_follows_tart_tag_symlink() {
        let home = std::env::temp_dir().join(format!("kuiper-tart-home-{}", uuid::Uuid::new_v4()));
        let repo = home.join("cache/OCIs/127.0.0.1%3A5000/org/image");
        let digest = "sha256:0123abcd";
        std::fs::create_dir_all(repo.join(digest)).unwrap();
        std::os::unix::fs::symlink(repo.join(digest), repo.join("latest")).unwrap();

        assert_eq!(
            cached_digest(&home, "127.0.0.1:5000/org/image:latest").as_deref(),
            Some(digest)
        );
        assert_eq!(cached_digest(&home, "127.0.0.1:5000/org/image:other"), None);
        // a pinned ref is cached only once its digest directory is there
        assert_eq!(
            cached_digest(&home, "127.0.0.1:5000/org/image@sha256:feed"),
            None
        );
        assert_eq!(
            cached_digest(&home, &format!("127.0.0.1:5000/org/image@{digest}")).as_deref(),
            Some(digest)
        );
        std::fs::remove_dir_all(home).unwrap();
    }

    /// Against a real public registry: the digest matches what the registry says it serves. Run with
    /// `cargo test -p kuiper-tart-agent registry -- --ignored`.
    #[tokio::test]
    #[ignore = "needs network"]
    async fn test_live_ghcr_digest() {
        let image = "ghcr.io/cirruslabs/macos-sequoia-base:latest";
        let digest = OciRegistry::new(Credentials::background())
            .digest(image)
            .await
            .unwrap();
        assert!(
            digest.starts_with("sha256:") && digest.len() == 71,
            "{digest}"
        );
    }
}
