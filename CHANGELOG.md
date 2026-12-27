# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.6] - 2026-12-27

Tech Preview of ICM support: `lb_api_host` can name Lightbits ICM instead of a single cluster, and one storage entry then serves disks on every cluster attached to it. This is a Tech Preview, not for production; see Known limitations below and README "Lightbits ICM as the API endpoint (Tech Preview)". The release also fixes a case in which a VM could be started on another volume's device; the fix applies with and without ICM, and it is the reason to upgrade for everyone. No change for existing storage entries: upgrade by re-running `scripts/install.sh` on each node. Coming from 1.0.1 or earlier, follow the 1.0.2 upgrade order (README "Upgrading to 1.0.2 (breaking change)").

Validated on a 2-node Proxmox VE 9.3.1 cluster against two single-node, and then two 3-node (replica 3), LightOS 3.20.2 clusters and ICM v1.1.0: the unit suite (879 tests); the twelve existing live end-to-end suites against one cluster directly; and through ICM the new `t/e2e/icm_multicluster.sh` (start, resize, hot-add, snapshots, live migration both ways, full clone, cold start on the other node and destroy, with disks on both clusters and data compared at each step). Not covered through ICM: HA failover and an ICM outage while VMs run.

### Added

- **Lightbits ICM as the API endpoint (Tech Preview, not for production).** `lb_api_host` can name ICM instead of a cluster. ICM places each new disk on one of the clusters attached to it and reports that cluster on the volume; the plugin looks up the subsystem NQN and discovery endpoints of that cluster for every volume and connects the host there, so one storage entry serves disks on several clusters. `lb_nvme_host` is now optional (not used through ICM), `lb_subsys_nqn` is ignored for ICM volumes, and the discovery-client seed of a storage entry can list several clusters, each dropped (and its NVMe connection closed) when the entry has no active disk left on it. The storage shows active while at least one attached cluster is connected. Validated on Proxmox VE 9.3.1 against ICM v1.1.0 with two single-node LightOS 3.20.2 clusters. README "Lightbits ICM as the API endpoint (Tech Preview)"; unit test `t/icm.t`; live test `t/e2e/icm_multicluster.sh`.
- **Warning before the API token expires.** A VM start (and any other task that activates a disk) logs a warning in its task log once the storage's `lb_jwt` has fewer than 30 days left, or has expired.

### Changed

- **A volume being deleted is no longer listed.** `pvesm list` and the GUI leave out volumes in state `Deleting`. A cluster drops such a volume from its listing within moments; ICM keeps reporting it until its next refresh (about 30 seconds), during which Proxmox still showed the disk.

### Fixed

- **A VM could be started on another volume's device.** The plugin matched a volume to its block device by subsystem NQN and namespace ID only. A namespace ID is unique inside one cluster, so a volume living on a different cluster than the one the host is connected to matched whichever unrelated volume had the same namespace ID there, and the guest was started on that volume's disk (reproduced with two clusters behind one ICM endpoint). The device's UUID, which LightOS sets to the volume UUID, must now match as well; a mismatch fails the activation with an error naming both volumes. No change against a single cluster.

### Known limitations

- Through ICM (Tech Preview): no capacity figures (the storage shows 0 total, used and available), no snapshot rollback (`qm rollback` is refused before the VM is stopped), no control over which cluster a disk is created on, and only the one project ICM serves.
- An idle NVMe connection can stay on a node after `discovery-client` is restarted. `discovery-client` remembers the clusters it has connected to and reconnects all of them when it restarts (a reboot, or the plugin's own restart of it when a connection does not appear in time), including a cluster this node has no active disk on. The plugin disconnects a cluster when the last disk on it is detached, so such a connection stays until a disk of that cluster is attached and detached on the node, or until `nvme disconnect -n <subsystem NQN>` is run. With one cluster per storage entry the next detach clears it; through ICM with several clusters it can stay longer. It does not affect which device a disk is given.

## [1.0.5] - 2026-11-18

Adds optional compression for new volumes, set per storage entry with `lb_compression`, and refuses two storage entries that would share the same volumes (same cluster, project and owner id), a configuration that could end in a VM's disk being freed. The check recognises the cluster by a common API endpoint or by asking it for its identity; when two entries have no endpoint in common and a cluster does not answer in time, the change is accepted with a warning that names the entries it could not check, so the check is a safeguard, not a guarantee. Also validated on the Proxmox storage API 17 (`libpve-storage-perl` 9.1.18) and on LightOS 3.22.1. No change for existing storage entries: upgrade by re-running `scripts/install.sh` on each node. Upgrade every node of a Proxmox VE cluster before setting `lb_compression`: a node on an earlier release ignores the option and drops it from `storage.cfg` on its next storage change. Coming from 1.0.1 or earlier, follow the 1.0.2 upgrade order (README "Upgrading to 1.0.2 (breaking change)").

Validated on Proxmox VE 9.2.28 (`libpve-storage-perl` 9.1.16, storage API 16, and 9.1.18, storage API 17) against single-node LightOS 3.21.1 and 3.22.1 clusters: the unit suite (800 tests), the eleven existing live end-to-end suites and the new `t/e2e/compression.sh`; on a 2-node HA cluster with a corosync QDevice, live migration of a VM on a compressed storage (12 to 27 ms downtime, data checksums unchanged) and HA failover after a hard power cut of a node (VM restarted on the surviving node after 195 s, synced data intact).

### Added

- **Compression for new volumes** ([#70](https://github.com/LightBitsLabs/pve-lightbits/issues/70)). New optional storage property `lb_compression` (boolean, default off). When set, `alloc_image` sends it to LightOS as the volume's `compression` setting (`"true"`/`"false"`), so every disk created on that storage entry afterwards, cloud-init drives included, is compressed (or explicitly not). Unset, the create request is unchanged from earlier releases and volumes keep the cluster default (compression off). Existing volumes are not touched. Enable with `pvesm set <storeid> --lb_compression 1`; to mix compressed and uncompressed disks, use two storage entries on the same cluster, each with its own `lb_owner_id` or `lb_project` (see the fix below). `pvesm` stores the value as `1`/`0`; set the option only once every node of the Proxmox VE cluster runs this release, since an older node ignores it and drops it from `storage.cfg` on its next storage change. README "Compression", unit test `t/compression.t`, live test `t/e2e/compression.sh`.

### Changed

- **Validated storage API maximum raised from 16 to 17** for `libpve-storage-perl` 9.1.17/9.1.18 (in Proxmox's `pve-test` repository as of 2026-11-17). Hosts on those packages logged `Plugin "PVE::Storage::Custom::LightbitsPlugin" is implementing an older storage API, an upgrade is recommended` on every `pvesm` and GUI storage call. API 17 adds guest volume types (`vm-vol`, `vm-state`, `ct-vol`) that a storage may be restricted to, endpoints describing the installed storage plugins, and an opt-in way for third-party plugins to isolate their property names; `images` keeps allowing every VM volume and this plugin does not opt in, so there is no plugin behaviour change. Validated on Proxmox VE 9.2.28 with `libpve-storage-perl` 9.1.18 against a single-node LightOS 3.21.1 cluster: the warning reproduced before the change and is gone after it, and all eleven live end-to-end suites pass.

### Fixed

- **Two storage entries could share the same volumes** ([#71](https://github.com/LightBitsLabs/pve-lightbits/issues/71)). The plugin selects a storage entry's volumes by Lightbits project and owner id, not by storage id, so two entries on one cluster with the same `lb_project` and the same owner id both listed every volume: `qm rescan` attached the second copy to the VM as an "unused disk", and removing it freed the volume in use. `pvesm add` and `pvesm set` now refuse an entry that would share cluster, project and owner id with another `lightbits` entry, naming the other entry; both must be enabled and able to run on a common node, and the cluster is recognised by a shared API endpoint or, failing that, by its UUID. An update that does not touch `lb_api_host`, `lb_project`, `lb_owner_id`, `disable` or `nodes` is not checked, so an existing pair can still be maintained; using such a pair logs a warning (endpoint comparison only, no API call). No change to volumes or labels. README "More than one storage entry on the same cluster"; unit test `t/storage_collision.t`.

## [1.0.4] - 2026-10-26

Hardens snapshot rollback: the plugin now waits until LightOS has applied the rollback before returning, instead of relying on the volume state alone. The installer can also install discovery-client from another release of Lightbits' repository, and the docs make clear that its default Ubuntu repository path is not an Ubuntu requirement. No configuration or storage changes: upgrade by re-running `scripts/install.sh` on each node. Coming from 1.0.1 or earlier, follow the 1.0.2 upgrade order (README "Upgrading to 1.0.2 (breaking change)").

### Fixed

- **Snapshot rollback now waits for the rollback itself to finish** ([#64](https://github.com/LightBitsLabs/pve-lightbits/issues/64)). LightOS applies a rollback asynchronously, and the plugin treated the volume's first `Available` state as completion, a state the volume is already in before the request. In rare cases, on a busy or recovering cluster, the call could therefore return before the rollback was applied. The plugin now waits until LightOS has accepted the rollback (the volume's `ETag` changes or it enters the `Rollback` state) and the volume is `Available` again, with the existing timeout and failure handling. Not observed causing a problem in testing; LightOS normally completes a rollback within milliseconds. Unit test `t/volume_snapshot_rollback.t` extended.

### Changed

- **Installer: the discovery-client repository release can be overridden** ([#67](https://github.com/LightBitsLabs/pve-lightbits/issues/67)). `scripts/install.sh` installs `discovery-client` from Lightbits' apt repository under its Ubuntu path (`ubuntu jammy`), because that is where Lightbits publishes the package; it is a static binary that runs on Proxmox VE (Debian) as is. The default is unchanged. `LB_DSC_REPO_DISTRO` / `LB_DSC_REPO_CODENAME` now select another release of that repository (values are checked; an unknown release ends in the installer's existing warning). README explains the choice, and the RHEL/Rocky `dnf` instructions, which do not apply to Proxmox VE, are removed.

## [1.0.3] - 2026-10-24

Fixes the installer so that an upgrade reaches every Proxmox daemon that loads the plugin. With earlier installers, `pve-ha-lrm` kept the previous module after an upgrade; after the 1.0.2 token move this made HA restarts after a node failure fail. No plugin code changes since 1.0.2: upgrade by re-running `scripts/install.sh` on each node. Coming from 1.0.1 or earlier, follow the 1.0.2 upgrade order below (README "Upgrading to 1.0.2 (breaking change)").

### Fixed

- **HA restarts failed after an upgrade until `pve-ha-lrm` was restarted.** `scripts/install.sh` and `scripts/uninstall.sh` restarted only `pvedaemon` and `pvestatd`, but `pve-ha-lrm`, `pve-ha-crm`, `pvescheduler` and `pveproxy` load storage plugins too and kept the previous module in memory. After an upgrade to 1.0.2 and the token move, the HA daemon on an upgraded node still ran the 1.0.1 module, skipped the storage (`missing value for required option 'lb_jwt'`), and every HA restart onto that node failed (found by the long-run test: HA VMs ended in `error` state after a node power cut). Both scripts now restart all of these daemons (`pveproxy` with a reload, the HA services only where they run); running VMs, including HA-managed ones, are not stopped or moved. On a node already upgraded with an earlier installer, run `systemctl restart pvescheduler pve-ha-lrm pve-ha-crm` and `systemctl reload-or-restart pveproxy`.

## [1.0.2] - 2026-10-24

> **Upgrade every node of the Proxmox VE cluster before running `pvesm set` on a Lightbits storage.** This release moves the API token out of `storage.cfg` on the first `pvesm set`; after that, nodes still on 1.0.1 or earlier lose the storage until they are upgraded. Follow the README section "Upgrading to 1.0.2 (breaking change)", which also covers checking each node, recovery and rollback.

The cluster-wide API token (`lb_jwt`) is now a Proxmox sensitive property: it is no longer stored in `/etc/pve/storage.cfg` or returned by the storage API, but kept in a root-only file under `/etc/pve/priv/storage/`. Existing storage entries keep working after the upgrade and are migrated by the first `pvesm set`.

### Security

- **`lb_jwt` is now a Proxmox sensitive property.** The cluster-wide API token is no longer written to `/etc/pve/storage.cfg` (mode `0640`, readable by the `www-data` group that runs the web interface) and is no longer returned by `GET /storage/<storeid>` to roles with `Datastore.Allocate`. It is stored in `/etc/pve/priv/storage/<storeid>.pw`, root-only `0600`, replicated by the Proxmox cluster file system, and removed with the storage. Set and rotate it as before with `pvesm set <storeid> --lb_jwt <token>`. The token is loaded into a copy of the storage configuration at each entry point, never into Proxmox's own copy, so it cannot be written back to `storage.cfg`; a path without a token fails with an explicit error instead of an opaque `401`. New unit test `t/sensitive_jwt.t` (including a guard that fails for any future entry point that skips the token) and live test `t/e2e/sensitive_jwt.sh`; the other live tests read the token from the new location.

### Changed

- **Breaking for mixed-version clusters: upgrade every node before any `pvesm set`.** An existing storage keeps its token inline in `storage.cfg` and works unchanged until the first `pvesm set` on it (any option, or an edit in the web interface) from a node running this release, which moves the token to the private file. From then on a node still on 1.0.1 or earlier no longer has the storage at all (those versions require `lb_jwt` in `storage.cfg` and skips the section: `missing value for required option 'lb_jwt'`), so VM starts, migrations and HA restarts on that node fail; running VMs keep their I/O. See the README section "Upgrading to 1.0.2" for the upgrade order, how to check each node, recovery of a node that lost the storage, and rollback to 1.0.1.

## [1.0.1] - 2026-10-24

Fixes an ownership gap found by fuzzing during the long-run validation of 1.0.0: a hand-made volume ID that named one VM but carried another VM's disk UUID was accepted, which let one VM attach, resize, snapshot or delete another VM's disk. Every path that hands out or changes a volume now checks the VM id in the volume name against the volume's ownership label. Volume IDs Proxmox itself generates are unaffected, so no configuration change is needed: upgrade by re-running `scripts/install.sh` on each node. Also adds README guidance on snapshots and clones made outside Proxmox, the recommended SCSI controller, and a link to the video walkthrough.

### Fixed

- **A volume ID naming the wrong VM could reach another VM's disk.** The plugin resolves a volume by its LightOS UUID alone, while Proxmox takes the owning VM (and the permissions it checks) from the VM id in the volume name, and the two were never compared. A hand-made volume ID pairing one VM's id with another VM's disk UUID (`<storage>:vm-<A>-<uuid of VM B's disk>`) was accepted: `qm set <A> --scsiN <it>` attached VM B's disk to VM A, and `pvesm free <it>` deleted it. Every path that hands out or changes a volume (attach/size, activate, free, resize, snapshot, snapshot delete, rollback) now refuses a volume name whose VM id does not match the volume's `pveVmid` label, with an error naming both, before any change reaches the cluster. Volume IDs Proxmox itself generates are unaffected. Deleting a snapshot of a volume that no longer exists is now a no-op: with the volume gone there is nothing left to prove ownership with, so a snapshot it left behind is kept for the operator instead of being deleted through any volume name. New unit test `t/volid_vmid_mismatch.t`; verified live on Proxmox VE 9.2.21 against LightOS 3.21.1.

### Documentation

- README recommends VirtIO SCSI (`--scsihw virtio-scsi-single`) as the SCSI controller for VMs on Lightbits storage; the VM example uses it. Proxmox's CLI/API default is the emulated `lsi` controller.
- README caution: freeing a disk deletes every Lightbits snapshot of it, including ones made outside Proxmox; a clone made with `lbcli` from a snapshot of a Proxmox disk inherits its ownership labels and is treated as that VM's disk (rescan adds it as unused, destroy then deletes it) unless created with its own `--labels`.
- README links the video walkthrough "Deployment Guide: NVMe/TCP Block Storage for Proxmox VE" on the Lightbits Labs YouTube channel.

## [1.0.0] - 2026-10-24

First generally available release. The plugin now covers the full VM disk lifecycle on Lightbits storage across a Proxmox VE cluster: create, attach, resize, snapshot and rollback, live migration and HA failover between nodes, cloud-init drives, API failover across management nodes, and TLS certificate pinning. Since 0.9.7 it adds a warning when an API call had to fail over past an unreachable management node, rate-limited so a node that stays down does not flood the journal, and a clearer error when a snapshot is asked for as a block device.

Validated on Proxmox VE 9.2.21 (`libpve-storage-perl` 9.1.13, storage API 16) on a 2-node HA cluster with a corosync QDevice against LightOS 3.21.1: the unit suite (590 tests), all ten live end-to-end suites (plugin load, identity, TLS, foreign volumes, snapshots, stale symlink, vanished resource, project isolation, orphan cleanup, cloud-init) and the Proxmox Storage Plugin Test Suite (PASS: 21 validated, 1 unsupported (linked clones), 5 not tested (not applicable to a block storage), 0 failed, including cross-node migration with data integrity, backup and restore of a running VM, and discard) pass; live migration between nodes (17 to 93 ms downtime) and HA failover after a hard power cut of a node (VM restarted on the surviving node in under 190 s, synced data intact) were verified on the same cluster. Earlier releases were validated on LightOS 3.18.4 and on 3-node LightOS 3.20.1 clusters, including a two-day reliability run with node failures and zero data verification errors.

TLS verification of the API connection stays **off by default**, as in 0.9.6 and 0.9.7: turning it on unconditionally would break every existing storage entry, and a LightOS cluster's own certificate can only be verified by pinning. Pin it with `pvesm set <storeid> --lb_fingerprint <sha256>`; the README documents the procedure and certificate rotation. Upgrading from 0.9.x is a re-run of `scripts/install.sh` on each node; no storage configuration change is needed.

Known limitations at 1.0.0, all documented in the README: a project-scoped JWT shows the storage inactive (use a cluster-level token); bursts of parallel allocations can hit Proxmox's per-storage lock timeout (retry or limit parallelism); snapshots cannot be read as a block device; clones of a template are full clones (no linked clones); without internet access `discovery-client` must be installed manually.

### Documentation

- README: removed the outdated "No live migration" limitation (live migration has worked since 0.9.2, which grants each node access to the volume at activation) and added live migration and HA failover to the capability table and roadmap.
- README: the multi-node `pvesm add` example now includes `--shared 1`, `--lb_owner_id` and `--lb_replica_count 3`, with an explanation of why a Proxmox VE cluster needs the first two and why `lb_owner_id` must be set before the first volume is created.
- README: recommendation to enable `EnableTrim` on the Lightbits cluster when used with Proxmox VE (LightOS ships it off, so guest discards do not free space); the plugin does not change the setting. Troubleshooting entry for a project-scoped JWT; known limitations for project-scoped tokens, allocation bursts and linked clones from templates (full clones only); tested LightOS versions (3.18.4, 3.20.1, 3.21.1) and `libpve-storage-perl` up to 9.1.13 in the compatibility table; JWT path corrected to `/etc/lbcli/lbcli.yaml`.

### Fixed

- `path()` no longer claims `Snapshots not supported by Lightbits plugin` when asked for a snapshot ([#48](https://github.com/LightBitsLabs/pve-lightbits/issues/48)). Snapshots are supported; what is not is reading a snapshot as a block device. The error now says so and names the snapshot: `Lightbits snapshot '<snap>' of <volname> cannot be accessed as a block device; roll back to it, or clone or back up the VM from its current state`. README Limitations entry; new unit test `t/path_snapshot.t`.

### Changed

- API failover is no longer silent ([#47](https://github.com/LightBitsLabs/pve-lightbits/issues/47)): a call that succeeds only after skipping one or more `lb_api_host` endpoints logs one warning line naming the skipped endpoints and their status (`Lightbits API <method> <path> succeeded via <host> after failing via <host> (<status>); check those lb_api_host endpoints`), visible in the task log and the `pvestatd`/`pvedaemon` journals. Status lines only, never the token or response body. Retry rules unchanged. New unit test `t/api_failover_warning.t`; README troubleshooting entry.
- The failover warning is rate-limited per endpoint ([#51](https://github.com/LightBitsLabs/pve-lightbits/issues/51)): the first failover past an endpoint warns at once, repeats stay silent for 10 minutes and then warn again as a reminder, and a call answered by that endpoint resets it. Without this, `pvestatd`'s status polling repeated the line every few seconds per storage and node for as long as one management node was down. State is one stamp file per endpoint under `/run/pve-lightbits/` (tmpfs), shared by all PVE processes; if it cannot be written the warning is emitted as before. Inside a PVE task (VM start, migrate, clone, resize) the warning is never suppressed and does not use up the shared allowance, so it always reaches the operation's task log.

## [0.9.7] - 2026-10-07 - Tech Preview

Tech Preview release. Clears the `Plugin "PVE::Storage::Custom::LightbitsPlugin" is implementing an older storage API, an upgrade is recommended` line that every `pvesm` call and GUI storage view logs on Proxmox VE 9.2.21 hosts updated to `libpve-storage-perl` 9.1.12 (storage API 16; additive, no plugin behaviour change), and adds the tests that catch the next Proxmox API bump before users see it: a weekly CI check against the Proxmox package index, a live plugin-load end-to-end test, and a unit guard on the validated version. Validated live on a Proxmox VE 9.2.21 node running `libpve-storage-perl` 9.1.12 against a single-node LightOS 3.18.4 cluster: the warning reproduced with v0.9.6 and is gone with this release, `pvesm` and GUI storage calls are clean, and the nine live end-to-end suites (identity, TLS, snapshots, foreign volumes, stale symlink, vanished resource, project isolation, orphan cleanup, cloud-init) plus the new plugin-load check all pass; the same reproduction and fix were confirmed on a 2-node PVE 9.2.21 cluster against a 3-node LightOS 3.20.1 cluster. Still ahead of production readiness.

### Added

- `t/ci/storage_api_drift.sh` and a weekly-scheduled CI job: downloads the newest `libpve-storage-perl` from the Proxmox `pve-no-subscription` and `pvetest` indexes, reads its `APIVER`/`APIAGE`, and fails when it is newer than the plugin's `$TESTED_APIVER` (exit 1: updated hosts would log the "older storage API" warning; exit 2: the loader would reject the plugin), printing the relevant changelog lines. Catches a Proxmox API bump before users do, without a Proxmox host.
- `t/e2e/plugin_load.sh` (live, on a real node): `pvesm status` emits no "older storage API" warning or plugin load error, the plugin's `api()` equals the host's `PVE::Storage::APIVER()`, the `lightbits` type is registered and the storage is active, and the PVE daemons have not logged the warning since the installed plugin file last changed.
- `t/api_version.t` now reads `$TESTED_APIVER` from the plugin source and fails if the test's own constant drifts from it.
- README troubleshooting entry for the "older storage API" message.

### Fixed

- Bumped the validated storage API maximum from 15 to 16 for `libpve-storage-perl` 9.1.12 (published to `pve-no-subscription` on 2026-10-03; PVE 9.2.21 hosts updated since then run it). Hosts on that package logged `Plugin "PVE::Storage::Custom::LightbitsPlugin" is implementing an older storage API, an upgrade is recommended` on every `pvesm` and GUI storage call because `api()` clamped to 15. API 16 is additive: it adds volume-name/format helper methods on the base class (`get_parsed_format`, `is_valid_format`, `volname_for_format`, `get_format_extension`, `volname_with_format`) that PVE calls only from the base-class `alloc_image` and `rename_volume`, which this plugin does not use, and the `import` content type, which this plugin does not offer. No plugin behavior change.

## [0.9.6] - 2026-10-06 - Tech Preview

Tech Preview release. A VM's cloud-init drive can now live on Lightbits storage, so `qm clone --full --storage <lb>` and `qmrestore --storage <lb>` of cloud-init VMs work and HA no longer depends on a cloud-init image on `local`; TLS verification of the API connection is available through certificate pinning (`lb_fingerprint`, the mode that works against a LightOS cluster) or a CA (`lb_ssl_verify` / `lb_ca_file`); `get_identity` is stable across spellings of the same endpoint list; and the install scripts have `--help`. Validated live on a 2-node Proxmox VE 9.2.21 cluster against a 3-node LightOS 3.20.1 cluster (cloud-init create/update/clone/restore/purge, offline migration of a cloud-init VM between nodes, TLS pin/mismatch/rotation staging, identity, plus the six earlier live suites). **TLS verification stays off by default in this release**, a deliberate decision: enabling it unconditionally would break every existing storage entry, and a LightOS cluster's own certificate can only be verified by pinning. Pin it (`pvesm set <storeid> --lb_fingerprint <sha256>`); the README documents the procedure and certificate rotation. Still ahead of production readiness.

### Added

- `scripts/install.sh` and `scripts/uninstall.sh` accept `-h` / `--help` and print full usage: what the script does step by step, its options, requirements, exit codes, and — for the uninstaller — what it deliberately leaves in place (your Lightbits volumes and snapshots, the `nvme-cli`/`discovery-client` packages, and live NVMe-oF connections). Arguments are parsed before the root check, so `--help` works as an unprivileged user.
- CI asserts that both scripts print usage for `-h`/`--help` and reject an unknown option with exit status 2 without writing to stdout.
- **TLS verification of the LightOS API connection** via the new `lb_fingerprint`, `lb_ssl_verify` and `lb_ca_file` storage options. Previously verification was hardcoded off, so the `lb_jwt` bearer token was sent over an unauthenticated TLS connection on every API call and an on-path attacker could present any certificate and capture it. Verification remains **off by default** (enabling it unconditionally would break existing storage entries) but can be enabled per storage. `lb_fingerprint` pins the SHA-256 fingerprint of the API certificate, as Proxmox's own PBS storage does, and is the mode that works against a LightOS cluster as shipped: the cluster issues its API certificate from a per-cluster internal CA to the name `api.service` with no SAN and does not hand the CA out, so CA-based verification of an IP-addressed endpoint cannot pass; all nodes present the same certificate (verified live across six endpoints of a 3-node LightOS 3.20.1 cluster, 2026-10-06), so one fingerprint covers every `lb_api_host` entry, and a mismatch fails with `certificate verify failed`. A comma-separated list of fingerprints is accepted so a certificate rotation can be staged without a gap (add the new one before, remove the old one after); a stale pin affects the control plane only (status, allocation, activation, so VM starts and HA restarts), never the NVMe/TCP data path of running guests. `lb_ssl_verify` enables peer and hostname verification against the host's trust store or `lb_ca_file` for clusters fronted by a properly issued certificate. An unreadable `lb_ca_file` or a malformed fingerprint fails the call rather than silently falling back to an unverified connection.
- `t/api_tls.t` (unit) and `t/e2e/api_tls.sh` (live, on a real node): default off, verification on without a CA fails closed, a pinned fingerprint connects and allocates, a wrong fingerprint fails closed, clearing the options restores the default.
- `t/e2e/get_identity.sh` (live, on a real node): two differently spelled storage entries for the same cluster and project report the same identity through the real PVE stack, a different project stays distinct.
- `t/cloudinit_volume.t` (unit) and `t/e2e/cloudinit.sh` (live, on a real node): create with `--ide2 <lb>:cloudinit`, ISO read back from the Lightbits device, `qm cloudinit update` regenerating it in place, single listing entry with no `unused` duplicate after `qm rescan`, `qm clone --full --storage <lb>` and `vzdump` + `qmrestore --storage <lb>` giving recognised cloud-init drives, start/stop activating and deactivating the volume, and `qm destroy --purge` leaving nothing on the cluster.

### Changed

- Both scripts now reject unrecognised arguments with an error and exit status 2 instead of ignoring them. Previously `install.sh` ignored every argument, and `uninstall.sh` only looked for an exact `--force`, so a typo such as `--forse` was silently discarded and the script carried on in non-forcing mode while the operator believed otherwise.

### Fixed

- **A VM's cloud-init drive can now live on Lightbits storage** ([#41](https://github.com/LightBitsLabs/pve-lightbits/issues/41)). qemu-server recognises a cloud-init drive purely by its volume name, `vm-<vmid>-cloudinit`, and asks the storage to allocate exactly that name; `alloc_image` ignored the request and returned the usual `vm-<vmid>-<uuid>`, so Proxmox never treated the volume as cloud-init: no ISO was written into it, the guest booted without user-data, `qm cloudinit update` did nothing, and `qm destroy --purge` left the 4 MiB volume behind (one leaked volume per `qm clone --full --storage <lb>` or `qmrestore --storage <lb>` of a cloud-init VM, reproduced live 2026-10-04). Keeping the drive on `local` instead broke HA failback after a node loss until the stale local image was removed by hand. `alloc_image` now honours the cloud-init name, labels the volume `pveRole=cloudinit` and names it `vm-<vmid>-<vmgenid>-cloudinit` on LightOS; `parse_volname`, `path`, `list_images` and every method that takes a volname resolve such a volume through its labels, its device symlink is keyed on the volname, a second cloud-init volume for the same VM is refused with the existing one named, and a cloud-init volume that no longer exists is idempotent for `free_image` and snapshot deletion. Regular disks are unchanged.
- `get_identity()` now normalises the `lb_api_host` endpoint list (parse, lowercase, add the implicit `:443`, sort) instead of interpolating the raw configured string. Because `lb_api_host` is a free-form comma-separated list, the same cluster is routinely written differently on different nodes — a different node order, extra whitespace, a hostname in another case, or a port left implicit — and each spelling produced a different identity, defeating the purpose of the storage API 14 feature. The port matters because the plugin always builds an `https://` URL, so `10.0.0.1` and `10.0.0.1:443` are the same endpoint; a genuinely different port is still preserved and still yields a distinct identity. Entries listing a genuinely different subset of cluster nodes still differ; resolving that would require an API call, and `get_identity()` is deliberately kept a pure, non-failing function of the config.

## [0.9.5] - 2026-10-05 - Tech Preview

Tech Preview release. Three control-plane fixes found by a two-day reliability validation on a 2-node Proxmox VE 9.2.21 cluster against a 3-node LightOS 3.20.1 cluster (live migration, HA fencing, node power-cut, data-leg partition, LightOS node stop and rolling restart, 5 h of lifecycle churn): a node whose last Lightbits volume was deactivated can start its next VM again without operator help, parallel full clones from one template no longer race on the shared source volume, and mutating REST calls fail over to another `lb_api_host` endpoint when a LightOS API node is down. The data path recorded zero `fio --verify` errors through every fault, before and after the fixes. Still ahead of production readiness.

### Fixed

- **First VM start on a "cold" node no longer fails.** When the last Lightbits volume on a node is deactivated the plugin disconnects the NVMe subsystem and removes its discovery-client config; on the next activation it rewrites the config and waits for discovery-client to connect — which, after such a full teardown, discovery-client did not do (LightOS 3.20.1 `discovery-client 3.20.1b29846522522-1`, validated 2026-10-04: no reconnect for 9+ minutes, every `qm start` failing with `Block device for volume … did not appear` after the 60 s wait, while a `systemctl restart discovery-client` made the next start succeed at once). `activate_volume` now restarts discovery-client if no connection appears within 10 s of writing the config (`$DSC_NUDGE_AFTER`), once, and keeps waiting up to 45 s in total (`$DSC_CONNECT_WAIT`), logging why. The restart is harmless for running guests: NVMe connections are owned by the kernel and survive even `kill -9` of the daemon. Affects the first VM start after maintenance, an HA evacuation or a reboot without `onboot` guests — anywhere a keeper VM is not kept running.
- **Concurrent activations of the same volume no longer fail with `Cannot create symlink …: File exists`.** Parallel full clones from one template activate the shared source volume at the same time; `activate_volume` checked "symlink already current", unlinked, then called `symlink()` with no tolerance for a racing creator, so the loser died although the link now pointed at the right namespace (1 of 3 parallel clones failed live on 2026-10-04). An `EEXIST` whose link resolves to the correct namespace is now success; a link to a different device is still an error.
- **REST calls now fail over to the next `lb_api_host` endpoint when the connection could not be established, for every method, mutations included.** `_api` chose a random start endpoint and let POST/PUT/DELETE die on the first failure of any kind, including LWP's synthetic "Internal response" for *connection refused / timeout / TLS error* — a failure that never reached the cluster and is therefore safe to retry elsewhere. Only connect-level failures (`Can't connect to …`, TLS handshake) qualify for mutating calls; a read timeout or a reset after the request was written may already have taken effect and stays single-shot, as does any real 5xx. Reproduced live on 2026-10-04 during a single-node LightOS API outage on a 3-node cluster: with two of six configured endpoints on the dead node, about a third of all snapshot, rollback and snapshot-delete calls failed with `500 Can't connect to <host>:443 (Connection refused)`, each one leaving its VM locked (`lock=snapshot-delete` / `lock=rollback`) until an operator ran `qm unlock`. The rule that a *genuine* 5xx from the cluster is not retried for mutating calls (it may arrive after the mutation took effect) is unchanged.

### Added

- `t/activate_volume_cold_node.t`, `t/activate_volume_race.t` and the extended `t/api_failover.t` (unit): no nudge while discovery-client connects on its own, exactly one nudge then success, unchanged failure when nothing helps; a racing creator of the correct symlink is tolerated and a wrong one is not; connect-level failures fail over for every method while read timeouts, resets and genuine 5xx stay single-shot for mutations.

## [0.9.4] - 2026-10-04 - Tech Preview

Tech Preview release. Makes the plugin safe to point at a LightOS project that already holds other consumers' volumes: everything the plugin lists, sizes, activates, resizes, snapshots or deletes must carry its own ownership labels, so a shared project can no longer lose a foreign volume to a `pvesm free` or have its ACL rewritten by an attach. Validated end-to-end on a 2-node Proxmox VE 9.2.21 cluster against a pre-populated 3-node LightOS 3.20.1 cluster, including the upstream Storage Plugin Test Suite (20 validated, 0 failed), but still ahead of production readiness.

### Fixed

- **The plugin no longer lists, activates or deletes volumes it did not create.** `list_images` treated every volume in the project *without* a `pveNode` label as this node's, so on a LightOS project that is shared with other consumers — volumes created with `lbcli`, by an application server, or by another hypervisor — every foreign volume showed up in `pvesm list` and in the storage's *VM Disks* view as an unowned (`vm-0-<uuid>`) "unused disk". From there a single `pvesm free` (or the UI's *Remove*) deleted the foreign volume together with its snapshots, because `free_image` had no ownership check; and attaching a foreign volid to a VM made `activate_volume` rewrite the foreign volume's ACL to add this host's NQN, which was never reverted. Both were reproduced live on a pre-populated 3-node LightOS 3.20.1 cluster (2026-10-04). Ownership is now decided in one place (`_is_owned_volume`) and is **strictly label-based**: a volume is this storage's only when it carries the plugin's `pveVmid` and `pveNode` labels with `pveNode` equal to the storage's owner id. Everything else — no labels, a `pveNode` label alone, a different `pveNode` — is invisible to `list_images`, and every path that takes a volid (`volume_size_info`, `activate_volume`, `free_image`, `volume_resize`, `volume_snapshot`, `volume_snapshot_delete`, `volume_snapshot_rollback`) refuses it before any mutating API call — `volume_size_info` included, so a foreign volid cannot even be written into a stopped VM's config with `qm set` — with an error naming the volume, the project and the storage's owner id (recorded as a failed task in PVE). A volume that no longer exists is still an idempotent no-op for `free_image`. Volumes PVE created itself and the existing per-node isolation (`lb_owner_id`) are unaffected.
- `alloc_image` now deletes a volume that was created on the cluster but never became usable, instead of leaving it stranded. Proxmox only starts tracking a volume once `alloc_image` returns a volid, so when the volume entered a terminal `Failed` state or never reached `Available`, the function raised an error and left an orphan behind that nothing would ever reap — holding its name (LightOS enforces per-project name uniqueness, so a retry for the same VM collided on the same disk index) and, depending on the failure, its space. Cleanup is best-effort: a cleanup that itself fails warns and names the volume for manual removal rather than masking the original creation error.
- `LICENSE` is now the verbatim Apache License 2.0 text from apache.org. The previous file was headed "Apache License, Version 2.0" but its wording had drifted from the official text in a number of clauses (among them the definitions of "Contribution" and "Contributor", the redistribution terms in section 4, and sections 8 and 9), and it carried a copyright line above the license body. The official text has no per-project edits, so GitHub could not identify the license and showed it as "Other". The copyright notice stays in `NOTICE` and in the `SPDX-License-Identifier: Apache-2.0` header of every source file; the license terms of the project are unchanged.

### Changed

- **No more name-based ownership.** Earlier versions also treated an *unlabelled* volume as this node's when its name started with `vm-<vmid>-`. That fallback is gone: every release of this plugin has written the ownership labels on `alloc_image`, so the only volumes affected are ones that were created by hand to look like plugin volumes or that had their labels replaced out of band. Such a volume can be re-adopted with `lbcli update volume --labels pveVmid=<vmid>,pveNode=<owner-id>` (see README, "Volumes the plugin does not own").

### Added

- `t/foreign_volume_guard.t` (unit) and `t/e2e/foreign_volumes.sh` (live, on a real node): a volume created outside the plugin in the storage's project is never listed, `pvesm free` and attaching it by volid are refused with the volume and its ACL byte-identical afterwards, and plugin-created volumes on the same storage keep working. Variants cover an unlabelled volume, a decoy carrying only a `pveNode` label, another PVE cluster's volume and an `ALLOW_ANY` volume.

## [0.9.2] - 2026-07-28 - Tech Preview

Tech Preview release. Three reliability fixes for volumes shared between hosts or managed outside Proxmox, plus a live end-to-end regression suite covering each of them.

### Fixed

- `activate_volume` now grants the activating host's NQN on the volume's ACL, additively and idempotently. `alloc_image` only ACLs the creating host, so a volume activated on a *different* host — offline migration, HA failover, or `shared=1` multi-node access — never saw its namespace appear and activation timed out with no hint that the cause was ACL rather than connectivity. Existing ACL entries are preserved (concurrent hosts each keep access) and no API call is made when the host is already present (the common case). Validated live: a volume whose ACL was stripped to a foreign NQN activates correctly, with the ACL extended, not replaced.
- A volume or snapshot deleted outside Proxmox is now reported as gone instead of being read as an empty resource. `_api` maps a 404 to an empty hash so idempotent deletes can treat "already gone" as success, but callers that read fields out of the result saw an empty hash as "present, just not converged yet". A volume deleted out of band mid-operation therefore made `alloc_image`, `volume_resize`, `volume_snapshot`, and `volume_snapshot_rollback` poll out their full 30-60 iteration timeout and then blame a cluster convergence problem; `volume_rollback_is_possible` compared two zero sizes and allowed a rollback that could not work; and `volume_size_info` reported the disk as 0 bytes. These paths now fail immediately with an error naming the missing resource. The idempotent delete paths (`free_image`, `_delete_snapshot`) are unchanged.
- `activate_volume` now re-validates an existing `/dev/lightbits/<storeid>/<uuid>` symlink against the volume's subsystem NQN and NSID instead of trusting any block device found at that path. NVMe controller numbering is not stable across a disconnect/reconnect or path flap, so a symlink left by an earlier activation could dangle — making every later activation fail with `Cannot create symlink ...: File exists` until it was removed by hand — or, worse, resolve to a namespace that now belongs to a different volume, in which case activation reported success and handed QEMU the wrong disk. A symlink that no longer matches is replaced.

### Added

- Live end-to-end regression suites under `t/e2e/`, run against a real Proxmox node with a configured Lightbits storage: `project_isolation.sh` (operations in one LightOS project can never touch volumes in another, in either direction), `stale_symlink.sh` (dangling and wrong-volume symlinks are repaired on activation, validated against `/sys` nsid and subsystem NQN), and `vanished_resource.sh` (out-of-band deletions fail accurately and immediately where read, while the idempotent delete paths keep treating "already gone" as success). All validated on a 3-node LightOS 3.20.1 cluster alongside the existing `snapshots.sh`.

## [0.9.1] - 2026-07-26 - Tech Preview

Tech Preview release. Feature-complete for the documented lifecycle (create, attach, resize, snapshot, rollback, detach, delete) and validated end-to-end on live multi-node clusters, but not yet recommended for production workloads.

### Fixed

- Operator-facing error strings are now plain ASCII. A Unicode em-dash in the REST API error message and in the `lb_nvme_host` property description was double-encoded by Proxmox's task-log layer, so the Proxmox GUI, `journalctl`, and task logs showed garbled bytes instead of the actual error text — hiding the real cause of a failure exactly when an operator needed it.
- `scripts/install.sh` no longer discards the output of the `discovery-client` install step, so a failed install reports its root cause instead of failing silently. The captured output goes to a `mktemp`-generated log file rather than a fixed, predictable path.
- Corrected a stale step counter in `scripts/install.sh` that still read `[1/3]` after the `discovery-client` step was added.

### Changed

- `scripts/install.sh` ends with an explicit per-component health check for `nvme-cli` and `discovery-client` (`OK` / `ACTION REQUIRED`) instead of unconditionally reporting "Installation complete."

### Documentation

- README: installation currently requires internet access to fetch `discovery-client` from Lightbits' hosted package repository. Air-gapped installation is on the roadmap.

## [0.9.0] - 2026-07-19 - Beta

Beta pre-release.

### Added

- REST API failover: `lb_api_host` accepts a comma-separated list of cluster management nodes; the plugin tries each one (random start, stateless per call) so the storage keeps working if any single node is down, mirroring the failover behavior of Lightbits' own Cinder driver.
- `lb_api_host`, `lb_jwt`, and `lb_nvme_host` can now be updated in place with `pvesm set` instead of requiring a hand-edit of `/etc/pve/storage.cfg`.

### Changed

- Multipath NVMe-oF: `lb_nvme_host`'s comma-separated `host:port` data endpoints now seed Lightbits' [`discovery-client`](https://github.com/LightBitsLabs/discovery-client) daemon (installed by `scripts/install.sh`) instead of the plugin connecting to each one directly. `discovery-client` connects every data node on volume activation, and because it (not the plugin) owns the connections, it also keeps itself in sync as cluster nodes are added later, with no config change needed on Proxmox hosts. On a multi-node (ANA) cluster this still ensures the volume's optimized path is always present and node failures transparently fail over to another replica, as before. Validated end-to-end on a 3-node cluster including a live node reboot.

## [0.8.0] - 2026-07-16

First tagged pre-release.

### Added

- Initial release of the Lightbits Storage Plugin for Proxmox VE 9.x.
- Installs into the official `PVE::Storage::Custom` third-party namespace, auto-loaded by Proxmox without patching PVE's own files.
- Dynamic storage API version negotiation: `api()` reports the running host's `APIVER` (clamped to the validated maximum), so the plugin loads cleanly without the "older storage API" warning across Proxmox VE 9.x point releases. Implements `get_identity()` (storage API 14).
- Full VM disk lifecycle via the Lightbits REST API: create, attach, detach, delete.
- Volume resize (grow), online and offline, via `qm resize` / the Proxmox UI: the Lightbits volume is grown and an `nvme ns-rescan` makes the new capacity visible to the host deterministically.
- Volume snapshots and rollback via `qm snapshot` / `qm rollback` and the Proxmox UI, backed by Lightbits snapshots. Snapshots are point-in-time and project-scoped; online snapshots of a running guest are crash-consistent (filesystem-consistent when the guest runs `qemu-guest-agent`). Rollback uses the cluster's native server-side rollback — near-instant, with no host-side data copy, and preserving the volume's thin-provisioned allocation. A rollback that would shrink a volume grown after the snapshot was taken is refused, keeping the device and the VM config size consistent. Freeing a volume also deletes its snapshots on a best-effort basis (a snapshot that cannot be deleted is logged but does not block freeing the volume).
- NVMe-oF TCP transport for block-device access (`nvme-tcp`).
- Multipath NVMe-oF: `lb_nvme_host` accepts a comma-separated list of `host:port` data endpoints and the plugin connects to all of them on volume activation. On a multi-node (ANA) cluster this ensures the volume's optimized path is always present (a single connection can land on a non-optimized path and never surface the device), and node failures transparently fail over to another replica. Validated end-to-end on a 3-node cluster including a live node reboot.
- Storage capacity reporting in the Proxmox dashboard.
- Configurable replica count per storage via `lb_replica_count` (default 1); the requested count must be supported by the cluster (a single-node cluster requires 1).
- Per-VM ownership labels (`pveVmid`, `pveVmgenid`, `pveNode`) and node-aware filtering so that destroying a VM never deletes another hypervisor's volumes in a shared Lightbits project.
- Auto-fetched subsystem NQN from the cluster API, with explicit override available via `--lb_subsys_nqn`.
- Stable per-volume symlinks under `/dev/lightbits/<storeid>/<uuid>`.
- `install.sh` / `uninstall.sh` scripts for each Proxmox node.
- CI workflow: Perl syntax check, taint-mode check, unit tests via `prove`, and `shellcheck` on installer scripts.

### Changed

- `alloc_image` now fails fast with a clear error if a new volume reports a terminal `Failed` state or never becomes `Available`, instead of returning a volid for an unusable volume (which previously surfaced later as a confusing "Cannot determine NSID" error at attach time).
- NVMe device discovery (`_find_nvme_device`) now resolves the multipath **head** namespace device (`/dev/nvme<C>n<N>`) instead of building a name from a path controller. Under native NVMe multipath (the kernel default) a namespace also appears as a per-path `nvme<C>c<P>n<N>` device with no `/dev` node; the previous logic could return that path-derived name and fail to find the device when more than one path exists. Volume attach is now multipath-safe.
- `deactivate_volume` disconnects the NVMe subsystem only when no volume of **any** storage on the host still uses it — determined from local symlinks rather than the REST API. This prevents a second storage entry that shares the same cluster/subsystem from losing its live volumes (the disconnect is subsystem-wide and drops every path), and stops a transient API error from triggering a destructive disconnect.
- Bumped the validated storage API maximum from 14 to 15 (`libpve-storage-perl` 9.1.6's additive bump for `volume_resize`'s optional `snapname` parameter and `volume_snapshot_info`'s `virtual-size` field) — clears a spurious "older storage API" load warning on current PVE 9.2.x hosts. No plugin behavior change; both new fields are optional and unused by this plugin.
