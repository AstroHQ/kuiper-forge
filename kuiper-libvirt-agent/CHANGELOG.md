# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## v0.3.4 - 2026-12-15
#### Features
- **(agents)** report host cpu, memory and storage in AgentStatus - (719d6f9) - *jfro*

- - -


## v0.3.1 - 2026-11-03
#### Bug Fixes
- lack of packaging of libvirt agent - (1896055) - *jfro*

- - -
## v0.3.0 - 2026-10-31
#### Features
- **(agents)** [**breaking**] cache runner downloads and the latest runner version - (eb2d321) - *jfro*

#### Bug Fixes
- **(libvirt)** give VMs one socket with all their vCPUs as cores - (9287bf2) - *jfro*

- - -
## v0.2.0 - 2026-10-30
#### Features
- **(metrics)** [**breaking**] record runner and job timings, add a metrics page - (0dc8ffc) - *jfro*

- - -
## v0.1.0 - 2026-10-28
#### Features
- **(libvirt-agent)** generate domain XML from per-image hardware settings - (36ea7a0) - *jfro*
- **(libvirt-agent)** per-VM UEFI variable store and a Windows 11 domain template - (72976d9) - *jfro*
- **(libvirt-agent)** agent for ephemeral runner VMs on a local libvirt host - (f1dd9e5) - *jfro*

#### Bug Fixes
- apply logging.retention_days in the agents - (71b0d49) - *jfro*
- **(libvirt-agent)** never leave a VM running unclaimed - (7d0325e) - *jfro*
- **(agent-lib)** destroy VMs in parallel on shutdown and allow longer for it - (08c09b3) - *jfro*

- - -