# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## v0.8.1 - 2026-12-15
#### Features
- **(agents)** report host cpu, memory and storage in AgentStatus - (719d6f9) - *jfro*

#### Bug Fixes
- **(kuiper-agent-lib)** run one host read at a time - (026f5ff) - *jfro*

- - -
## v0.8.0 - 2026-12-08
#### Features
- **(kuiper-agent-lib)** report supports_image_checks for backends that update images - (ded3269) - *jfro*
- **(kuiper-agent-lib)** check-only image updates and skipped images - (ffaca8a) - *jfro*
- **(kuiper-agent-proto)** image digest check fields (ImageInfo digests, check_only, skipped) - (fe3b624) - *jfro*

- - -
## v0.7.1 - 2026-11-24
#### Bug Fixes
- **(agent-lib)** time out the coordinator connect - (f984ca6) - *jfro*

- - -
## v0.7.0 - 2026-10-31
#### Features
- **(metrics)** show where each runner install came from - (158f52b) - *jfro*
- **(agents)** [**breaking**] cache runner downloads and the latest runner version - (eb2d321) - *jfro*

#### Bug Fixes
- **(agents)** don't draw Expand-Archive's progress on cached installs - (dec5893) - *jfro*
- **(agents)** [**breaking**] check GitHub runner downloads like Forgejo's - (36797f7) - *jfro*

- - -
## v0.6.0 - 2026-10-30
#### Features
- **(metrics)** [**breaking**] record runner and job timings, add a metrics page - (0dc8ffc) - *jfro*

- - -
## v0.5.2 - 2026-10-28
#### Bug Fixes
- **(agent-lib)** destroy VMs in parallel on shutdown and allow longer for it - (08c09b3) - *jfro*
- **(agent-lib)** wait for in-flight creates and destroys before a destroy returns - (4943a5a) - *jfro*

#### Refactoring
- **(agent-lib)** generic VmAgent over a VmBackend trait - (9b9b760) - *jfro*
- **(agent-lib)** share the guest-side runner lifecycle - (38b0c25) - *jfro*
- **(agent-lib)** share the SSH transport and runner commands - (5bc5db9) - *jfro*

- - -
## v0.5.1 - 2026-10-21
#### Features
- Forgejo jobs on tart (macOS) agents and proxmox Windows VMs - (a180d8c) - *jfro*
- publish forgejo-runner builds for every platform on kuiper-forge - (02b6c9d) - *jfro*
- Forgejo backend with one-job runners on proxmox Linux VMs - (5168175) - *jfro*

- - -