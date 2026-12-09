# Operations — Selective Offline Ubuntu Upgrade Mirror

> **Historical selective-mirror reference, not the current DP 6.6.0
> Mirror Manager Menu 1–7 operator procedure.** This document describes
> the earlier `publish-selective` / `mirrorctl sync` code path. The
> currently supported R2-backed DP upgrade workflow is
> `sudo ubuntu-offline-mirror mirror-manager` with
> **Menu 1 → Menu 2 (only when needed) → Menu 3 → Menu 4 PASS → Menu 7**.
> Do **not** mix these legacy publishing instructions with a deployed
> Menu 1–7 Mirror Server. For actual DP execution use the
> [Field E2E Checklist](DP_FIELD_E2E_6_6_0.md).

This server builds a **discovery-exact selective offline upgrade mirror** for the DP LTS chain:

`Ubuntu 16.04 Xenial → 18.04 Bionic → 20.04 Focal → 22.04 Jammy → 24.04 Noble`

It is **not** a general full Ubuntu archive mirror.

## Scope

### Included

- Exact `.deb` payloads from `artifacts/upgrade-discovery` (4 hops)
- Hop-separated generated APT repositories (`Packages` / `Release` / `InRelease`)
- Local GPG signing (no unconditional `trusted=yes`)
- Release upgraders + local `meta-release-lts`
- `/ubuntu-security` nginx alias to the same selective tree
- Existing full mirror as **read-only seed** (hardlink/reflink/copy)

### Excluded

- Full `apt-mirror` Cartesian sync (`UNSUPPORTED_FULL_MIRROR_SYNC`)
- Official full by-hash materialization / Translation / DEP-11 / CNF / Contents
- Automatic deletion of the existing ~2.2TB seed mirror

## Install

```bash
cd ubuntu-mirror-automation
sudo ./install.sh --selective --no-menu --no-sync
```

Profile SSOT: `config/offline-upgrade-profile.json` (`offline-upgrade-selective`).

| Path | Purpose |
|------|---------|
| `/var/spool/apt-mirror/selective` | staging / published selective tree |
| `/var/spool/apt-mirror/mirror/...` | existing full seed (preserved) |
| `ubuntu-offline-mirror.sh` | plan / materialize / verify / publish / status |

## Selective workflow

Existing operator surface (`install.sh`, `mirrorctl`, systemd `apt-mirror.service`, nginx) runs the selective engine:

```bash
sudo ./install.sh                          # plan-selective + tooling
sudo mirrorctl sync start                  # materialize-selective (systemd)
sudo mirrorctl watch / status / logs
sudo ubuntu-offline-mirror.sh verify-selective   # staging / pre-publish only
sudo ubuntu-offline-mirror.sh publish-selective  # atomic publish + HTTP smoke + READY
sudo mirrorctl status
```

### Xenial→Bionic hop refresh (official single command)

After a suite-semantics fix (or when `xenial-to-bionic` was quarantined for
cross-release contamination), rebuild **only** the selective tree — never a full
apt-mirror sync:

```bash
sudo ./scripts/ubuntu-offline-mirror.sh refresh-hop-selective xenial-to-bionic
```

This runs, in order, under **one** global flock (`/run/ubuntu-offline-mirror.lock`):

1. `quarantine-hop-selective` (marks hop `QUARANTINED`, clears READY; other hops kept)
2. `plan-selective`
3. `materialize-selective` (reuses PASS staging when plan/discovery provenance matches;
   otherwise downloads missing files — never blindly wipes staging)
4. `verify-selective` (includes `SOURCE_SUITE_SEMANTICS` / `TARGET_SUITE_SEMANTICS`)
5. `publish-selective` (atomic publish; READY only on PASS)

Internal steps call `*_impl` functions in-process — they do **not** re-exec
`$0 verify-selective` / `$0 publish-selective` (that previously caused a
self-deadlock via a second `flock -n` on a new FD while the parent still held
the first). Concurrent standalone `verify-selective` / `publish-selective` from
another process still fail with `FAIL_SELECTIVE_MIRROR_LOCK_BUSY`.

If a prior run completed materialize (`validation_result=PASS` + matching
`plan_checksum` / `discovery_artifact_checksum`), refresh resumes with
`MATERIALIZE_REUSED=YES` / `REFRESH_RESUME_FROM=MATERIALIZED` and continues at
verify→publish without re-downloading. Provenance mismatch fails closed with
`FAIL_SELECTIVE_STAGING_PROVENANCE_MISMATCH` (staging is not auto-deleted).

Orchestration phase is recorded in
`selective/state/refresh-orchestration.json`
(`QUARANTINED` → `PLAN_READY` → `MATERIALIZED` → `VERIFIED` → `PUBLISHED` / `FAILED`).

Then rebuild the DP client against the new READY tree:

```bash
sudo ./scripts/ubuntu-offline-mirror.sh build-client-xenial-to-bionic \
  --mirror-base http://SERVER
```

### Repository suite semantics

Each hop keeps one URI (`/hops/<hop>/ubuntu`) so `do-release-upgrade` can rewrite
suite names in place. Indexes are **not** replicated across series:

| Path | Role |
|------|------|
| `dists/xenial*` | Source stabilization — Xenial packages only (may be empty Packages) |
| `dists/bionic*` | Target upgrade — discovery Bionic payloads |
| `pool/` | Shared `.deb` storage |

`verify-selective` fails closed on target versions appearing under source suites
(`FAIL_SOURCE_SUITE_TARGET_PACKAGE_CONTAMINATION`).

### Verification phases

| Step | Command | Target | Depends on nginx / `published/current`? | Writes READY? |
|------|---------|--------|----------------------------------------|---------------|
| 1 | `materialize-selective` | `selective/staging` | No | No |
| 2 | `verify-selective` | staging (pre-publish) | **No** | **No** |
| 3 | `publish-selective` | atomic switch + post-publish HTTP | Yes (concrete endpoints) | Yes, only if smoke PASS |

- `verify-selective` PASS means the staging tree is consistent; it is **not** yet published.
- Production nginx document root must be the canonical path
  `/var/spool/apt-mirror/selective/current` (symlink → `published` after publish).
- Legacy installs may still have `root /var/spool/apt-mirror/mirror;` — migrate with:
  `sudo ./scripts/ubuntu-offline-mirror.sh migrate-nginx-selective`
  (or `sudo mirrorctl nginx migrate`). Idempotent: timestamp backup → atomic replace →
  `nginx -t` → reload; restores backup on `-t` failure. Other nginx sites are untouched.
- `publish-selective` preflight checks effective nginx root, `nginx -t`, nginx active, and
  repository readability. Legacy/mismatched root fails immediately with
  `SELECTIVE_NGINX_EFFECTIVE_ROOT_MISMATCH` (no multi-endpoint HTTP probe).
- Post-publish smoke tests concrete `Release` / `InRelease` / `Packages(.gz)` / sample `.deb`
  URLs (and `/offline/meta-release-lts`). A 403/404 on `/` alone is **not** a failure.
- If post-publish HTTP fails, publish rolls back the previous `current` (or removes the failed publish) and does **not** write READY.
- `verify-selective` failure blocks `publish-selective`.

`sync` (full apt-mirror) is blocked under selective profile (`UNSUPPORTED_FULL_MIRROR_SYNC`).
nginx serves only `selective/current` → published tree (staging never exposed).

Cleanup of the seed full mirror is **never** automatic; see
`selective/state/cleanup-plan.json` after materialize.

## Legacy reference (pre-selective)

The following sections are retained for P0-2/P0-3/P0-4 operational detail
but READY/sync steps that require full apt-mirror/by-hash-3219 are obsolete.
Use plan-selective → materialize-selective → verify-selective → publish-selective.

## HTTP endpoints

```text
http://SERVER/ubuntu/
http://SERVER/ubuntu/dists/<suite>/InRelease
http://SERVER/ubuntu/dists/<suite>/Release
http://SERVER/hops/<hop>/ubuntu/dists/<suite>/Release
http://SERVER/offline/release-upgraders/<dist>/<dist>.tar.gz
http://SERVER/offline/meta-release-lts
http://SERVER/keys/ubuntu-mirror-selective.gpg
http://SERVER/client/                          # build-client artifacts (not part of READY tree)
http://SERVER/client/xenial-to-bionic/meta-release-lts
```

## Phase 1 — Ubuntu OS-Only Offline Upgrade

Phase 1 enables and validates **Ubuntu OS hops only** using the offline selective mirror:

`16.04 → 18.04 → 20.04 → 22.04 → 24.04`

**In scope:** root/OS identity, mirror GPG/suite semantics, disk/dpkg/APT health, critical OS package holds, `do-release-upgrade`, reboot, and post-boot OS validation.

**Out of scope (Phase 2):** DP product install/activation/registration, topology (AIO/DL-master/Worker), product containers/services, UI/data/topology compatibility.

- DP product install is **not** required. An uninstalled DP image (no `aella.role`, `installed=false`, no product containers) is a valid Phase 1 input.
- Product version/topology may be logged as diagnostics (`DP_*_GATE=SKIPPED_PHASE1_OS_ONLY`) but never hard-fail Phase 1.
- Phase 1 success = Ubuntu 24.04 boots with OS health PASS — not DP UI/service health.
- On **Jammy (22.04)** intermediate hops, DP runtime / `aella_cli` unavailability and the known kubelet Docker API 1.40 vs daemon 1.44 mismatch are **expected** and must **not** abort Phase 1. Do not repair kubelet/Docker/containerd/Kubernetes in Phase 1.
- After **Noble (24.04)** OS validation, create a **powered-off** VM snapshot before Phase 2. Phase 2 does **not** auto-start.

## Mirror environments (do not confuse)

Operators typically keep separate development and field-test Mirror Servers.
Neither role is deprecated. URLs below are RFC 5737 documentation examples only
— substitute the Mirror Server address discovered or configured at runtime.

| Role | Example URL | Purpose |
|------|-------------|---------|
| Development mirror | `http://192.0.2.10` | Development publication and retest |
| Field-test mirror | `http://198.51.100.10` | Field OS-upgrade / Phase 2 retest |

Reusable product code must not hardcode environment-specific addresses. Runtime
mirror configuration drives generated clients, launchers, manifests, Menu 7
commands, and readiness checks. Client generations, launcher SHA256 values,
signed manifests, and public fingerprints must never be mixed across Mirror
environments.

- Commands signed or generated on one Mirror are valid only for that Mirror.
- Field-test commands must be regenerated on the field-test Mirror via Menu 2 → 3 → 4 → 7.

See [architecture-phase2-source-bringup.md](architecture-phase2-source-bringup.md)
for Phase 2 source-version capture, staging progress, and bringup lifecycle.

### Phase 2 artifact staging (product bringup is separate)

**Support contract**

- Supported starting DP version: **6.2.0 or above** (auto-detected on the DP)
- DP Version / Phase 2 artifact version: **6.6.0** (bundle filenames remain versioned)
- Ubuntu OS is upgraded from 16.04 to 24.04; Phase 2 then installs DP 6.6.0
- Phase 2 bringup restores/upgrades the DP runtime to 6.6.0 after the OS upgrade
- Versions above 6.6.0 must not be downgraded
- A healthy host already on 6.6.0 on Ubuntu 24.04 normally needs no staging
- After Phase 1 OS-only upgrade (`COMPLETED_NOBLE`, product validation `NOT_RUN_PHASE1`), same-version staging (source already 6.6.0) is allowed only with explicit `--same-version-recovery` after a powered-off snapshot

**Client helpers (internal mirror `/client/`)**

```bash
# Canonical (Menu 7 default): same-version recovery after COMPLETED_NOBLE
sudo bash stage-dp-phase2.sh \
  --target-version 6.6.0 \
  --same-version-recovery \
  --mirror-url http://<internal-mirror>

# Read-only source version diagnosis (no download / mutation)
sudo bash stage-dp-phase2.sh --diagnose-source-version

# Compatibility wrapper (target fixed to 6.6.0; source auto-detected)
sudo bash stage-dp-phase2-6.6.0.sh \
  --same-version-recovery \
  --mirror-url http://<internal-mirror>
```

Staging never executes bringup. The original source DP version is captured during
the first OS hop when detection succeeds; later hops may lack `aella_cli` (expected
during OS-only Phase 1). Phase 2 recovers historical Phase 1 log evidence when
`source-product.env` is missing. Later `UNDETERMINED` log records do not erase
earlier complete PASS evidence. Failures emit source-specific diagnostics (not
generic `FAIL_UNKNOWN`). Staging prints progress about every 30 seconds.

`--source-dp-version` remains an optional operator fallback inside the stage
helper when auto-detection fails; Mirror Manager generated commands do not
include it. Prefer `--diagnose-source-version` before supplying an override.

**Bringup (after staging PASS)**

An Ubuntu 24.04 host can still have the complete Python 2 product generation
installed (for example, all seven `6.2.1ubuntu1` packages). Phase 1 may have
removed those packages during an OS hop; Phase 2 Only must also handle the
remaining old generation. `APT_DEPENDENCY_CHECK=DEFERRED_LEGACY_PY2` means only
the recognized old-product Python dependencies are pending vendor replacement.
The real package database remains unchanged during staging. A private status
copy and the real APT solver must prove every other current dependency healthy.
Partial/mixed product generations, unsupported dependency expressions, dirty
dpkg state, and unrelated APT failures remain blocking.

Before staging can publish a runnable controller for that transition, it checks
the trusted UVP meta package and all six nested target packages. A separate
private projection rejects external consumers pinned to old product versions
or the retired `aella-uvp` name; it does not claim the new Python dependencies
are already installed. The sealed vendor must expose the established shared
prerequisite call before UVP installation. That call arms an in-memory guard
without changing the vendor or bundle bytes. The guard requires all seven
target packages fully installed and a fresh, unfiltered dpkg/APT check after
UVP replacement, before system preparation or services. Lifecycle completion
checks the actual package state again after the vendor exits.

The Ubuntu prerequisite installer validates its complete planned transaction
before the first `dpkg -i`. It projects the selected packages into a private
copy of the current dpkg status and asks APT to check every retained dependency,
including installed packages that depend on those selected packages. All
install groups and files must be valid before execution, and the installed
status and planned files must still match the validated snapshot. The existing
selected-version policy remains in force; package presence alone does not prove
that an older version satisfies the vendor requirements. A failed transaction
check leaves package installation unstarted. Actual post-install checks remain
mandatory.

#### Recovery from the October 2026 OpenSSL prerequisite conflict

The affected run upgraded `libssl3t64` and `openssl` from
`3.0.13-0ubuntu3.6` to `3.0.13-0ubuntu3.15`, while installed `libssl-dev`
still required the old runtime exactly. Updating the helper prevents a new
partial transaction; it does not repair packages already changed by that run.
Do not restart bringup or resume DP services until the dependency conflict is
resolved.

For this exact state, the current prerequisite helper has an explicit operator
recovery entry point. It accepts only the verified Ubuntu amd64
`libssl-dev_3.0.13-0ubuntu3.15_amd64.deb`, checks the proposed replacement
against the DP's complete installed graph, and installs that single package
only when the operator selects `--repair-libssl-dev`. It performs no generic
APT repair, product removal or runtime downgrade. Normal staging and bringup
never invoke this recovery entry point automatically.

Obtain the current helper from the verified client generation. The exact
recovery package is served by the mirror preparation path from the
[fixed R2 companion object](https://downloads.xdr.ooo/dp-os-upgrade/prerequisites/noble/libssl-dev_3.0.13-0ubuntu3.15_amd64.deb).
Its immutable source is
[Ubuntu's 2026-09-19 snapshot](https://snapshot.ubuntu.com/ubuntu/20260919T000000Z/pool/main/o/openssl/libssl-dev_3.0.13-0ubuntu3.15_amd64.deb).
The R2 object must be published and verified before deploying this revision;
do not replace an existing object with different bytes. No OS Core or Phase 2
bundle regeneration is needed for this companion. Its SHA256 is
`cefc6371d90d953a4cbb35d72d871f057e4b961a3107186f67fe96a88040cdb8`.
This digest was checked through the Ubuntu archive key, signed snapshot
InRelease, Packages index and downloaded package; the helper also enforces it.
For an offline DP, transfer these verified files from the connected mirror or
management host without modifying the sealed Phase 2 artifacts.

```bash
# Read-only: validate the exact package and proposed dependency graph.
sudo bash ./dp-phase2-ubuntu-prerequisites.sh --check-libssl-dev ./libssl-dev_3.0.13-0ubuntu3.15_amd64.deb
# Explicit operator action: repeat validation and install only that package.
sudo bash ./dp-phase2-ubuntu-prerequisites.sh --repair-libssl-dev ./libssl-dev_3.0.13-0ubuntu3.15_amd64.deb
```

Recovery success concerns this prerequisite conflict only. The old product's
known Python 2 dependencies may still be explicitly deferred until vendor
replacement. After recovery, rerun the newly generated staging command, require
staging/readiness PASS, and run the separate bringup command. Full upgrade
completion still requires the normal product and cluster checks.

#### Phase 2 Only: missing Noble indexes during initial preparation

`PHASE2_ONLY` does not download or materialize the OS Core selective mirror.
On a fresh mirror, the Noble index under
`selective/hops/jammy-to-noble/ubuntu/dists/` may therefore be absent.
The prerequisite builder uses a private staging directory and its existing
authoritative Noble index/verified-DEB acquisition path in that case; the
original ACPS common archive and the published Phase 2 vendor bundle are
unchanged. Acquired DEBs must match index SHA256 and size before the separate
prerequisite archive can be published. This requires Ubuntu repository reachability
from the **mirror server** unless a local authoritative source/cache is supplied;
a dark-site **DP** never fetches packages from Ubuntu during staging.

`FULL` preparation still requires the selective Noble index from the verified
OS Core and fails closed with `noble_index_missing` if it is absent.
A non-existent explicit `PHASE2_PREREQ_INDEX_ROOT` also fails closed; no
untrusted default override is silently accepted. Failed prerequisites do not
publish an incomplete generation or invalidate a previously verified vendor
bundle. After updating the mirror's installed code, repeat Menu 2 and then
Menu 3 → Menu 4 (PASS) → Menu 7; let the verified existing large bundle be
reused when eligible, and never bypass missing dependency checks.

#### Completing the sealed 6.6.0 SSL companion transaction

On Ubuntu 24.04 DPs with 6.2.1 Python 2 products, Phase 2 Only may start
with `libssl3t64 3.0.13-0ubuntu3.6` and `libssl-dev` of the same version.
A prerequisite artifact containing only the newer `libssl3t64 .15` correctly
fails the pre-mutation projected dependency graph: installing it would break
the existing `libssl-dev` exact-version dependency.

The prerequisite builder now includes the **exact matching** `libssl-dev`
companion when it selects `libssl3t64`. The observed `.15` companion has
a pinned SHA256 from the verified Ubuntu 2026-09-19 signed snapshot; the
builder validates the actual DEB before publishing. The DP transaction
**upgrades that companion only when it was already installed**. A DP with
no `libssl-dev` retains that absence. Unrelated dependency errors, invalid
package controls, newer installed versions, or incomplete dpkg state still
block the transaction before its first package modification.

An existing sealed 6.6.0 release whose verified prerequisite manifest
contains `libssl3t64 .15` but omits `libssl-dev` is eligible for exactly one
prerequisite-only refresh in Menu 2. The refresh preserves the validated
29.9-GB vendor bundle, rebuilds only the extra prerequisite archive,
atomically publishes it and binds the new prerequisite identity to the release.
Any other sealed artifact remains immutable; seal or checksum corruption
still fails closed.

**Operator flow:** after the new code is installed on the mirror, run
**Menu 2 → 3 → 4 (PASS) → 7** to obtain new STEP 4/5 commands. The existing
large bundle is reused; do not execute an old hash-pinned client command.
On a DP whose SSL runtime is still `.6`, do not run the `--repair-libssl-dev`
entrypoint (that separate recovery is only for the already-partial `.15`
runtime state). Re-stage with the newly generated STEP 4 and proceed to
bringup only after staging/readiness PASS. **No DP changes happen when
committing or publishing source code.**

#### Installing updated helpers

To deploy this helper-only correction, update the mirror checkout and run
`sudo ./install.sh` while DP downloads are inactive, then Menu 3 → 4 → 7.
For an unchanged, valid Phase 2 Only preparation, Menu 2 is unnecessary and
the sealed bundle is reused. Copy the new Menu 7 STEP 4 command; a previously
copied wrapper still pins the earlier helper generation. Confirm the DP pause
completed (`show status` reports `System paused.`) and the planned checkpoint
exists before staging/bringup. Do not manually purge old Aella packages or run
generic `apt --fix-broken install` to get past this transition gate.

```bash
# Default: detached worker + foreground read-only monitor (survives SSH disconnect)
sudo bash /home/aella/bringup_py3_dp_after_os_upgrade.sh \
  --version 6.6.0 --skip-download

# Return after handoff only
sudo bash /home/aella/bringup_py3_dp_after_os_upgrade.sh \
  --version 6.6.0 --skip-download --detach

# Read-only
sudo bash /home/aella/bringup_py3_dp_after_os_upgrade.sh --status
sudo bash /home/aella/bringup_py3_dp_after_os_upgrade.sh --diagnose
```

Ctrl+C stops the monitor only; the worker continues. Instructional log text
containing `Bringup complete:` is not completion evidence. Do not check
`aella_cli` until `BRINGUP_RESULT=PASS`. Absence of `aella_cli` after verified
completion is a postcondition failure. `resume` is manual and conditional after
`show status`. Duplicate bringup while a worker is running attaches to the
existing run. After bringup PASS, use `--validate-cluster` (bounded
non-interactive `show status` + `quit`) before recording cluster validation;
do not treat pod "at least N expected" as a hard gate. Jumbo MTU on DP NICs is
informational only (`PHASE2_MTU_HARD_FAIL=NO`).

See [architecture-phase2-source-bringup.md](architecture-phase2-source-bringup.md).

Staging never executes `bringup_py3_dp_after_os_upgrade.sh`. DNS/NTP and clock-reference problems produce warnings rather than blocking OS completion or Phase 2. Restore customer DNS and accurate synchronized time for supported DP operation; actual APT, integrity, staging and vendor bringup failures remain blocking.

`--source-dp-version` remains an optional operator fallback inside the stage
helper when auto-detection fails; Mirror Manager generated commands do not
include it.

**Mirror Server production workflow**

Use the installed Mirror Manager as the only production control plane:

```bash
sudo ubuntu-offline-mirror mirror-manager
```

Then use the GUI workflow in order:

1. Configuration
2. Download and Prepare Upgrade Files
3. Enable HTTP Distribution
4. Verify Upgrade Readiness
7. Show DP Client Upgrade Commands

Do **not** run the old `apply-dp-phase2-production.sh`, `deploy-dp-phase2-helpers-only.sh`, `update-dp-phase2-release-env-atomic.sh`, or direct `download-dp-phase2.sh ... sync` paths in production. They describe the retired `current/` publication model and are hard-disabled outside explicit hermetic regression tests.

For an AMI/site move where only the Mirror Server IP/HTTP endpoint changes and the sealed release is still valid, do not rerun Menu 2. Run Menu 3 → 4 → 7; the heavy OS Core and Phase 2 generations remain unchanged.

### Xenial → Bionic hop client (`UPGRADE_MODE=OS_ONLY_PHASE1`)

> Developer/compatibility reference only. Field operators must use Menu 7 commands from the authoritative Mirror Manager generation. Do not manually rebuild or deploy hop clients on a production Mirror Server.

```bash
# Development/test only: render a pinned single-file client script
sudo ./scripts/ubuntu-offline-mirror.sh build-client-xenial-to-bionic \
  --mirror-base http://192.0.2.10

# Deploy path for nginx /client/ (does not alter selective READY fingerprint)
# /var/spool/apt-mirror/client/
# Reload nginx after template migrate if /client/ is new:
sudo ./scripts/ubuntu-offline-mirror.sh migrate-nginx-selective
```

Deliverable: `artifacts/client/dp-offline-upgrade-xenial-to-bionic.sh`

- Default mode: `OS_ONLY_PHASE1` (`--mode os-only`)
- Execution path: `run_os_preflight` → confirm → `run_os_upgrade` → post-boot `os_validation_result`
  (`run_product_preflight` / `run_product_post_upgrade` are not called)
- Confirmation phrase: `UPGRADE-XENIAL-TO-BIONIC`
- State root: `/opt/aelladata/os-upgrade/offline/`
- Log: `/var/log/aella/offline_os_upgrade.log`
- Units: `stellar-offline-os-upgrade.service`, `stellar-offline-os-upgrade-postboot.service`
- Stops after `COMPLETED_BIONIC` — does **not** auto-start 18.04→20.04
- Product diagnostics (optional INFO only; never invent AIO / never create `aella.role`):
  1. Shared `aella_cli` probe when present
  2. Authoritative keys in `/opt/aelladata/release-image.yml` for version logging
  3. Explicit vendor role files for topology logging
  4. Topology undetermined / Worker / DL-master / missing version → continue Phase 1
  5. Critical **OS** package holds are planned for automatic unhold after confirmation (not hard-fail); product-only holds remain ignored in Phase 1. Successful release upgrades do **not** auto-restore critical OS holds (deferred to Phase 2).

### Bionic → Focal hop client (`UPGRADE_MODE=OS_ONLY_PHASE1`)

See [operations-bionic-to-focal.md](operations-bionic-to-focal.md) for protocol details. The commands below are development/test references; production field execution comes from Menu 7.

```bash
sudo ./scripts/ubuntu-offline-mirror.sh build-client-bionic-to-focal \
  --mirror-base http://192.0.2.10
sudo ./scripts/deploy-client-bionic-to-focal-atomic.sh
```

- Deliverable: `artifacts/client/dp-offline-upgrade-bionic-to-focal.sh`
- Confirmation: `UPGRADE-BIONIC-TO-FOCAL`
- Terminal state: `COMPLETED_FOCAL` — does **not** auto-start 20.04→22.04
- Repository: `http://192.0.2.10/hops/bionic-to-focal/ubuntu`
- Integration tests must use a **clean** Bionic VM (never the Xenial→Bionic success evidence VM)

## Supplemental durable-state backup and restore probe

**Authoritative recovery remains a full, pre-upgrade hypervisor snapshot and change-control procedure.** A project-native archive is only a supplemental backup of DP OS-upgrade state, never a bootable image, DP application backup, or replacement for snapshots.

- **Non-reproducible control state:** `/opt/aelladata/os-upgrade/` (including offline hop state, confirmation/transition evidence, recovery backups, and local upgrade metadata) is captured by `scripts/engineering-state-backup.sh`. Save the archive on operator-controlled **external** storage, not inside the source tree. The backup is created mode 0600, is never overwritten, and is checked for archive integrity.
- **Mirror control metadata:** `/var/lib/ubuntu-mirror-automation/runs` and `/var/lib/ubuntu-mirror/` carry local manager/run markers, separately from package payloads. They are **not** in the default DP-state archive. Where this local state must be retained, archive the relevant root explicitly with `ENGINEERING_STATE_ROOT` or use the mirror host snapshot; preserve customer-specific configuration under the host backup/change-control procedure.
- **Reproducible material:** mirror package caches under `/var/spool/apt-mirror`, downloaded Ubuntu artifacts and generated client bundles can be reacquired or regenerated through normal signed mirror preparation/publication; this supplemental DP-state archive is not a bulk mirror or application-data backup. DP identity, databases and product data require the separate snapshot/product recovery contract.

Example from a reviewed repository checkout on an authorized DP host with external storage mounted (the Phase 1 client does **not** deploy these helper scripts):

```bash
sudo bash scripts/engineering-state-backup.sh backup /external-backup/dp-os-state.tgz
sudo bash scripts/engineering-state-backup.sh verify /external-backup/dp-os-state.tgz
```

`verify` checks the compressed archive and performs a bounded **non-destructive representative restore**: one regular archived file of up to 4 MiB is read and copied to an unnamed temporary file, then re-read and hash-compared. It emits `ENGINEERING_STATE_RESTORE_PROBE=PASS` only after the content check. No live DP file is replaced. This proves **one sample can be extracted**, not a complete operational rollback; never infer full restore readiness from this probe alone.

## Failure recovery

| Symptom | Action |
|---------|--------|
| Download/Prepare blocked by root filesystem policy | Use the intended mirror volume rooted at `/var/spool/apt-mirror`; do not bypass path-safety guards casually |
| Download/Prepare fails: free space | Expand the data volume or clean only confirmed stale test/cache artifacts; do **not** delete live mirror generations blindly |
| GPG / upgrader verification failure | Treat as integrity failure; inspect the Mirror Manager log and pinned keyring evidence, then rerun Menu 2 after the cause is fixed |
| Selective `READY` missing or invalid | Rerun Menu 2. Do not hand-create `READY` or invoke legacy selective publishers |
| nginx/HTTP 404 after publication | Run Menu 3 again. It regenerates/validates the current publication and performs local + advertised smoke checks |
| HTTP previously worked but nginx is now down | Run Menu 3, then Menu 4. CLI `verify-readiness` also executes the same live HTTP gate |
| Readiness stale after Mirror IP/endpoint change | Keep the sealed heavy generation; run Menu 3 → 4 → 7. Do not rerun Menu 2 for endpoint-only changes |
| Publication lock busy | Wait for the current Mirror Manager operation to finish; inspect the shared publication lock metadata rather than deleting the lock file blindly |

Do **not** automatically format disks, wipe the mirror, or run host `apt upgrade` as part of recovery.

## Git backup staging

Use this only to **stage and audit** a Git backup candidate. It does **not** commit or push.

### Warnings

- Do **not** paste multi-line `set -e` / `exit N` audit blocks into an interactive SSH shell.
  A failing `exit` in the current shell terminates the SSH session.
- Do **not** `source` (or `.`) the helper script into your login shell.
- Always run it as a **child** bash process:

```bash
bash scripts/prepare-backup-staging.sh --audit-only
bash scripts/prepare-backup-staging.sh --stage
```

### Modes

| Mode | Effect |
|------|--------|
| `--audit-only` | Read-only inspection. Does not change git index, `.gitignore`, or the worktree. |
| `--stage` | Stages approved paths, ensures exclude rules in `.gitignore`, then audits. On audit failure, restores the pre-run index (and any `.gitignore` edits from this run). Never commits or pushes. |

Private signing material such as `config/client-signing/offline-client-manifest.private.gpg` is never staged. Nested `ubuntu-mirror-automation/` and discovery/recovery/log artifacts are excluded.

Staged blobs are scanned for **complete** PEM/PGP private-key blocks (exact
`BEGIN`/`END` lines plus base64 payload). Bare marker substrings in docs, tests,
or detector source are not treated as secrets. There is no path allowlist.

Production client scripts are cross-checked per hop: top-level script, `.sha256`
sidecar, hop-directory copy, signed `client-manifest.json` (script hash field
when present in the schema), detached signature, and helper pins. Mismatches
print `ARTIFACT_HOP` / `EXPECTED_SHA256` / `ACTUAL_SHA256` and related fields.
Helper pins are updated only when artifacts are consistent and the pin is stale.

## Related commands

```bash
sudo mirrorctl status
sudo mirrorctl validate
sudo ./validate.sh
```
