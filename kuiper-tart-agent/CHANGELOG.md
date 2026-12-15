# Changelog
All notable changes to this project will be documented in this file. See [conventional commits](https://www.conventionalcommits.org/) for commit guidelines.

- - -

## v0.7.4 - 2026-12-15
#### Features
- **(agents)** report host cpu, memory and storage in AgentStatus - (719d6f9) - *jfro*

#### Bug Fixes
- **(kuiper-tart-agent)** never prune a runner log while its job is still writing it - (6e4e6e2) - *jfro*
- **(kuiper-tart-agent)** cap runner logs and empty launchd logs so the logs dir stays bounded - (25bf37f) - *jfro*

- - -
## v0.7.3 - 2026-12-09
#### Bug Fixes
- **(kuiper-tart-agent)** ask the keychain only when no earlier login was found - (4da73e7) - *jfro*
- **(kuiper-tart-agent)** image check logs in with tart's registry login - (1c46e28) - *jfro*

- - -
## v0.7.2 - 2026-12-08
#### Features
- **(kuiper-tart-agent)** skip image updates when the source digest hasn't changed - (ca89bdd) - *jfro*
- **(kuiper-agent-proto)** image digest check fields (ImageInfo digests, check_only, skipped) - (fe3b624) - *jfro*

#### Bug Fixes
- **(kuiper-tart-agent)** a digest-pinned image counts as current only once it's in tart's cache - (f61e45e) - *jfro*
- **(tart)** don't delete the last copy when updating a missing local image - (cb8e4c6) - *jfro*

- - -
## v0.7.0 - 2026-10-31
#### Features
- **(metrics)** show where each runner install came from - (158f52b) - *jfro*
- **(agents)** [**breaking**] cache runner downloads and the latest runner version - (eb2d321) - *jfro*

#### Bug Fixes
- **(agents)** [**breaking**] check GitHub runner downloads like Forgejo's - (36797f7) - *jfro*

- - -
## v0.6.0 - 2026-10-30
#### Features
- **(metrics)** [**breaking**] record runner and job timings, add a metrics page - (0dc8ffc) - *jfro*

- - -
## v0.5.2 - 2026-10-28
#### Bug Fixes
- apply logging.retention_days in the agents - (71b0d49) - *jfro*

#### Refactoring
- **(agent-lib)** generic VmAgent over a VmBackend trait - (9b9b760) - *jfro*
- **(agent-lib)** share the guest-side runner lifecycle - (38b0c25) - *jfro*
- **(agent-lib)** share the SSH transport and runner commands - (5bc5db9) - *jfro*

- - -
## v0.5.1 - 2026-10-21
#### Features
- Forgejo jobs on tart (macOS) agents and proxmox Windows VMs - (a180d8c) - *jfro*
- Forgejo backend with one-job runners on proxmox Linux VMs - (5168175) - *jfro*

#### Bug Fixes
- **(agents)** keep runner tokens out of SSH debug logs - (b159eaf) - *jfro*

- - -
## v0.5.0 - 2026-10-01
#### Features
- install script & `kuiper-tart-agent update` self-update from GitHub releases - (efca8cf) - *jfro*
- setup wizard for kuiper-tart-agent - (d05875b) - *jfro*

#### Bug Fixes
- setup label issue & API returning incomplete labels from recent change - (231bb63) - *jfro*
- cleaner label display in dashboard - (fa20bfd) - *jfro*

- - -
## v0.4.0 - 2026-09-24
#### Features
- linux VMs supported in tart-agent - (d01cb4a) - *jfro*
- report agent version in UI - (177cce8) - *jfro*
- agent log upload, consistent browser timezone datestamps in UI - (24edf43) - *jfro*

#### Bug Fixes
- reserved slot handling issues with new limits - (fb739ed) - *jfro*
- various edge cases from codex review - (1b9911c) - *jfro*
- allow fixed capacity to work with multiple images, pool per map - (c8b62b5) - *jfro*
- separate VM limits for tart agent & reporting. external tart usage awareness for limits - (d7ccf7d) - *jfro*
- avoid leaking sensitive bits over log upload - (59617bc) - *jfro*

- - -

## v0.3.1 - 2026-09-16
#### Bug Fixes
- security updates - (ae3b27c) - *jfro*

- - -

## v0.3.0 - 2026-06-17
#### Bug Fixes
- avoid selecting first image when it should use default image if base labels match - (2eabee4) - *jfro*

#### Refactoring
- shared runtime for agents handling gRPC etc - (81772a3) - *jfro*
- label handling in shared agent lib - (0e257b9) - *jfro*

- - -

## v0.2.2 - 2026-05-20
#### Bug Fixes
- ensure coordinator gets status updates on VM transitions - (90a780c) - *jfro*
- ensure max vms & labels is always current from agents - (ec77e28) - *jfro*
- cleanup old logs - fixes #18 - (28e8434) - *jfro*

- - -

## v0.2.1 - 2026-03-12
#### Bug Fixes
- (**kuiper-agent-lib,kuiper-tart-agent**) runner script being accessed across crates - (3c3dc84) - *jfro*

- - -

## v0.2.0 - 2026-03-12
#### Bug Fixes
- fix missing runner group passing along, and not destroying successful runs in debug - (1af0630) - *jfro*
- fix JIT runners for webhook mode, ensure win VMs are time sync'd - (767c543) - *jfro*

- - -

## v0.1.1 - 2026-02-19
#### Bug Fixes
- (**kuiper-forge,kuiper-tart-agent,kuiper-proxmox-agent**) queued jobs getting stuck due to failed VM start & lack of requeue - (211e86f) - *jfro*

- - -
