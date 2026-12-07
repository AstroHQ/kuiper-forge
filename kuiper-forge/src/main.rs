//! CI Runner Coordinator - Main entry point
//!
//! The coordinator daemon manages ephemeral GitHub Actions runners
//! across multiple VM providers (Tart for macOS, Proxmox for Windows/Linux).

use anyhow::{Context, Result, anyhow};
use base64::Engine;
use chrono::Duration;
use clap::{Parser, Subcommand};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::signal;
use tracing::{debug, error, info, warn};
use tracing_appender::rolling::{RollingFileAppender, Rotation};
use tracing_subscriber::{EnvFilter, fmt, layer::SubscriberExt, util::SubscriberInitExt};

use kuiper_agent_proto::{RunnerEvent, RunnerEventType};
use kuiper_forge::admin::{AdminAuthStore, AdminState, ApiTokenStore};
use kuiper_forge::agent_failures::AgentFailureStore;
use kuiper_forge::agent_logs::AgentLogStore;
use kuiper_forge::agent_registry::AgentRegistry;
use kuiper_forge::agent_updates::AgentUpdates;
use kuiper_forge::auth::{AuthManager, AuthStore, export_ca_cert, generate_server_cert, init_ca};
use kuiper_forge::config::{self, Config, ForgeKindConfig, ProvisioningMode, WebhookConfig};
use kuiper_forge::db::Database;
use kuiper_forge::fleet;
use kuiper_forge::forge::{self, Forge, ForgeRegistry};
use kuiper_forge::forgejo;
use kuiper_forge::github;
use kuiper_forge::image_updates::{self, ImageScheduleStore};
use kuiper_forge::management::{self, ManagementClient};
use kuiper_forge::metrics::MetricsStore;
use kuiper_forge::pending_jobs;
use kuiper_forge::runner_state;
use kuiper_forge::server::{ServerConfig, run_server};
use kuiper_forge::setup::{self, SetupArgs};
use kuiper_forge::tls::build_server_trust;
use kuiper_forge::webhook::WebhookSource;

/// CI Runner Coordinator - Manages ephemeral GitHub Actions runners
#[derive(Parser)]
#[command(name = "coordinator")]
#[command(author, version, about, long_about = None)]
struct Cli {
    /// Path to configuration file
    #[arg(short, long, default_value_os_t = Config::default_path())]
    config: PathBuf,

    /// Data directory for certificates and state
    #[arg(short, long, default_value_os_t = Config::default_data_dir())]
    data_dir: PathBuf,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Run the coordinator daemon
    Serve {
        /// Address to listen on (overrides config)
        #[arg(long)]
        listen: Option<SocketAddr>,

        /// Dry-run mode: skip GitHub integration (for testing agent registration)
        #[arg(long)]
        dry_run: bool,

        /// Disable file logging (log to stdout/stderr only)
        #[arg(long, env = "KUIPER_NO_LOG_FILE")]
        no_log_file: bool,
    },

    /// First-run setup: certificates, config and an admin user. Asks for whatever isn't given as a flag. Re-run it to
    /// fill in what's missing
    Setup(Box<SetupArgs>),

    /// Certificate Authority management
    Ca {
        #[command(subcommand)]
        command: CaCommands,
    },

    /// Registration token management
    Token {
        #[command(subcommand)]
        command: TokenCommands,
    },

    /// Agent management
    Agent {
        #[command(subcommand)]
        command: AgentCommands,
    },

    /// Generate a default configuration file
    InitConfig {
        /// Output path (defaults to stdout if not specified)
        #[arg(short, long)]
        output: Option<PathBuf>,
    },

    /// Admin user management
    Admin {
        #[command(subcommand)]
        command: AdminCommands,
    },
}

#[derive(Subcommand)]
enum CaCommands {
    /// Initialize the Certificate Authority
    Init {
        /// Organization name for the CA certificate
        #[arg(long, default_value = "CI Runner")]
        org: String,
    },

    /// Generate a server certificate
    ServerCert {
        /// Hostname for the server certificate
        #[arg(long)]
        hostname: String,
    },

    /// Export the CA certificate (for distribution to agents)
    Export,
}

#[derive(Subcommand)]
enum TokenCommands {
    /// Create a new registration token (outputs a registration bundle)
    Create {
        /// Token expiration time (e.g., "1h", "30m", "1d")
        #[arg(long, default_value = "1h")]
        expires: String,

        /// Coordinator URL to include in registration bundle
        /// (e.g., https://coordinator.example.com:9443)
        #[arg(long)]
        url: String,
    },

    /// List pending registration tokens
    List,

    /// Revoke a registration token
    Revoke {
        /// Token to revoke
        token: String,
    },
}

#[derive(Subcommand)]
enum AgentCommands {
    /// List registered agents
    List,

    /// Revoke an agent's certificate
    Revoke {
        /// Agent ID to revoke
        agent_id: String,
    },
}

#[derive(Subcommand)]
enum AdminCommands {
    /// Create a new admin user
    CreateUser {
        /// Username for the new admin user
        #[arg(long)]
        username: String,
    },

    /// List all admin users
    ListUsers,

    /// Reset an admin user's password
    ResetPassword {
        /// Username of the admin user
        #[arg(long)]
        username: String,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();

    // Initialize logging based on command type
    // Base filter suppresses noisy libraries, RUST_LOG layers on top (can override if explicit)
    let base = "hyper=warn,reqwest=warn,h2=warn,rustls=warn,tonic=warn";
    let filter = match std::env::var("RUST_LOG") {
        Ok(env) => EnvFilter::new(format!("{base},{env}")),
        Err(_) => EnvFilter::new(format!("{base},info")),
    };

    match cli.command {
        Commands::Serve {
            listen,
            dry_run,
            no_log_file,
        } => {
            if no_log_file {
                init_cli_logging(filter);
            } else {
                init_daemon_logging(&cli.data_dir, filter)?;
            }
            serve(&cli.config, &cli.data_dir, listen, dry_run).await
        }
        Commands::Setup(args) => {
            // it prints its own progress
            init_cli_logging(EnvFilter::new("warn"));
            setup::run(*args, &cli.config, &cli.data_dir).await
        }
        Commands::Ca { command } => {
            init_cli_logging(filter);
            handle_ca_command(command, &cli.data_dir).await
        }
        Commands::Token { command } => {
            init_cli_logging(filter);
            handle_token_command(command, &cli.data_dir).await
        }
        Commands::Agent { command } => {
            init_cli_logging(filter);
            handle_agent_command(command, &cli.data_dir).await
        }
        Commands::InitConfig { output } => {
            init_cli_logging(filter);
            generate_config(output)
        }
        Commands::Admin { command } => {
            init_cli_logging(filter);
            handle_admin_command(command, &cli.config, &cli.data_dir).await
        }
    }
}

/// Initialize logging for CLI commands (stdout only).
fn init_cli_logging(filter: EnvFilter) {
    tracing_subscriber::registry()
        .with(filter)
        .with(fmt::layer().with_target(false))
        .init();
}

/// Initialize logging for daemon mode (stdout + rotating file).
fn init_daemon_logging(data_dir: &Path, filter: EnvFilter) -> Result<()> {
    let log_dir = data_dir.join("logs");
    std::fs::create_dir_all(&log_dir)
        .with_context(|| format!("Failed to create log directory: {}", log_dir.display()))?;

    // Create a daily rotating file appender (e.g., coordinator.2026-01-15.log)
    let file_appender = RollingFileAppender::builder()
        .rotation(Rotation::DAILY)
        .filename_prefix("coordinator")
        .filename_suffix("log")
        .build(&log_dir)
        .with_context(|| "Failed to create log file appender")?;

    // Non-blocking writer for the file
    let (non_blocking, _guard) = tracing_appender::non_blocking(file_appender);

    // Leak the guard to keep the writer alive for the lifetime of the program
    // This is intentional for a long-running daemon
    std::mem::forget(_guard);

    tracing_subscriber::registry()
        .with(filter)
        .with(fmt::layer().with_target(false)) // stdout
        .with(
            fmt::layer()
                .with_target(true)
                .with_ansi(false)
                .with_writer(non_blocking),
        ) // file
        .init();

    info!("Logging to: {}", log_dir.display());
    Ok(())
}

/// Run the coordinator daemon
async fn serve(
    config_path: &Path,
    data_dir: &Path,
    listen_override: Option<SocketAddr>,
    dry_run: bool,
) -> Result<()> {
    ensure_data_dir(data_dir)?;

    // Load configuration (with relaxed validation in dry-run mode)
    let config = if dry_run {
        Config::load_or_default(config_path, data_dir)?
    } else {
        Config::load(config_path)?
    };

    // Determine listen address
    let listen_addr: SocketAddr = listen_override.unwrap_or_else(|| {
        config
            .grpc
            .listen_addr
            .parse()
            .expect("Invalid listen address in config")
    });

    // Initialize database (shared across components)
    let db = Arc::new(Database::new(&config.database, data_dir).await?);

    // Initialize auth store using shared database
    let auth_store = Arc::new(AuthStore::new(db.pool().clone()));
    let auth_manager = Arc::new(AuthManager::new(
        auth_store.clone(),
        &config.tls.ca_cert,
        &config.tls.ca_key,
    )?);

    let server_trust = build_server_trust(&config.tls)?;

    // Initialize agent registry
    let agent_registry = Arc::new(AgentRegistry::new());

    // agents marked unavailable stay that way across coordinator restarts
    for agent in auth_manager.list_agents().await {
        if agent.unavailable_at.is_some() {
            info!(agent_id = %agent.agent_id, "Agent is marked unavailable, it gets no new runners");
            agent_registry.set_unavailable(&agent.agent_id, true).await;
        }
    }

    // Initialize persistent runner state for crash recovery (using shared database)
    let runner_state = Arc::new(runner_state::RunnerStateStore::new(db.pool()));
    let agent_failures = Arc::new(AgentFailureStore::new(db.pool()));
    // image update schedules set on the agent pages; agents get their scheduled update from here (#47)
    let image_schedules = Arc::new(ImageScheduleStore::new(db.pool()));
    tokio::spawn(image_updates::run_scheduler(
        image_schedules.clone(),
        agent_registry.clone(),
    ));
    let agent_logs = Arc::new(AgentLogStore::new(db.pool()));
    let metrics = Arc::new(MetricsStore::new(db.pool()));
    runner_state.load_and_log().await;

    // Initialize persistent pending job store for webhook mode (using shared database)
    let pending_job_store = Arc::new(pending_jobs::PendingJobStore::new(db.pool()));
    pending_job_store.load_and_log().await;

    // Start management socket server for CLI communication
    let mgmt_socket_path = management::default_socket_path(data_dir);
    let mgmt_socket_path_cleanup = mgmt_socket_path.clone();
    let mgmt_auth = auth_manager.clone();
    let mgmt_trust = server_trust.clone();
    tokio::spawn(async move {
        if let Err(e) =
            management::run_management_server(mgmt_auth, mgmt_trust, mgmt_socket_path).await
        {
            tracing::error!("Management server error: {}", e);
        }
    });

    // Initialize forges and fleet manager
    // In dry-run mode, every configured forge is a mock instead of its real API
    let forges: Arc<ForgeRegistry> = if dry_run {
        warn!("DRY-RUN MODE: Using mock forges (fake registration tokens)");
        let names: Vec<String> = match config.resolved_forges() {
            Ok(forges) => forges.into_iter().map(|f| f.name).collect(),
            Err(_) => vec![forge::LEGACY_GITHUB_FORGE.to_string()],
        };
        let mocks = names
            .into_iter()
            .map(|name| (name, Arc::new(forge::MockForge) as Arc<dyn Forge>))
            .collect();
        Arc::new(ForgeRegistry::new(mocks)?)
    } else {
        let scan_lookback_hours = config
            .provisioning
            .on_demand_filters()
            .map(|f| f.queued_scan_lookback_hours)
            .unwrap_or(168);
        let mut forges: Vec<(String, Arc<dyn Forge>)> = Vec::new();
        for forge_config in config.resolved_forges()? {
            let client: Arc<dyn Forge> = match &forge_config.kind {
                ForgeKindConfig::Github(github_config) => {
                    let private_key = github_config.private_key_content()?;
                    let github_client =
                        github::GitHubClient::from_key(github_config.app_id, private_key)?
                            .with_scan_lookback_hours(scan_lookback_hours);

                    // Validate GitHub API access before starting
                    // This catches configuration issues early rather than failing later
                    github_client.validate().await.with_context(|| format!(
                        "GitHub API validation failed for forge '{}'. Fix the configuration or use --dry-run to skip GitHub integration.",
                        forge_config.name
                    ))?;
                    Arc::new(github_client)
                }
                ForgeKindConfig::Forgejo(forgejo_config) => {
                    let client =
                        forgejo::ForgejoClient::new(forgejo_config).with_context(|| {
                            format!("Invalid Forgejo forge '{}'", forge_config.name)
                        })?;
                    client.validate().await.with_context(|| format!(
                        "Forgejo API validation failed for forge '{}'. Fix the configuration or use --dry-run to skip forge integration.",
                        forge_config.name
                    ))?;
                    if config.provisioning.mode == ProvisioningMode::FixedCapacity {
                        warn!(
                            "Forge '{}' is Forgejo, whose jobs fixed-capacity pools don't serve: use mode \"polling\" or \"webhook\"",
                            forge_config.name
                        );
                    }
                    // in webhook mode a Forgejo forge that isn't the webhook forge is
                    // only found by the recovery scan
                    if config.provisioning.mode == ProvisioningMode::Webhook
                        && config
                            .provisioning
                            .webhook
                            .as_ref()
                            .and_then(|w| config.webhook_forge(w).ok())
                            .is_none_or(|f| f.name != forge_config.name)
                    {
                        warn!(
                            "Forge '{}' is Forgejo but isn't the webhook forge: its jobs are only found by the {}-minute recovery scan",
                            forge_config.name,
                            fleet::RECOVERY_SCAN_INTERVAL.as_secs() / 60
                        );
                    }
                    Arc::new(client)
                }
            };
            info!("Forge '{}' ready", forge_config.name);
            forges.push((forge_config.name, client));
        }
        Arc::new(ForgeRegistry::new(forges)?)
    };

    let (fleet_manager, fleet_notifier, webhook_notifier) = {
        let (fm, notifier, wh_notifier) = fleet::FleetManager::new(
            config.clone(),
            forges.clone(),
            agent_registry.clone(),
            runner_state.clone(),
            pending_job_store.clone(),
            agent_failures.clone(),
            metrics.clone(),
        );
        (Some(fm), Some(notifier), wh_notifier)
    };

    // Initialize admin UI state if enabled
    let admin_state = if config.admin.enabled {
        info!("Admin UI enabled at /admin, API at /api/v1");
        let admin_auth_store = AdminAuthStore::new(db.pool());
        let agent_updates = Arc::new(AgentUpdates::new());
        if config.admin.update_check_enabled() {
            tokio::spawn(agent_updates.clone().run());
        } else {
            info!("Agent update check is off");
        }
        Some(Arc::new(AdminState {
            auth_store: admin_auth_store,
            api_tokens: ApiTokenStore::new(db.pool()),
            session_timeout_secs: config.admin.session_timeout_secs,
            auth_manager: auth_manager.clone(),
            agent_registry: agent_registry.clone(),
            runner_state: runner_state.clone(),
            pending_jobs: pending_job_store.clone(),
            agent_failures: agent_failures.clone(),
            agent_updates,
            image_schedules: image_schedules.clone(),
            agent_logs: agent_logs.clone(),
            metrics: metrics.clone(),
            server_trust: server_trust.clone(),
            coordinator_url: config.admin.coordinator_url.clone(),
            fleet_notifier: fleet_notifier.clone(),
        }))
    } else {
        None
    };

    info!("CI Runner Coordinator starting...");
    if dry_run {
        info!(
            "MODE: dry-run (fleet manager uses mock tokens, VMs will be created but runner config will fail)"
        );
    }
    info!("Listening on: {}", listen_addr);
    info!("Runner pools will be derived from connected agents");

    // Build webhook config if in webhook mode
    let webhook_config = match (
        &config.provisioning.mode,
        &config.provisioning.webhook,
        webhook_notifier,
    ) {
        (ProvisioningMode::Webhook, Some(wh_config), Some(wh_notifier)) => {
            let mut wh_config = wh_config.clone();
            let (forge_name, source) = webhook_forge(&config, &wh_config, &forges)?;
            info!(
                "Webhook mode enabled - webhook endpoint at {} for {} forge '{}'",
                wh_config.path,
                match source {
                    WebhookSource::Github => "GitHub",
                    WebhookSource::Forgejo { .. } => "Forgejo",
                },
                forge_name
            );
            wh_config.forge = Some(forge_name);
            Some((wh_config, wh_notifier, source))
        }
        _ => None,
    };
    if config.provisioning.mode == ProvisioningMode::Polling {
        info!(
            "Polling mode enabled - scanning forges for queued jobs every {}s",
            config.provisioning.polling_config().interval().as_secs()
        );
    }

    // Run the gRPC server
    let server_config = ServerConfig {
        listen_addr,
        tls: config.tls.clone(),
        proxy_protocol: config.grpc.proxy_protocol,
        agent_logs: Some(agent_logs.clone()),
        metrics: metrics.clone(),
    };

    let metrics_retention = config.metrics.retention();
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(std::time::Duration::from_secs(3600));
        loop {
            ticker.tick().await;
            match agent_logs.prune().await {
                Ok(0) => {}
                Ok(n) => info!("Pruned {} agent log lines", n),
                Err(e) => warn!("Failed to prune agent logs: {:#}", e),
            }
            match metrics.prune(metrics_retention).await {
                Ok(0) => {}
                Ok(n) => info!("Pruned {} run history rows", n),
                Err(e) => warn!("Failed to prune run history: {:#}", e),
            }
        }
    });

    // Spawn stale agent cleanup task
    // Runner records for removed agents are handled by the orphaned-runner
    // sweep below, which gives the agent a grace period to reconnect first.
    let cleanup_registry = agent_registry.clone();
    tokio::spawn(async move {
        let cleanup_interval = std::time::Duration::from_secs(60);
        let stale_timeout = std::time::Duration::from_secs(120); // 2 minutes without heartbeat
        let mut ticker = tokio::time::interval(cleanup_interval);

        loop {
            ticker.tick().await;
            let removed = cleanup_registry.remove_stale(stale_timeout).await;
            if !removed.is_empty() {
                warn!("Removed {} stale agents: {:?}", removed.len(), removed);
            }
        }
    });

    // Spawn recurring orphaned-runner sweep.
    //
    // Persisted runners whose agent is offline (killed, crashed, or never
    // reconnected after a coordinator restart) would otherwise linger forever:
    // their records block the pending-job queue from re-scheduling the job
    // ("already has active runner"). After a grace period - leeway for agent
    // restarts and network hiccups - each orphaned runner is routed through
    // the fleet as a synthetic Destroyed event, which removes it from state
    // and GitHub and releases its job for retry on another agent. Agents that
    // reconnect within the grace period recover their runners via the normal
    // recovery path instead.
    let sweep_registry = agent_registry.clone();
    let sweep_runner_state = runner_state.clone();
    let sweep_forges = forges.clone();
    let sweep_fleet_notifier = fleet_notifier.clone();
    tokio::spawn(async move {
        let sweep_interval = std::time::Duration::from_secs(60);
        let offline_grace = std::time::Duration::from_secs(300);
        let mut offline_since: std::collections::HashMap<String, std::time::Instant> =
            std::collections::HashMap::new();
        let mut ticker = tokio::time::interval(sweep_interval);

        loop {
            ticker.tick().await;

            let all_runners = match sweep_runner_state.get_all_runners().await {
                Ok(runners) => runners,
                Err(e) => {
                    error!("Failed to get runners for orphan sweep: {}", e);
                    continue;
                }
            };

            let connected_agents: std::collections::HashSet<String> = sweep_registry
                .list_all()
                .await
                .into_iter()
                .map(|a| a.agent_id)
                .collect();

            // Group runner names by offline agent
            let mut orphaned: std::collections::HashMap<String, Vec<String>> =
                std::collections::HashMap::new();
            for (runner_name, runner_info) in all_runners {
                if !connected_agents.contains(&runner_info.agent_id) {
                    orphaned
                        .entry(runner_info.agent_id)
                        .or_default()
                        .push(runner_name);
                }
            }

            // Forget agents that reconnected or have no runners left, so a
            // later disconnect starts a fresh grace period.
            offline_since.retain(|agent_id, _| orphaned.contains_key(agent_id));

            for (agent_id, runner_names) in orphaned {
                let since = *offline_since
                    .entry(agent_id.clone())
                    .or_insert_with(std::time::Instant::now);
                if since.elapsed() < offline_grace {
                    continue;
                }

                warn!(
                    agent_id = %agent_id,
                    runner_count = runner_names.len(),
                    offline_secs = since.elapsed().as_secs(),
                    "Agent offline past grace period - cleaning up orphaned runner(s) and releasing their jobs for retry"
                );

                if let Some(notifier) = &sweep_fleet_notifier {
                    // The fleet's runner-event handler does the full cleanup:
                    // remove from GitHub and state, and bump the pending job's
                    // retry count so it can be re-scheduled. If an event is
                    // dropped (channel full), the runner record survives and
                    // the next sweep retries.
                    for runner_name in runner_names {
                        notifier
                            .notify_runner_event(
                                agent_id.clone(),
                                RunnerEvent {
                                    runner_name: runner_name.clone(),
                                    vm_id: runner_name,
                                    event_type: RunnerEventType::Destroyed.into(),
                                    error: "agent offline".to_string(),
                                    timings: None,
                                },
                            )
                            .await;
                    }
                } else {
                    // No fleet manager - remove directly from state and GitHub
                    let runners = sweep_runner_state.remove_runners_for_agent(&agent_id).await;
                    for (runner_name, runner_info) in runners {
                        let tp = sweep_forges
                            .for_runner(runner_info.forge.as_deref())
                            .unwrap_or_else(|_| sweep_forges.default_forge());
                        let scope = runner_info.runner_scope.clone();
                        tokio::spawn(async move {
                            if let Err(e) = tp.remove_runner(&scope, &runner_name).await {
                                warn!(
                                    "Failed to remove orphaned runner '{}' from its forge: {}",
                                    runner_name, e
                                );
                            }
                        });
                    }
                }
            }
        }
    });

    // Spawn periodic cleanup task: expired tokens and old revoked agents.
    let cleanup_auth_store = auth_store.clone();
    tokio::spawn(async move {
        // Revoked agents are kept this long for audit visibility, then purged.
        let revoked_retention = chrono::Duration::days(7);
        let cleanup_interval = std::time::Duration::from_secs(3600); // hourly
        let mut ticker = tokio::time::interval(cleanup_interval);

        loop {
            ticker.tick().await;
            let removed = cleanup_auth_store.cleanup_expired_tokens().await;
            if removed > 0 {
                info!("Cleaned up {} expired registration token(s)", removed);
            }
            let revoked = cleanup_auth_store
                .cleanup_revoked_agents(revoked_retention)
                .await;
            if revoked > 0 {
                info!("Purged {} revoked agent(s) past retention", revoked);
            }
        }
    });

    // Spawn status logging task
    let status_registry = agent_registry.clone();
    tokio::spawn(async move {
        let status_interval = std::time::Duration::from_secs(60);
        let mut ticker = tokio::time::interval(status_interval);

        loop {
            ticker.tick().await;
            let count = status_registry.count().await;
            let agents = status_registry.list_all().await;

            debug!("Agent status: {} connected", count);
            for agent in &agents {
                debug!(
                    "  {} ({}) @ {} - {}/{} VMs, labels={:?}, {}",
                    agent.agent_id,
                    agent.agent_type,
                    agent.hostname,
                    agent.active_vms,
                    agent.max_vms,
                    agent.labels,
                    agent.status_display()
                );
            }
        }
    });

    // Run fleet manager (if enabled) and server concurrently, with graceful shutdown
    let result = if let Some(fm) = fleet_manager {
        tokio::select! {
            result = run_server(server_config, server_trust.clone(), auth_manager, agent_registry, fleet_notifier, Some(runner_state), Some(pending_job_store), webhook_config, admin_state) => {
                result
            }
            _ = fm.run() => {
                // Fleet manager runs forever, shouldn't exit
                Ok(())
            }
            _ = shutdown_signal() => {
                info!("Shutdown signal received");
                Ok(())
            }
        }
    } else {
        tokio::select! {
            result = run_server(server_config, server_trust.clone(), auth_manager, agent_registry, None, None, None, None, admin_state) => {
                result
            }
            _ = shutdown_signal() => {
                info!("Shutdown signal received");
                Ok(())
            }
        }
    };

    // Cleanup: remove the management socket
    if mgmt_socket_path_cleanup.exists() {
        if let Err(e) = std::fs::remove_file(&mgmt_socket_path_cleanup) {
            warn!("Failed to remove management socket: {}", e);
        } else {
            debug!(
                "Removed management socket: {}",
                mgmt_socket_path_cleanup.display()
            );
        }
    }

    info!("Coordinator shutdown complete");
    result
}

/// Wait for shutdown signal (Ctrl+C or SIGTERM)
async fn shutdown_signal() {
    let ctrl_c = async {
        signal::ctrl_c()
            .await
            .expect("Failed to install Ctrl+C handler");
    };

    #[cfg(unix)]
    let terminate = async {
        signal::unix::signal(signal::unix::SignalKind::terminate())
            .expect("Failed to install SIGTERM handler")
            .recv()
            .await;
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
}

/// Ensure data directory exists
fn ensure_data_dir(data_dir: &Path) -> Result<()> {
    if !data_dir.exists() {
        std::fs::create_dir_all(data_dir)
            .with_context(|| format!("Failed to create data directory: {}", data_dir.display()))?;
        info!("Created data directory: {}", data_dir.display());
    }
    Ok(())
}

/// Handle CA subcommands
async fn handle_ca_command(command: CaCommands, data_dir: &Path) -> Result<()> {
    ensure_data_dir(data_dir)?;

    match command {
        CaCommands::Init { org } => {
            let ca_cert_path = data_dir.join("ca.crt");
            let ca_key_path = data_dir.join("ca.key");

            init_ca(&ca_cert_path, &ca_key_path, &org)?;

            println!("Generated CA certificate and key:");
            println!("  CA cert: {}", ca_cert_path.display());
            println!("  CA key:  {} (keep secure!)", ca_key_path.display());

            Ok(())
        }

        CaCommands::ServerCert { hostname } => {
            let ca_cert_path = data_dir.join("ca.crt");
            let ca_key_path = data_dir.join("ca.key");
            let server_cert_path = data_dir.join("server.crt");
            let server_key_path = data_dir.join("server.key");

            generate_server_cert(
                &ca_cert_path,
                &ca_key_path,
                &server_cert_path,
                &server_key_path,
                &hostname,
            )?;

            println!("Generated server certificate:");
            println!("  Cert: {}", server_cert_path.display());
            println!("  Key:  {}", server_key_path.display());

            Ok(())
        }

        CaCommands::Export => {
            let ca_cert_path = data_dir.join("ca.crt");
            let cert = export_ca_cert(&ca_cert_path)?;
            print!("{cert}");
            Ok(())
        }
    }
}

/// Handle token subcommands
async fn handle_token_command(command: TokenCommands, data_dir: &Path) -> Result<()> {
    let socket_path = management::default_socket_path(data_dir);

    let mut client = ManagementClient::connect(&socket_path).await?;

    match command {
        TokenCommands::Create { expires, url } => {
            let ttl = parse_duration(&expires)?;
            let expires_secs = ttl.num_seconds() as u64;

            let resp = client.create_token(expires_secs, "cli").await?;

            // Build a registration bundle: token + server trust + coordinator URL
            let mut bundle_map = serde_json::Map::new();
            bundle_map.insert("t".to_string(), serde_json::Value::String(resp.token));
            if !resp.server_ca_pem.is_empty() {
                bundle_map.insert(
                    "ca".to_string(),
                    serde_json::Value::String(resp.server_ca_pem),
                );
            }
            if !resp.server_trust_mode.is_empty() {
                bundle_map.insert(
                    "m".to_string(),
                    serde_json::Value::String(resp.server_trust_mode),
                );
            }
            bundle_map.insert("u".to_string(), serde_json::Value::String(url));
            let bundle_json = serde_json::Value::Object(bundle_map);
            let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
                .encode(bundle_json.to_string().as_bytes());
            let bundle = format!("kfr1_{encoded}");

            println!("Registration bundle created (expires in {expires}):");
            println!();
            println!("  {bundle}");
            println!();
            println!("Register an agent with:");
            println!("  kuiper-tart-agent register '{bundle}'");
            println!();
            println!("Warning: Single-use, expires in {expires}. Generate new tokens as needed.");

            Ok(())
        }

        TokenCommands::List => {
            let resp = client.list_tokens().await?;

            if resp.tokens.is_empty() {
                println!("No pending registration tokens.");
                return Ok(());
            }

            println!(
                "{:<25} {:<20} {:<20} {:<10}",
                "TOKEN", "CREATED", "EXPIRES", "CREATED BY"
            );
            println!("{}", "-".repeat(80));

            for token in resp.tokens {
                let token_short = if token.token.len() > 20 {
                    format!("{}...", &token.token[..20])
                } else {
                    token.token.clone()
                };
                // Parse RFC3339 timestamps and format them nicely
                let created = chrono::DateTime::parse_from_rfc3339(&token.created_at)
                    .map(|dt| dt.format("%Y-%m-%d %H:%M").to_string())
                    .unwrap_or(token.created_at.clone());
                let expires = chrono::DateTime::parse_from_rfc3339(&token.expires_at)
                    .map(|dt| dt.format("%Y-%m-%d %H:%M").to_string())
                    .unwrap_or(token.expires_at.clone());
                println!(
                    "{:<25} {:<20} {:<20} {:<10}",
                    token_short, created, expires, token.created_by
                );
            }

            Ok(())
        }

        TokenCommands::Revoke { token } => {
            let resp = client.delete_token(&token).await?;
            if resp.deleted {
                println!("Token revoked successfully.");
            } else {
                println!("Token not found.");
            }
            Ok(())
        }
    }
}

/// Handle agent subcommands
async fn handle_agent_command(command: AgentCommands, data_dir: &Path) -> Result<()> {
    let socket_path = management::default_socket_path(data_dir);

    let mut client = ManagementClient::connect(&socket_path).await?;

    match command {
        AgentCommands::List => {
            let resp = client.list_agents().await?;

            if resp.agents.is_empty() {
                println!("No registered agents.");
                return Ok(());
            }

            println!(
                "{:<30} {:<12} {:<15} {:<10} {:<8} {:<12} {:<12} {:<10}",
                "AGENT ID",
                "TYPE",
                "HOSTNAME",
                "VERSION",
                "MAX_VMS",
                "CREATED",
                "EXPIRES",
                "STATUS"
            );
            println!("{}", "-".repeat(116));

            for agent in &resp.agents {
                let status = if agent.revoked {
                    "revoked"
                } else {
                    // Parse expires_at to check if expired
                    let expires_dt = chrono::DateTime::parse_from_rfc3339(&agent.expires_at)
                        .map(|dt| dt.with_timezone(&chrono::Utc));
                    if let Ok(exp) = expires_dt {
                        if exp < chrono::Utc::now() {
                            "expired"
                        } else {
                            "valid"
                        }
                    } else {
                        "valid"
                    }
                };
                let id_short = if agent.agent_id.len() > 28 {
                    format!("{}...", &agent.agent_id[..28])
                } else {
                    agent.agent_id.clone()
                };
                let hostname_short = if agent.hostname.len() > 13 {
                    format!("{}...", &agent.hostname[..13])
                } else {
                    agent.hostname.clone()
                };
                // Parse RFC3339 timestamps
                let created = chrono::DateTime::parse_from_rfc3339(&agent.created_at)
                    .map(|dt| dt.format("%Y-%m-%d").to_string())
                    .unwrap_or(agent.created_at.clone());
                let expires = chrono::DateTime::parse_from_rfc3339(&agent.expires_at)
                    .map(|dt| dt.format("%Y-%m-%d").to_string())
                    .unwrap_or(agent.expires_at.clone());
                // empty from agents older than version reporting, or an older coordinator
                let version = if agent.agent_version.is_empty() {
                    "-"
                } else {
                    agent.agent_version.as_str()
                };
                println!(
                    "{:<30} {:<12} {:<15} {:<10} {:<8} {:<12} {:<12} {:<10}",
                    id_short,
                    agent.agent_type,
                    hostname_short,
                    version,
                    agent.max_vms,
                    created,
                    expires,
                    status
                );
            }

            // Show labels in a second pass for readability
            println!();
            println!("Labels:");
            for agent in &resp.agents {
                let id_short = if agent.agent_id.len() > 28 {
                    format!("{}...", &agent.agent_id[..28])
                } else {
                    agent.agent_id.clone()
                };
                println!("  {}: {}", id_short, agent.labels.join(", "));
            }

            Ok(())
        }

        AgentCommands::Revoke { agent_id } => {
            let resp = client.revoke_agent(&agent_id).await?;
            if resp.revoked {
                println!(
                    "Agent certificate revoked. Agent will be disconnected and must re-register."
                );
            } else {
                println!("Agent not found.");
            }
            Ok(())
        }
    }
}

/// Handle admin subcommands
async fn handle_admin_command(
    command: AdminCommands,
    config_path: &Path,
    data_dir: &Path,
) -> Result<()> {
    use std::io::{self, Write};

    // Load config to get database settings
    let config = Config::load(config_path)?;

    // Initialize database
    let db = Database::new(&config.database, data_dir).await?;
    let admin_store = AdminAuthStore::new(db.pool());

    match command {
        AdminCommands::CreateUser { username } => {
            // Prompt for password
            print!("Password: ");
            io::stdout().flush()?;
            let password = rpassword::read_password().context("Failed to read password")?;

            if password.is_empty() {
                return Err(anyhow!("Password cannot be empty"));
            }

            print!("Confirm password: ");
            io::stdout().flush()?;
            let confirm = rpassword::read_password().context("Failed to read password")?;

            if password != confirm {
                return Err(anyhow!("Passwords do not match"));
            }

            admin_store.create_user(&username, &password).await?;
            println!("Admin user '{username}' created successfully.");
            Ok(())
        }

        AdminCommands::ListUsers => {
            let users = admin_store.list_users().await?;

            if users.is_empty() {
                println!("No admin users.");
                return Ok(());
            }

            println!("{:<20} {:<25} {:<25}", "USERNAME", "CREATED", "LAST LOGIN");
            println!("{}", "-".repeat(70));

            for user in users {
                let created = user.created_at.format("%Y-%m-%d %H:%M:%S").to_string();
                let last_login = user
                    .last_login
                    .map(|dt| dt.format("%Y-%m-%d %H:%M:%S").to_string())
                    .unwrap_or_else(|| "-".to_string());
                println!("{:<20} {:<25} {:<25}", user.username, created, last_login);
            }

            Ok(())
        }

        AdminCommands::ResetPassword { username } => {
            // Check if user exists
            if admin_store.get_user(&username).await?.is_none() {
                return Err(anyhow!("User '{username}' not found"));
            }

            // Prompt for new password
            print!("New password: ");
            io::stdout().flush()?;
            let password = rpassword::read_password().context("Failed to read password")?;

            if password.is_empty() {
                return Err(anyhow!("Password cannot be empty"));
            }

            print!("Confirm password: ");
            io::stdout().flush()?;
            let confirm = rpassword::read_password().context("Failed to read password")?;

            if password != confirm {
                return Err(anyhow!("Passwords do not match"));
            }

            admin_store.update_password(&username, &password).await?;
            admin_store.delete_user_sessions(&username, None).await?;
            println!("Password for '{username}' updated successfully.");
            Ok(())
        }
    }
}

/// Generate a default configuration file
fn generate_config(output: Option<PathBuf>) -> Result<()> {
    let config = config::default_config_template();

    match output {
        Some(path) => {
            std::fs::write(&path, &config)?;
            println!("Configuration written to: {}", path.display());
        }
        None => {
            print!("{config}");
        }
    }

    Ok(())
}

/// Parse a duration string like "1h", "30m", "1d"
fn parse_duration(s: &str) -> Result<Duration> {
    let s = s.trim();
    if s.is_empty() {
        return Err(anyhow!("Empty duration string"));
    }

    let (num_str, unit) = s.split_at(s.len() - 1);
    let num: i64 = num_str.parse().context("Invalid duration number")?;

    match unit {
        "s" => Ok(Duration::seconds(num)),
        "m" => Ok(Duration::minutes(num)),
        "h" => Ok(Duration::hours(num)),
        "d" => Ok(Duration::days(num)),
        _ => Err(anyhow!("Unknown duration unit: {unit}. Use s, m, h, or d")),
    }
}

/// The forge webhook deliveries belong to (see [`Config::webhook_forge`]), which
/// must also be in the registry, and how its deliveries look.
fn webhook_forge(
    config: &Config,
    webhook: &WebhookConfig,
    forges: &ForgeRegistry,
) -> Result<(String, WebhookSource)> {
    let forge = config.webhook_forge(webhook)?;
    forges
        .get(&forge.name)
        .with_context(|| "provisioning.webhook.forge must name a configured forge")?;
    let source = WebhookSource::for_forge(&forge)
        .with_context(|| format!("Invalid webhook forge '{}'", forge.name))?;
    Ok((forge.name, source))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_duration() {
        assert_eq!(parse_duration("30s").unwrap(), Duration::seconds(30));
        assert_eq!(parse_duration("5m").unwrap(), Duration::minutes(5));
        assert_eq!(parse_duration("1h").unwrap(), Duration::hours(1));
        assert_eq!(parse_duration("2d").unwrap(), Duration::days(2));

        assert!(parse_duration("").is_err());
        assert!(parse_duration("1x").is_err());
        assert!(parse_duration("abc").is_err());
    }
}
