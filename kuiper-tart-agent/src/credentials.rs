//! Registry logins, found where `tart pull` finds them, so a digest check can log in wherever a pull can.
//!
//! tart's order (`lookupCredentials` in its Registry.swift): `TART_REGISTRY_USERNAME`/`PASSWORD`, then
//! `~/.docker/config.json` (`auths`, then `credHelpers`), then the keychain item `tart login` saves. Like tart, a
//! place that fails is skipped; the failure is kept so a refused login can say why.
//!
//! The keychain is read with `/usr/bin/security`, not the Security framework. macOS ties "Always Allow" to the
//! signature of the binary that reads the item, and ours is ad hoc, so it changes with every release and the prompt
//! would come back after each agent update. Allowing `security` once covers `check-images` and the LaunchAgent.

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::{Output, Stdio};
use std::time::Duration;

use base64::{Engine, engine::general_purpose::STANDARD as BASE64};
use regex::Regex;
use serde::Deserialize;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

/// What to do on the host when the keychain won't hand over a login
const ALLOW_HINT: &str =
    "run `kuiper-tart-agent check-images` on this host and choose Always Allow";

const SECURITY: &str = "/usr/bin/security";
/// `security`'s exit code for "The specified item could not be found in the keychain"
const SECURITY_NOT_FOUND: i32 = 44;
/// The label `tart login` gives its keychain items
const KEYCHAIN_LABEL: &str = "Tart Credentials";
/// Where docker keeps Docker Hub logins, even after `docker login docker.io`
const DOCKER_HUB_AUTH_KEY: &str = "https://index.docker.io/v1/";
/// How long the agent waits on a credential helper or the keychain. Nobody may be there to answer macOS's prompt
const BACKGROUND_WAIT: Duration = Duration::from_secs(10);

/// A registry login. No `Debug`, so the password can't end up in a log.
pub struct Login {
    pub user: String,
    pub password: String,
    /// Where it came from, for error messages
    pub from: &'static str,
}

/// What looking for a host's login found.
pub struct Found {
    pub login: Option<Login>,
    /// Why the places that were tried and failed couldn't give one
    pub problems: Vec<String>,
}

impl Found {
    /// Ends a "the registry refused us" error with which login was used, or why there wasn't one.
    pub fn note(&self, host: &str) -> String {
        match &self.login {
            Some(login) => format!(" (login from {})", login.from),
            None if self.problems.is_empty() => {
                format!(" (no login found, `tart login {host}` saves one)")
            }
            None => format!(" ({})", self.problems.join("; ")),
        }
    }
}

/// Looks up registry logins.
pub struct Credentials {
    /// How long a credential helper or the keychain gets to answer. None waits for as long as it takes
    wait: Option<Duration>,
    /// Reads an environment variable. Tests give one that finds nothing, so a login in their own environment
    /// isn't used
    env: fn(&str) -> Option<String>,
    /// `~/.docker/config.json`
    docker_config: Option<PathBuf>,
    /// The `security` program, which tests fake
    security: PathBuf,
}

impl Credentials {
    fn new(wait: Option<Duration>) -> Self {
        Self {
            wait,
            env: |name| std::env::var(name).ok(),
            docker_config: dirs::home_dir().map(|home| home.join(".docker/config.json")),
            security: PathBuf::from(SECURITY),
        }
    }

    /// For the running agent: gives up on a keychain prompt nobody answers.
    pub fn background() -> Self {
        Self::new(Some(BACKGROUND_WAIT))
    }

    /// For a command someone is running: waits while they answer macOS's keychain prompt.
    pub fn interactive() -> Self {
        Self::new(None)
    }

    /// The first login tart's places give for `host`. A later place is only asked when the ones before it gave
    /// nothing, so the keychain doesn't prompt for a login that isn't needed.
    pub async fn find(&self, host: &str) -> Found {
        let mut problems = Vec::new();
        let mut login =
            env_login(host, self.env).map(|login| (login, "TART_REGISTRY_USERNAME/PASSWORD"));
        if login.is_none() {
            match self.docker_login(host).await {
                Ok(found) => login = found.map(|login| (login, "~/.docker/config.json")),
                Err(problem) => problems.push(problem),
            }
        }
        if login.is_none() {
            match self.keychain_login(host).await {
                Ok(found) => login = found.map(|login| (login, "the keychain")),
                Err(problem) => problems.push(problem),
            }
        }
        Found {
            login: login.map(|((user, password), from)| Login {
                user,
                password,
                from,
            }),
            problems,
        }
    }

    async fn docker_login(&self, host: &str) -> Result<Option<(String, String)>, String> {
        let Some(path) = &self.docker_config else {
            return Ok(None);
        };
        let config = match std::fs::read(path) {
            Ok(config) => config,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("can't read {}: {e}", path.display())),
        };
        let config: DockerConfig = serde_json::from_slice(&config)
            .map_err(|e| format!("can't read {}: {e}", path.display()))?;
        if let Some(login) = config.auth(host) {
            return Ok(Some(login));
        }
        match config.helper(host) {
            Some(helper) => {
                self.helper_login(&format!("docker-credential-{helper}"), host)
                    .await
            }
            None => Ok(None),
        }
    }

    /// Ask a docker credential helper: `program get` with the host on stdin.
    async fn helper_login(
        &self,
        program: &str,
        host: &str,
    ) -> Result<Option<(String, String)>, String> {
        let output = self
            .run(Command::new(program).arg("get"), Some(&format!("{host}\n")))
            .await?;
        if !output.status.success() {
            // how helpers say they have no entry, which isn't a failure
            let stdout = String::from_utf8_lossy(&output.stdout);
            if stdout.trim() == "credentials not found in native keychain" {
                return Ok(None);
            }
            return Err(format!("{program} failed ({})", output.status));
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "PascalCase")]
        struct Answer {
            username: String,
            secret: String,
        }
        let answer: Answer = serde_json::from_slice(&output.stdout)
            .map_err(|e| format!("can't read {program}'s answer: {e}"))?;
        Ok(Some((answer.username, answer.secret)))
    }

    /// The login `tart login` saved: an https internet password for the host, labelled "Tart Credentials".
    async fn keychain_login(&self, host: &str) -> Result<Option<(String, String)>, String> {
        if !cfg!(target_os = "macos") {
            return Ok(None);
        }
        let find = |password: bool| {
            let mut command = Command::new(&self.security);
            command.args(["find-internet-password", "-s", host, "-r", "htps"]);
            command.args(["-l", KEYCHAIN_LABEL]);
            if password {
                command.arg("-w");
            }
            command
        };

        // without -w it only prints the item's attributes, which macOS never asks about
        let output = self.run(&mut find(false), None).await?;
        if !output.status.success() {
            if output.status.code() == Some(SECURITY_NOT_FOUND) {
                return Ok(None);
            }
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(format!("can't search the keychain: {}", stderr.trim()));
        }
        let user = keychain_account(&String::from_utf8_lossy(&output.stdout))
            .ok_or_else(|| format!("the keychain's login for {host} has no account name"))?;

        // reading the password is what macOS asks about, until `security` is allowed for this item
        let output = self.run(&mut find(true), None).await.map_err(|e| {
            format!("{e}, macOS may be asking to let it read {host}'s login; {ALLOW_HINT}")
        })?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(format!(
                "the keychain won't give {host}'s login ({}); {ALLOW_HINT}",
                stderr.trim()
            ));
        }
        let password = String::from_utf8_lossy(&output.stdout);
        let password = password.strip_suffix('\n').unwrap_or(&password);
        Ok(Some((user, password.to_string())))
    }

    /// Run `command` (with `input` on stdin) until it exits or `self.wait` is over, when it's killed.
    async fn run(&self, command: &mut Command, input: Option<&str>) -> Result<Output, String> {
        let program = command
            .as_std()
            .get_program()
            .to_string_lossy()
            .into_owned();
        let mut child = command
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| format!("can't run {program}: {e}"))?;
        if let (Some(input), Some(mut stdin)) = (input, child.stdin.take()) {
            // a program that exits without reading it says why in its exit status
            let _ = stdin.write_all(input.as_bytes()).await;
        }
        let output = child.wait_with_output();
        let output = match self.wait {
            Some(wait) => tokio::time::timeout(wait, output)
                .await
                .map_err(|_| format!("{program} didn't answer"))?,
            None => output.await,
        };
        output.map_err(|e| format!("{program} failed: {e}"))
    }
}

/// tart's `TART_REGISTRY_USERNAME`/`PASSWORD`, for `host` (all hosts unless `TART_REGISTRY_HOSTNAME` names another)
fn env_login(host: &str, env: fn(&str) -> Option<String>) -> Option<(String, String)> {
    if let Some(only) = env("TART_REGISTRY_HOSTNAME")
        && only != host
    {
        return None;
    }
    Some((
        env("TART_REGISTRY_USERNAME")?,
        env("TART_REGISTRY_PASSWORD")?,
    ))
}

/// The account name in `security find-internet-password`'s attributes: `"acct"<blob>="name"`, or
/// `"acct"<blob>=0x<hex>  "<escaped>"` when the name isn't plain ASCII.
fn keychain_account(attributes: &str) -> Option<String> {
    let value = attributes
        .lines()
        .find_map(|line| line.trim().strip_prefix("\"acct\"<blob>="))?;
    if let Some(hex) = value.strip_prefix("0x") {
        let hex = hex.split_whitespace().next()?;
        return String::from_utf8(hex::decode(hex).ok()?).ok();
    }
    Some(value.strip_prefix('"')?.strip_suffix('"')?.to_string())
}

/// The parts of `~/.docker/config.json` tart reads. It doesn't read `credsStore`, so neither does this.
#[derive(Deserialize)]
struct DockerConfig {
    auths: Option<HashMap<String, DockerAuth>>,
    #[serde(rename = "credHelpers")]
    cred_helpers: Option<HashMap<String, String>>,
}

#[derive(Deserialize)]
struct DockerAuth {
    /// base64 of `user:password`
    auth: Option<String>,
}

impl DockerConfig {
    /// The `auths` login for `host`.
    fn auth(&self, host: &str) -> Option<(String, String)> {
        let auths = self.auths.as_ref()?;
        let entry = auths
            .get(host)
            // docker also stores keys as URLs, like "https://ghcr.io"
            .or_else(|| {
                auths
                    .iter()
                    .find(|(key, _)| auth_key_host(key) == host)
                    .map(|(_, auth)| auth)
            })
            .or_else(|| {
                host.eq_ignore_ascii_case("docker.io")
                    .then(|| auths.get(DOCKER_HUB_AUTH_KEY))
                    .flatten()
            })?;
        let decoded = BASE64.decode(entry.auth.as_ref()?).ok()?;
        let (user, password) = std::str::from_utf8(&decoded).ok()?.split_once(':')?;
        Some((user.to_string(), password.to_string()))
    }

    /// The `credHelpers` program for `host`. tart also reads each key as a regex for the whole host.
    fn helper(&self, host: &str) -> Option<&str> {
        let helpers = self.cred_helpers.as_ref()?;
        helpers
            .get(host)
            .or_else(|| {
                helpers
                    .iter()
                    .find(|(pattern, _)| {
                        Regex::new(&format!("^(?:{pattern})$")).is_ok_and(|re| re.is_match(host))
                    })
                    .map(|(_, helper)| helper)
            })
            .map(String::as_str)
    }
}

/// The host of an `auths` key: the key without its scheme and path
fn auth_key_host(key: &str) -> &str {
    let key = key.split_once("://").map_or(key, |(_, rest)| rest);
    key.split('/').next().unwrap_or(key)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn docker_config(json: &str) -> DockerConfig {
        serde_json::from_str(json).unwrap()
    }

    fn login(user: &str, password: &str) -> Option<(String, String)> {
        Some((user.to_string(), password.to_string()))
    }

    #[test]
    fn test_docker_auths_match_like_tart() {
        // "user:pa:ss", the password keeps its colon
        let config = docker_config(
            r#"{"auths": {
                "ghcr.io": {"auth": "dXNlcjpwYTpzcw=="},
                "https://registry.example.com/v2/": {"auth": "dXNlcjpwYTpzcw=="},
                "https://index.docker.io/v1/": {"auth": "dXNlcjpwYTpzcw=="},
                "empty.example.com": {}
            }, "credsStore": "osxkeychain"}"#,
        );
        assert_eq!(config.auth("ghcr.io"), login("user", "pa:ss"));
        assert_eq!(config.auth("registry.example.com"), login("user", "pa:ss"));
        assert_eq!(config.auth("docker.io"), login("user", "pa:ss"));
        // what Docker Desktop leaves when the login is in its credsStore
        assert_eq!(config.auth("empty.example.com"), None);
        assert_eq!(config.auth("other.example.com"), None);
        assert_eq!(config.helper("ghcr.io"), None);
    }

    #[test]
    fn test_docker_cred_helpers_take_host_or_regex() {
        let config = docker_config(
            r#"{"credHelpers": {
                "gcr.io": "gcloud",
                ".*\\.dkr\\.ecr\\..*\\.amazonaws\\.com": "ecr-login",
                "(": "broken"
            }}"#,
        );
        assert_eq!(config.helper("gcr.io"), Some("gcloud"));
        assert_eq!(
            config.helper("123.dkr.ecr.us-east-1.amazonaws.com"),
            Some("ecr-login")
        );
        // the pattern is for the whole host
        assert_eq!(
            config.helper("123.dkr.ecr.us-east-1.amazonaws.com.evil.example"),
            None
        );
        assert_eq!(config.helper("eu.gcr.io"), None);
        assert_eq!(config.auth("gcr.io"), None);
    }

    /// A credential helper that's a shell script, deleted on drop
    struct FakeHelper(std::path::PathBuf);

    impl FakeHelper {
        fn new(script: &str) -> Self {
            use std::os::unix::fs::PermissionsExt;
            let path = std::env::temp_dir().join(format!("kuiper-helper-{}", uuid::Uuid::new_v4()));
            std::fs::write(&path, format!("#!/bin/sh\n{script}\n")).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
            Self(path)
        }

        async fn login(
            &self,
            credentials: &Credentials,
        ) -> Result<Option<(String, String)>, String> {
            credentials
                .helper_login(self.0.to_str().unwrap(), "ghcr.io")
                .await
        }
    }

    impl Drop for FakeHelper {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    #[tokio::test]
    async fn test_credential_helper_gets_the_host_and_answers() {
        let credentials = Credentials::background();

        // answers only for the host it reads on stdin
        let helper = FakeHelper::new(
            r#"read host; [ "$1" = get ] && [ "$host" = ghcr.io ] || exit 2
echo '{"ServerURL":"ghcr.io","Username":"user","Secret":"pa:ss"}'"#,
        );
        assert_eq!(helper.login(&credentials).await, Ok(login("user", "pa:ss")));

        let helper = FakeHelper::new("echo 'credentials not found in native keychain'; exit 1");
        assert_eq!(helper.login(&credentials).await, Ok(None));

        let helper = FakeHelper::new("echo 'locked'; exit 1");
        let error = helper.login(&credentials).await.unwrap_err();
        assert!(error.contains("failed"), "{error}");

        let helper = FakeHelper::new("echo 'not json'");
        let error = helper.login(&credentials).await.unwrap_err();
        assert!(error.contains("can't read"), "{error}");

        let missing = credentials
            .helper_login("/nonexistent/docker-credential-none", "ghcr.io")
            .await
            .unwrap_err();
        assert!(missing.contains("can't run"), "{missing}");
    }

    /// A helper stuck on a prompt nobody answers: the agent stops waiting, a person's command doesn't.
    #[tokio::test]
    async fn test_background_lookup_gives_up_on_a_helper_that_doesnt_answer() {
        let helper = FakeHelper::new("exec sleep 30");
        let credentials = Credentials::new(Some(Duration::from_millis(100)));
        let error = helper.login(&credentials).await.unwrap_err();
        assert!(error.contains("didn't answer"), "{error}");
    }

    /// The keychain read can stop on a macOS prompt, so it mustn't run when docker's config already has the login.
    #[tokio::test]
    async fn test_docker_login_is_used_without_asking_the_keychain() {
        let dir = std::env::temp_dir().join(format!("kuiper-credentials-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let docker_config = dir.join("config.json");
        std::fs::write(
            &docker_config,
            r#"{"auths": {"registry.example.com": {"auth": "dXNlcjpwYTpzcw=="}}}"#,
        )
        .unwrap();
        // a `security` that leaves a file behind when it's run, then has no such item
        let asked = dir.join("asked");
        let security = FakeHelper::new(&format!("touch '{}'; exit 44", asked.display()));
        let credentials = Credentials {
            wait: Some(Duration::from_secs(5)),
            env: |_| None,
            docker_config: Some(docker_config),
            security: security.0.clone(),
        };

        let found = credentials.find("registry.example.com").await;
        let login = found.login.expect("docker's login");
        assert_eq!(
            (login.user.as_str(), login.from),
            ("user", "~/.docker/config.json")
        );
        // not assert_eq, a failure would print the password
        assert!(login.password == "pa:ss", "not the fixture's password");
        assert!(found.problems.is_empty(), "{:?}", found.problems);
        assert!(!asked.exists(), "the keychain was asked");

        // a host docker has nothing for goes on to the keychain
        let found = credentials.find("other.example.com").await;
        assert!(found.login.is_none());
        assert_eq!(asked.exists(), cfg!(target_os = "macos"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn test_env_login_is_for_all_hosts_unless_one_is_named() {
        let all: fn(&str) -> Option<String> = |name| match name {
            "TART_REGISTRY_USERNAME" => Some("user".into()),
            "TART_REGISTRY_PASSWORD" => Some("secret".into()),
            _ => None,
        };
        assert_eq!(env_login("ghcr.io", all), login("user", "secret"));

        let one: fn(&str) -> Option<String> = |name| match name {
            "TART_REGISTRY_HOSTNAME" => Some("ghcr.io".into()),
            "TART_REGISTRY_USERNAME" => Some("user".into()),
            "TART_REGISTRY_PASSWORD" => Some("secret".into()),
            _ => None,
        };
        assert_eq!(env_login("ghcr.io", one), login("user", "secret"));
        assert_eq!(env_login("other.example.com", one), None);

        let no_password: fn(&str) -> Option<String> =
            |name| (name == "TART_REGISTRY_USERNAME").then(|| "user".into());
        assert_eq!(env_login("ghcr.io", no_password), None);
    }

    #[test]
    fn test_keychain_account_from_security_attributes() {
        let attributes = |acct: &str| {
            format!(
                "keychain: \"/Users/me/Library/Keychains/login.keychain-db\"\nclass: \"inet\"\nattributes:\n    \
                 0x00000007 <blob>=\"Tart Credentials\"\n    \"acct\"<blob>={acct}\n    \"srvr\"<blob>=\"ghcr.io\"\n"
            )
        };
        assert_eq!(
            keychain_account(&attributes("\"some-user\"")).as_deref(),
            Some("some-user")
        );
        assert_eq!(
            keychain_account(&attributes("0x48C3A9  \"H\\303\\251\"")).as_deref(),
            Some("Hé")
        );
        assert_eq!(keychain_account(&attributes("<NULL>")), None);
        assert_eq!(keychain_account("attributes:\n"), None);
    }

    #[test]
    fn test_refusal_note_says_which_login_or_why_none() {
        let found = |login: Option<&'static str>, problems: &[&str]| Found {
            login: login.map(|from| Login {
                user: "user".into(),
                password: "secret".into(),
                from,
            }),
            problems: problems.iter().map(|p| p.to_string()).collect(),
        };
        assert_eq!(
            found(Some("the keychain"), &[]).note("ghcr.io"),
            " (login from the keychain)"
        );
        assert_eq!(
            found(None, &[]).note("ghcr.io"),
            " (no login found, `tart login ghcr.io` saves one)"
        );
        assert_eq!(
            found(None, &["first", "second"]).note("ghcr.io"),
            " (first; second)"
        );
    }
}
