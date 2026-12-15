# Kuiper Forge

Ephemeral GitHub Actions self-hosted runners on VMs.

Kuiper automatically provisions and destroys VMs for each CI job, giving you clean, isolated build environments without persistent runner infrastructure.

## Architecture

```
┌─────────────────┐         ┌──────────────────┐
│  GitHub Actions │ ──────► │  kuiper-forge    │  (coordinator)
└─────────────────┘         └────────┬─────────┘
                                     │ gRPC + mTLS
                    ┌────────────────┼────────────────┐
                    ▼                ▼                ▼
            ┌──────────────┐  ┌──────────────┐  ┌──────────────┐
            │ tart-agent   │  │ proxmox-agent│  │ proxmox-agent│
            │ (macOS host) │  │ (Linux host) │  │ (Windows)    │
            └──────────────┘  └──────────────┘  └──────────────┘
```

- **kuiper-forge** - Central coordinator. Manages GitHub App auth, issues runner registration tokens, dispatches jobs to agents.
- **kuiper-tart-agent** - Runs on macOS hosts. Creates macOS & Linux VMs using [Tart](https://github.com/cirruslabs/tart).
- **kuiper-proxmox-agent** - Runs on Proxmox hosts. Creates VMs via Proxmox API (Linux/Windows).

## Quick Start

### 1. Set up the coordinator

```bash
# Creates the certificates, config and an admin user, asking for whatever isn't given as a flag
kuiper-forge setup

# Run the coordinator
kuiper-forge serve
```

No forge yet? Pick "None" and use `kuiper-forge serve --dry-run` to look around. To script it, give the answers as
flags (see `kuiper-forge setup --help`); `--yes` or running without a terminal never prompts, and fails on anything
that has no default:

```bash
KUIPER_ADMIN_PASSWORD=... kuiper-forge setup --yes --hostname ci.example.com \
    --github-app-id 123456 --github-key ./app.pem --admin-user admin
```

It's safe to run again. It fills in what's missing and never replaces an existing CA.

### 2. Register an agent

```bash
# Generate a registration bundle from the coordinator (includes server trust)
kuiper-forge token create --url https://coordinator:9443

# On a macOS host: install the agent (later updates: `kuiper-tart-agent update`)
curl -fsSL https://raw.githubusercontent.com/AstroHQ/kuiper-forge/main/scripts/install-tart-agent.sh | sh

# the wizard checks tart + DHCP, asks for the bundle, then walks
# through labels, image mappings and limits, pulls the images and can install the LaunchAgent
kuiper-tart-agent setup

# On a Proxmox host:
kuiper-proxmox-agent register kfr1_BUNDLE_TOKEN
kuiper-proxmox-agent --config agent-config.toml
```

#### Running as a system daemon (Linux)

By default the proxmox agent uses per-user directories (`~/.config`, `~/.local/share`).
Pass `--system` (or set `KUIPER_PROXMOX_AGENT_SYSTEM=1`) to use FHS daemon paths instead:

| Path | default | `--system` |
| --- | --- | --- |
| config | `./`, `~/.config/...`, `/etc/...` (searched) | `/etc/kuiper-proxmox-agent/config.toml` |
| logs | `~/.local/share/kuiper-proxmox-agent/logs` | `/var/log/kuiper-proxmox-agent` |
| data / certs | `~/.local/share/kuiper-proxmox-agent` | `/var/lib/kuiper-proxmox-agent` |

`--config` and `--log-dir` (env: `KUIPER_PROXMOX_AGENT_LOG_DIR`) override individual
paths regardless of `--system`. Register and run in system mode with:

```bash
sudo kuiper-proxmox-agent --system register kfr1_BUNDLE_TOKEN   # writes /etc + /var/lib
sudo kuiper-proxmox-agent --system                              # logs to /var/log

# Generate a systemd unit (uses this binary's own path) and install it. The unit
# is printed to stdout; status notes go to stderr, so redirect it directly:
kuiper-proxmox-agent --system generate-service \
  > /etc/systemd/system/kuiper-proxmox-agent.service
systemctl daemon-reload && systemctl enable --now kuiper-proxmox-agent
```

#### Linux packages (deb/rpm)

The proxmox and libvirt agents can be packaged with [nfpm](https://nfpm.goreleaser.com).
The package installs the binary to `/usr/bin`, a `--system` systemd unit to
`/usr/lib/systemd/system`, and (via maintainer scripts) creates a dedicated
`kuiper` user plus `/etc`, `/var/lib`, and `/var/log` directories. Config is
defined in `<agent>/packaging/`. The libvirt package also depends on virsh and
qemu-img, and adds the `kuiper` user to the `libvirt` group if it exists.

`.deb` and `.rpm` (x86_64 and arm64) are built and attached automatically to
`kuiper-proxmox-agent-v*` and `kuiper-libvirt-agent-v*` GitHub releases — grab
them from the release page. To build one locally instead:

```bash
# Build a package locally for testing (mirrors build-agent-musl.sh).
# Requires Docker for the cross build; nfpm runs natively (brew install nfpm).
mise run package:proxmox-agent             # x86_64, deb + rpm -> target/packages/
mise run package:proxmox-agent arm64       # arm64
PACKAGERS="deb rpm" mise run package:proxmox-agent
mise run package:libvirt-agent             # same for the libvirt agent

# Equivalent to calling the script directly:
scripts/package-agent.sh kuiper-proxmox-agent arm64
```

> **Alpine (apk) not supported yet.** nfpm can emit `apk`, and the maintainer
> scripts handle BusyBox `addgroup`/`adduser`, so an apk would install without
> error — but the service is a **systemd** unit and Alpine uses **OpenRC**, so
> there's no managed service there yet (an OpenRC init script is still TODO).
> `apk` is therefore left out of the default `PACKAGERS` for now.

Then on the target host:

```bash
sudo apt install ./kuiper-proxmox-agent_*_amd64.deb        # or: dnf install ...rpm
sudo -u kuiper kuiper-proxmox-agent --system register kfr1_BUNDLE_TOKEN
sudo systemctl enable --now kuiper-proxmox-agent
```

### 3. Use in workflows

```yaml
jobs:
  build:
    runs-on: [self-hosted, macOS, arm64]
    steps:
      - uses: actions/checkout@v4
      - run: swift build
```

## Configuration

The coordinator supports both TOML config files and environment variables:

```bash
# Environment variables use KUIPER_ prefix with __ for nesting
export KUIPER_GITHUB__APP_ID=123456
export KUIPER_GRPC__LISTEN_ADDR=0.0.0.0:9443
```

See `examples/` for sample configuration files.

Agents keep a copy of each runner download and upload it to VMs over SSH, so only the first VM after
a new runner release pays for the download. `runner_version = "latest"` is looked up at most once per
`runner_cache.version_ttl_secs` (an hour by default). See the example agent configs.

## Provisioning Modes

- **Fixed Capacity** (default) - Maintains a constant pool of ready runners, sized per image/template mapping with `pool`
- **Webhook** - Creates runners on-demand via GitHub webhook events
- **Polling** - Creates runners on-demand for queued jobs found by periodically scanning the forges' APIs (GitHub, Forgejo); no inbound webhooks needed

One coordinator can serve several forges via `[[forges]]`, including Forgejo 15+ in polling mode, or 17+ in webhook mode (one-job runners on proxmox Linux and Windows VMs and tart macOS VMs). See [docs/forge-support.md](docs/forge-support.md).

## Requirements

- Rust 1.100+
- For macOS agents: [Tart](https://github.com/cirruslabs/tart)
- For Proxmox agents: Proxmox VE 7+ with API token

## Building

```bash
cargo build --release
```

## Releasing

Releases are handled by [release-plz](https://release-plz.dev) (config in `release-plz.toml`).
Every push to `main` updates a release PR that bumps versions and changelogs for the crates
with `feat`/`fix`/`perf`/`refactor` commits since their last release. Merging it publishes
those crates to crates.io and tags them, and the tags kick off the binary and Docker builds.

To preview locally what the next release PR would contain:

```bash
GIT_TOKEN=$(gh auth token) mise x -- release-plz update  # then discard the changes
```

## Similar projects

If you're looking for just macOS & simpler, [Tartelet](https://github.com/shapehq/tartelet) is great.

## License

MIT
