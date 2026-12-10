#!/usr/bin/env bash
# Stage DP Phase 2 artifacts from the internal Ubuntu mirror onto a DP host.
# Downloads + places files only. NEVER runs bringup or mutates cluster services.
#
# Version model (do not conflate):
#   MIN_SUPPORTED_SOURCE_DP_VERSION  — policy floor (6.2.0)
#   SOURCE_DP_VERSION                — detected/supplied product version on the DP
#   TARGET_DP_VERSION                — selected Phase 2 artifact bundle version
set -euo pipefail
set +x

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Peek --mirror-url before helper sourcing so a complete published unit that is
# missing one helper can fetch that helper and verify it against the trusted
# generation manifest. A sidecar-only / bash -n fetch is never sufficient.
_STAGE_EARLY_MIRROR=""
_stage_early_args=("$@")
# Optional download-only proxy; never export to the environment.
DP_DOWNLOAD_CURL_OPTS=()
_STAGE_PROXY_SEEN=0
for ((_stage_i = 0; _stage_i < ${#_stage_early_args[@]}; _stage_i++)); do
  if [[ "${_stage_early_args[_stage_i]}" == "--download-proxy" ]]; then
    _stage_proxy="${_stage_early_args[_stage_i + 1]:-}"
    if [[ "$_STAGE_PROXY_SEEN" == 1 || ! "$_stage_proxy" =~ ^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\]):[0-9]{1,5}/?$ ]]; then
      printf 'ERROR: invalid or repeated --download-proxy (expected http[s]://host:port)\n' >&2
      exit 2
    fi
    DP_DOWNLOAD_CURL_OPTS=(--proxy "$_stage_proxy" --noproxy "")
    _STAGE_PROXY_SEEN=1
    ((_stage_i += 1))
  fi
done
unset _stage_proxy
for ((_stage_i = 0; _stage_i < ${#_stage_early_args[@]}; _stage_i++)); do
  if [[ "${_stage_early_args[_stage_i]}" == "--mirror-url" ]]; then
    _STAGE_EARLY_MIRROR="${_stage_early_args[_stage_i + 1]:-}"
    break
  fi
done
_STAGE_EARLY_MIRROR="${_STAGE_EARLY_MIRROR%/}"

PHASE2_HELPER_GENERATION_MANIFEST_NAME="phase2-helper-generation.manifest"
PHASE2_HELPER_GENERATION_FILES=(
  stage-dp-phase2.sh
  bringup_py3_dp_lifecycle.sh
  lib/dp-offline-source-product-version.sh
  lib/dp-phase2-operation-progress.sh
  lib/dp-phase2-bringup-lifecycle.sh
  lib/dp-phase2-ubuntu-prerequisites.sh
  lib/dp-phase2-time-readiness.sh
  lib/dp-phase2-staging-contract.sh
  lib/dp-phase2-post-bringup-migration.sh
  lib/dp-phase2-cluster-validation.sh
)

_stage_generation_manifest_hash_for() {
  local man="$1" rel="$2"
  awk -v p="$rel" '$2 == p {print $1; exit}' "$man" 2>/dev/null || true
}

_stage_fetch_helper_verified() {
  local dest="$1"
  local rel="$2"
  local man="${SCRIPT_DIR}/${PHASE2_HELPER_GENERATION_MANIFEST_NAME}"
  local expected tmp url actual
  [[ -f "$man" ]] || return 1
  expected="$(_stage_generation_manifest_hash_for "$man" "$rel")"
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
  [[ -n "$_STAGE_EARLY_MIRROR" ]] || return 1
  mkdir -p "$(dirname "$dest")"
  tmp="$(mktemp "$(dirname "$dest")/.stage-helper.XXXXXX")"
  url="${_STAGE_EARLY_MIRROR}/client/${rel}"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 30 --retry 3 --retry-delay 2 -o "$tmp" "$url"; then
    rm -f "$tmp"
    printf 'ERROR: PHASE2_HELPER_GENERATION=FAIL reason=download_failed path=%s\n' "$rel" >&2
    return 1
  fi
  actual="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "${actual,,}" != "${expected,,}" ]]; then
    rm -f "$tmp"
    printf 'ERROR: PHASE2_HELPER_GENERATION=FAIL reason=hash_mismatch path=%s\n' "$rel" >&2
    return 1
  fi
  chmod 0755 "$tmp"
  mv -f "$tmp" "$dest"
  return 0
}

_stage_verify_generation_unit() {
  local man="${SCRIPT_DIR}/${PHASE2_HELPER_GENERATION_MANIFEST_NAME}"
  local rel dest expected listed
  if [[ ! -s "$man" ]]; then
    printf 'ERROR: PHASE2_HELPER_GENERATION=FAIL reason=manifest_missing\n' >&2
    printf 'ERROR: this Phase 2 client unit is incomplete; copy the current Menu 7 Phase 2 command\n' >&2
    return 1
  fi
  for rel in "${PHASE2_HELPER_GENERATION_FILES[@]}"; do
    dest="${SCRIPT_DIR}/${rel}"
    expected="$(_stage_generation_manifest_hash_for "$man" "$rel")"
    if [[ ! "$expected" =~ ^[0-9a-fA-F]{64}$ ]]; then
      printf 'ERROR: PHASE2_HELPER_GENERATION=FAIL reason=required_file_unlisted path=%s\n' "$rel" >&2
      return 1
    fi
    if [[ ! -s "$dest" ]]; then
      if ! _stage_fetch_helper_verified "$dest" "$rel"; then
        printf 'ERROR: PHASE2_HELPER_GENERATION=FAIL reason=helper_missing path=%s\n' "$rel" >&2
        return 1
      fi
    fi
  done
  if ! (cd "$SCRIPT_DIR" && sha256sum -c "$PHASE2_HELPER_GENERATION_MANIFEST_NAME" >/dev/null); then
    printf 'ERROR: PHASE2_HELPER_GENERATION=FAIL reason=hash_mismatch\n' >&2
    return 1
  fi
  printf 'PHASE2_HELPER_GENERATION=PASS\n'
  return 0
}

_STAGE_LIB_DIR="${SCRIPT_DIR}/lib"
mkdir -p "${_STAGE_LIB_DIR}"
_stage_verify_generation_unit || exit 1
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-offline-source-product-version.sh"
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-phase2-operation-progress.sh"
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-phase2-post-bringup-migration.sh"
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-phase2-bringup-lifecycle.sh"
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh"

readonly MIN_SUPPORTED_SOURCE_DP_VERSION="6.2.0"
# No built-in mirror address: the address is site-specific and a stale default
# silently points the DP at the wrong (or no) mirror. --mirror-url is required.
DEFAULT_MIRROR_URL=""
MIRROR_URL="$DEFAULT_MIRROR_URL"
ARTIFACT_DIR="/opt/aelladata/aelladeb_py3"
BRINGUP_DIR="/home/aella"
BRINGUP_SCRIPT="${BRINGUP_DIR}/bringup_py3_dp_after_os_upgrade.sh"
SOURCE_PRODUCT_ENV="/opt/aelladata/os-upgrade/offline/source-product.env"
MIN_AELLADATA_GIB=70
MIN_ROOT_GIB=20

TARGET_DP_VERSION=""
PHASE2_ARTIFACT_VERSION=""
EXPECTED_BUNDLE_SHA256=""
EXPECTED_PREREQ_IDENTITY_SHA256=""
PHASE2_HELPER_GENERATION_SHA256=""
SOURCE_DP_VERSION=""
SOURCE_DP_VERSION_RAW=""
SOURCE_DP_VERSION_ORIGIN=""
SOURCE_DP_VERSION_CHECK=""
TARGET_VERSION_COMPATIBILITY=""
OPERATOR_SOURCE_DP_VERSION=""
SAME_VERSION_RECOVERY=0
KEEP_CACHE=0
DIAGNOSE_SOURCE_VERSION=0
PHASE2_STAGE_PHASE=""
BUNDLE_DOWNLOAD_ATTEMPTED="NO"
ARTIFACT_MUTATION_ATTEMPTED="NO"
BRINGUP_INSTALL_ATTEMPTED="NO"
BRINGUP_HOLD=""
LIFECYCLE_WRAPPER_SRC="${SCRIPT_DIR}/bringup_py3_dp_lifecycle.sh"
VENDOR_BRINGUP_INSTALLED="${BRINGUP_DIR}/bringup_py3_dp_after_os_upgrade.vendor.sh"

AELLA_UID=""
AELLA_PRIMARY_GID=""
AELLA_PRIMARY_GROUP=""
AELLA_OWNERSHIP_CHECK=""

ARTIFACT_CACHE_RESULT=""
ARTIFACT_CHECKSUM_RESULT=""
PHASE2_STAGE_RESULT=""
ARTIFACT_STAGING_RESULT=""
BRINGUP_READINESS_RESULT=""
PHASE2_REQUIRED_FREE_BYTES=""
PHASE2_AVAILABLE_FREE_BYTES=""
PHASE2_ESTIMATED_PEAK_BYTES=""
PHASE2_DISK_PREFLIGHT=""
POST_BRINGUP_MIGRATION=""
REQUIRED_POST_BRINGUP_ACTION=""
NTP_BRINGUP_READINESS="NOT_CHECKED"
TIME_READINESS="NOT_CHECKED"
CLOCK_SKEW_SECONDS=""
MAX_CLOCK_SKEW_SECONDS=""
NTP_SOURCE_CLASS="UNKNOWN"
NTP_SELECTED_PEER=""
INTERNAL_NTP_REQUIREMENT=""
BRINGUP_READY="NO"
BRINGUP_EXECUTED="NO"
BRINGUP_VENDOR_COMPAT=""
LEGACY_PRODUCT_REPLACEMENT_REQUIRED="NO"

RUN_ID=""
STAGE_ROOT=""
NEW_ART=""
ARTIFACT_BACKUP=""
ARTIFACT_PROMOTED=0
ARTIFACT_COMMITTED=0
CACHE_DIR=""
LOCK_FD=""
LOCK_HELD=0
REQUIRED_BUNDLE_FILES=()
ARTIFACT_FILES=()

usage() {
  cat <<EOF
Usage: sudo bash ${SCRIPT_NAME} --target-version X.Y.Z [options]

Stages DP Phase 2 artifact files from the internal mirror.
Does NOT execute bringup_py3_dp_after_os_upgrade.sh.

Required:
  --target-version VER     Phase 2 artifact / bundle target version
  --mirror-url URL         Internal mirror base (e.g. http://192.0.2.10)
  --expected-bundle-sha256 HEX  Pre-trusted dp_bundle SHA256 from bootstrap chain
  --expected-prereq-identity-sha256 HEX
                               Pre-trusted Phase 2 prerequisite identity SHA256

Options:
  --download-proxy URL     Optional HTTP(S) proxy for file downloads only
  --source-dp-version VER  Explicit source DP product version (operator override)
  --same-version-recovery  Allow source==target when Post-Phase1 Noble recovery applies
  --keep-cache             Keep verified bundle cache after successful staging
  --diagnose-source-version  Read-only source version diagnosis (no download/mutation)
  -h, --help               Show this help

Source version resolution priority:
  1) ${SOURCE_PRODUCT_ENV}
  2) immutable capture evidence (same path)
  3) structured Phase 1 log evidence (Post-Phase1 Noble recovery)
  4) authoritative keys in /opt/aelladata/release-image.yml
  5) --source-dp-version (origin=operator-argument)
  6) fail closed with source-specific diagnostics (no FAIL_UNKNOWN)
EOF
}

log() { printf '%s\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  PHASE2_STAGE_RESULT="${PHASE2_STAGE_RESULT:-FAIL}"
  exit 1
}

recover_interrupted_artifact_transaction() {
  local parent base contract result failed backup
  local backups=()
  parent="$(dirname "$ARTIFACT_DIR")"
  base="$(basename "$ARTIFACT_DIR")"
  [[ -d "$parent" ]] || return 0
  mapfile -t backups < <(find "$parent" -maxdepth 1 -mindepth 1 -type d -name "${base}.bak.*" -print | sort)
  [[ "${#backups[@]}" -gt 0 ]] || return 0
  if [[ "${#backups[@]}" -ne 1 ]]; then
    log "ARTIFACT_CRASH_RECOVERY=FAIL reason=ambiguous_backups count=${#backups[@]}"
    printf '%s\n' "${backups[@]}" >&2
    return 1
  fi
  backup="${backups[0]}"
  contract="$(dp_phase2_staging_contract_env_path 2>/dev/null || true)"
  result=""
  if [[ -n "$contract" && -f "$contract" ]]; then
    result="$(dp_phase2_staging_contract_read_value "$contract" PHASE2_STAGE_RESULT 2>/dev/null || true)"
  fi
  if [[ "$result" == "PASS" ]] \
    && dp_phase2_bringup_staging_gate "${TARGET_DP_VERSION:-}" >/dev/null 2>&1; then
    rm -rf "$backup" || {
      log "ARTIFACT_CRASH_RECOVERY=FAIL reason=stale_backup_cleanup path=${backup}"
      return 1
    }
    log "ARTIFACT_CRASH_RECOVERY=PASS action=remove_committed_stale_backup"
    return 0
  fi

  failed="${ARTIFACT_DIR}.failed.recovery.${RUN_ID:-$$}.$$"
  rm -rf "$failed" 2>/dev/null || true
  if [[ -e "$ARTIFACT_DIR" ]]; then
    mv -f "$ARTIFACT_DIR" "$failed" || {
      log "ARTIFACT_CRASH_RECOVERY=FAIL reason=move_uncommitted_live_aside"
      return 1
    }
  fi
  if mv -f "$backup" "$ARTIFACT_DIR"; then
    rm -rf "$failed" 2>/dev/null || true
    log "ARTIFACT_CRASH_RECOVERY=PASS action=restore_previous"
    return 0
  fi
  if [[ -e "$failed" && ! -e "$ARTIFACT_DIR" ]]; then
    mv -f "$failed" "$ARTIFACT_DIR" 2>/dev/null || true
  fi
  log "ARTIFACT_CRASH_RECOVERY=FAIL reason=restore_previous_failed backup=${backup}"
  return 1
}
rollback_promoted_artifact_tree() {
  local failed=""
  [[ "${ARTIFACT_PROMOTED:-0}" == "1" && "${ARTIFACT_COMMITTED:-0}" != "1" ]] || return 0

  if [[ -n "${ARTIFACT_BACKUP:-}" && -d "$ARTIFACT_BACKUP" ]]; then
    case "$ARTIFACT_BACKUP" in
      "$ARTIFACT_DIR".bak.*) ;;
      *)
        log "ARTIFACT_ROLLBACK=FAIL reason=unexpected_backup_path path=${ARTIFACT_BACKUP}"
        return 1
        ;;
    esac
    failed="${ARTIFACT_DIR}.failed.${RUN_ID:-$$}.$$"
    rm -rf "$failed" 2>/dev/null || true
    if [[ -e "$ARTIFACT_DIR" ]]; then
      mv -f "$ARTIFACT_DIR" "$failed" || {
        log "ARTIFACT_ROLLBACK=FAIL reason=move_failed_live_aside"
        return 1
      }
    fi
    if mv -f "$ARTIFACT_BACKUP" "$ARTIFACT_DIR"; then
      rm -rf "$failed" 2>/dev/null || true
      log "ARTIFACT_ROLLBACK=PASS previous_restored=YES"
      ARTIFACT_BACKUP=""
      ARTIFACT_PROMOTED=0
      return 0
    fi
    if [[ -e "$failed" && ! -e "$ARTIFACT_DIR" ]]; then
      mv -f "$failed" "$ARTIFACT_DIR" 2>/dev/null || true
    fi
    log "ARTIFACT_ROLLBACK=FAIL reason=restore_previous_failed backup=${ARTIFACT_BACKUP}"
    return 1
  fi

  # First publication had no previous artifact tree. A failed staging run must
  # not leave its promoted-but-uncommitted tree as consumable state.
  if [[ -e "$ARTIFACT_DIR" ]]; then
    rm -rf "$ARTIFACT_DIR" || {
      log "ARTIFACT_ROLLBACK=FAIL reason=remove_uncommitted_first_publish"
      return 1
    }
  fi
  log "ARTIFACT_ROLLBACK=PASS previous_restored=NO live_removed=YES"
  ARTIFACT_PROMOTED=0
  return 0
}

commit_promoted_artifact_tree() {
  local previous="${ARTIFACT_BACKUP:-}"
  # The authoritative staging PASS is durable when this is called. From this
  # point the new artifact tree is committed; cleanup must never roll it back.
  ARTIFACT_COMMITTED=1
  ARTIFACT_BACKUP=""
  if [[ -n "$previous" && -e "$previous" ]]; then
    case "$previous" in
      "$ARTIFACT_DIR".bak.*) ;;
      *)
        log "ARTIFACT_BACKUP_CLEANUP=WARN reason=unexpected_path path=${previous}"
        log "ARTIFACT_COMMIT=PASS previous_cleanup=DEFERRED"
        return 0
        ;;
    esac
    if ! rm -rf "$previous"; then
      log "ARTIFACT_BACKUP_CLEANUP=WARN reason=remove_failed path=${previous}"
      log "ARTIFACT_COMMIT=PASS previous_cleanup=DEFERRED"
      return 0
    fi
  fi
  log "ARTIFACT_COMMIT=PASS previous_cleanup=PASS"
  return 0
}

cleanup() {
  local rc=$?
  local rollback_rc=0
  if [[ "${ARTIFACT_PROMOTED:-0}" == "1" && "${ARTIFACT_COMMITTED:-0}" != "1" ]]; then
    rollback_promoted_artifact_tree || rollback_rc=$?
  fi
  if [[ "$LOCK_HELD" -eq 1 && -n "$LOCK_FD" ]]; then
    flock -u "$LOCK_FD" 2>/dev/null || true
    eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
    LOCK_HELD=0
  fi
  if [[ -n "$STAGE_ROOT" && -d "$STAGE_ROOT" ]]; then
    rm -rf "$STAGE_ROOT" 2>/dev/null || true
    STAGE_ROOT=""
  fi
  if [[ -n "$NEW_ART" && -d "$NEW_ART" ]]; then
    rm -rf "$NEW_ART" 2>/dev/null || true
    NEW_ART=""
  fi
  if [[ -n "$BRINGUP_HOLD" && -d "$BRINGUP_HOLD" ]]; then
    rm -rf "$BRINGUP_HOLD" 2>/dev/null || true
    BRINGUP_HOLD=""
  fi
  if [[ "$rollback_rc" -ne 0 && "$rc" -eq 0 ]]; then
    rc="$rollback_rc"
  fi
  return "$rc"
}
if [[ "${DP_PHASE2_STAGE_LIB_ONLY:-0}" != "1" ]]; then
  trap cleanup EXIT
fi

normalize_dp_version() {
  local raw="${1-}"
  local base
  if [[ -z "$raw" || "$raw" == "null" || "$raw" == "unknown" || "$raw" == "UNKNOWN" ]]; then
    return 1
  fi
  raw="$(printf '%s' "$raw" | sed -E 's/^[^0-9]*//')"
  if [[ "$raw" =~ ^([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    base="${BASH_REMATCH[1]}"
  elif [[ "$raw" =~ ^([0-9]+\.[0-9]+)([.-]|$) ]]; then
    base="${BASH_REMATCH[1]}.0"
  else
    return 1
  fi
  printf '%s' "$base"
  return 0
}

compare_dp_versions() {
  # Prints: lt | eq | gt | unknown. Uses dpkg when available.
  local a="${1-}" b="${2-}"
  if [[ -z "$a" || -z "$b" ]]; then
    printf 'unknown'
    return 1
  fi
  if ! [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$b" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf 'unknown'
    return 1
  fi
  if command -v dpkg >/dev/null 2>&1; then
    if dpkg --compare-versions "$a" eq "$b"; then printf 'eq'; return 0; fi
    if dpkg --compare-versions "$a" lt "$b"; then printf 'lt'; return 0; fi
    if dpkg --compare-versions "$a" gt "$b"; then printf 'gt'; return 0; fi
    printf 'unknown'
    return 1
  fi
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<<"$a"
  IFS=. read -r b1 b2 b3 <<<"$b"
  if (( a1 < b1 )); then printf 'lt'; return 0; fi
  if (( a1 > b1 )); then printf 'gt'; return 0; fi
  if (( a2 < b2 )); then printf 'lt'; return 0; fi
  if (( a2 > b2 )); then printf 'gt'; return 0; fi
  if (( a3 < b3 )); then printf 'lt'; return 0; fi
  if (( a3 > b3 )); then printf 'gt'; return 0; fi
  printf 'eq'
  return 0
}

set_target_bundle_files() {
  local ver="$1"
  REQUIRED_BUNDLE_FILES=(
    aelladeb_py3_common.tar.gz
    aelladeb_py3_common.tar.gz.sha1
    "aella-uvp-2404_${ver}ubuntu1_amd64.deb"
    "aella-uvp-2404_${ver}ubuntu1_amd64.deb.sha1"
    bringup_py3_dp_after_os_upgrade.sh
    bringup_py3_dp_after_os_upgrade.sh.sha1
    "images-${ver}.list"
    "images-${ver}.tar"
    "images-${ver}.tar.sha256"
  )
  ARTIFACT_FILES=(
    aelladeb_py3_common.tar.gz
    aelladeb_py3_common.tar.gz.sha1
    "aella-uvp-2404_${ver}ubuntu1_amd64.deb"
    "aella-uvp-2404_${ver}ubuntu1_amd64.deb.sha1"
    "images-${ver}.list"
    "images-${ver}.tar"
    "images-${ver}.tar.sha256"
  )
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target-version|--target-dp-version)
        TARGET_DP_VERSION="${2:-}"
        [[ -n "$TARGET_DP_VERSION" ]] || die "--target-version requires a value"
        shift 2
        ;;
      --source-dp-version)
        OPERATOR_SOURCE_DP_VERSION="${2:-}"
        [[ -n "$OPERATOR_SOURCE_DP_VERSION" ]] || die "--source-dp-version requires a value"
        shift 2
        ;;
      --mirror-url)
        MIRROR_URL="${2:-}"
        [[ -n "$MIRROR_URL" ]] || die "--mirror-url requires a value"
        shift 2
        ;;
      --download-proxy)
        # Validated before the first possible helper download.
        shift 2
        ;;
      --expected-bundle-sha256)
        EXPECTED_BUNDLE_SHA256="${2:-}"
        [[ -n "$EXPECTED_BUNDLE_SHA256" ]] || die "--expected-bundle-sha256 requires a value"
        shift 2
        ;;
      --expected-prereq-identity-sha256)
        EXPECTED_PREREQ_IDENTITY_SHA256="${2:-}"
        [[ -n "$EXPECTED_PREREQ_IDENTITY_SHA256" ]] || die "--expected-prereq-identity-sha256 requires a value"
        shift 2
        ;;
      --same-version-recovery)
        SAME_VERSION_RECOVERY=1
        shift
        ;;
      --keep-cache)
        KEEP_CACHE=1
        shift
        ;;
      --diagnose-source-version)
        DIAGNOSE_SOURCE_VERSION=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown argument: $1"
        ;;
    esac
  done
  MIRROR_URL="${MIRROR_URL%/}"
  # diagnose-source-version may omit --mirror-url (read-only, no download)
  if [[ "$DIAGNOSE_SOURCE_VERSION" -eq 0 ]]; then
    [[ -n "$MIRROR_URL" ]] || die "--mirror-url is required (internal mirror base, e.g. http://192.0.2.10)"
  fi
  if [[ -n "$MIRROR_URL" ]]; then
    if [[ "$MIRROR_URL" == *acps.stellarcyber.ai* ]] || [[ "$MIRROR_URL" == *stellarcyber.ai* ]]; then
      die "Refusing ACPS/external stellarcyber URL; use internal mirror only"
    fi
  fi
  if [[ "$DIAGNOSE_SOURCE_VERSION" -eq 0 ]]; then
    [[ -n "$TARGET_DP_VERSION" ]] || die "--target-version is required"
  elif [[ -z "$TARGET_DP_VERSION" ]]; then
    TARGET_DP_VERSION="0.0.0"
  fi
  local norm
  norm="$(normalize_dp_version "$TARGET_DP_VERSION")" || die "malformed --target-version: ${TARGET_DP_VERSION}"
  TARGET_DP_VERSION="$norm"
  readonly TARGET_DP_VERSION
  PHASE2_ARTIFACT_VERSION="$TARGET_DP_VERSION"
  readonly PHASE2_ARTIFACT_VERSION
  if [[ "$DIAGNOSE_SOURCE_VERSION" -eq 0 ]]; then
    set_target_bundle_files "$TARGET_DP_VERSION"
  fi
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "must run as root"
}

# Read OS identity without sourcing /etc/os-release (avoids VERSION shadowing).
os_release_field() {
  local key="$1"
  local f="/etc/os-release"
  [[ -r "$f" ]] || { printf ''; return 0; }
  grep -E "^${key}=" "$f" | head -1 | cut -d= -f2- | tr -d '"'
}

require_noble() {
  [[ -f /etc/os-release ]] || die "/etc/os-release missing"
  local id vid codename
  id="$(os_release_field ID)"
  vid="$(os_release_field VERSION_ID)"
  codename="$(os_release_field VERSION_CODENAME)"
  [[ "$id" == "ubuntu" ]] || die "Ubuntu required"
  [[ "$vid" == "24.04" ]] || die "Ubuntu 24.04 required (got ${vid:-unknown})"
  [[ "$codename" == "noble" ]] || die "VERSION_CODENAME=noble required (got ${codename:-unknown})"
}

require_space() {
  [[ -d /opt/aelladata ]] || die "/opt/aelladata missing"
  local aella_free root_free
  aella_free="$(free_bytes /opt/aelladata)" || die "unable to measure /opt/aelladata free space"
  root_free="$(free_bytes /)" || die "unable to measure / free space"
  [[ "$aella_free" -ge $((MIN_AELLADATA_GIB * 1024 * 1024 * 1024)) ]] || die "/opt/aelladata free ${aella_free} bytes < ${MIN_AELLADATA_GIB}GiB"
  [[ "$root_free" -ge $((MIN_ROOT_GIB * 1024 * 1024 * 1024)) ]] || die "/ free ${root_free} bytes < ${MIN_ROOT_GIB}GiB"
}

free_bytes() {
  local path="$1"
  local available
  available="$(df -B1 --output=avail "$path" | awk 'NR==2 {print $1}')" || return 1
  [[ "$available" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$available"
}

# Peak model after extract-into-candidate (no second full cp -a tree):
#   verified bundle cache (C) + NEW_ART extract (~C) + existing ARTIFACT_DIR (A, if present)
phase2_estimate_peak_bytes() {
  local bundle_bytes="${1:-0}" existing_bytes=0 safety
  safety=$((5 * 1024 * 1024 * 1024))
  if [[ -d "$ARTIFACT_DIR" ]]; then
    existing_bytes="$(du -sb "$ARTIFACT_DIR" 2>/dev/null | awk '{print $1}')"
    [[ "$existing_bytes" =~ ^[0-9]+$ ]] || existing_bytes=0
  fi
  echo $((bundle_bytes + bundle_bytes + existing_bytes + safety))
}

require_phase2_dynamic_space() {
  local cache_tar="${CACHE_DIR}/bundle.tar"
  local bundle_bytes avail peak required
  [[ -f "$cache_tar" ]] || die "verified bundle missing for disk preflight"
  bundle_bytes="$(stat -c%s "$cache_tar" 2>/dev/null || echo 0)"
  [[ "$bundle_bytes" =~ ^[0-9]+$ && "$bundle_bytes" -gt 0 ]] || die "bundle size unavailable for disk preflight"
  avail="$(free_bytes /opt/aelladata)" || die "unable to measure /opt/aelladata free space"
  peak="$(phase2_estimate_peak_bytes "$bundle_bytes")"
  # Both the verified bundle and any existing artifact tree are already
  # reflected in df's available bytes. Only the candidate and margin are new.
  required=$((bundle_bytes + 5 * 1024 * 1024 * 1024))
  [[ "$required" -lt "$bundle_bytes" ]] && required="$bundle_bytes"
  PHASE2_ESTIMATED_PEAK_BYTES="$peak"
  PHASE2_REQUIRED_FREE_BYTES="$required"
  PHASE2_AVAILABLE_FREE_BYTES="$avail"
  log "PHASE2_ESTIMATED_PEAK_BYTES=${PHASE2_ESTIMATED_PEAK_BYTES}"
  log "PHASE2_REQUIRED_FREE_BYTES=${PHASE2_REQUIRED_FREE_BYTES}"
  log "PHASE2_AVAILABLE_FREE_BYTES=${PHASE2_AVAILABLE_FREE_BYTES}"
  if [[ "$avail" -lt "$required" ]]; then
    PHASE2_DISK_PREFLIGHT="FAIL"
    log "PHASE2_DISK_PREFLIGHT=FAIL"
    die "insufficient /opt/aelladata free space for Phase 2 peak layout: available=${avail} required=${required}"
  fi
  PHASE2_DISK_PREFLIGHT="PASS"
  log "PHASE2_DISK_PREFLIGHT=PASS"
}

resolve_aella_ownership() {
  local passwd_record passwd_uid passwd_gid shell
  AELLA_OWNERSHIP_CHECK="FAIL"
  passwd_record="$(getent passwd aella)" \
    || die "AELLA_OWNERSHIP_CHECK=FAIL reason=passwd_lookup_failed account=aella"
  [[ "$passwd_record" != *$'\n'* \
    && "$passwd_record" =~ ^aella:[^:]*:([0-9]+):([0-9]+):[^:]*:[^:]*:([^:]*)$ ]] \
    || die "AELLA_OWNERSHIP_CHECK=FAIL reason=invalid_passwd_record account=aella"
  passwd_uid="${BASH_REMATCH[1]}"
  passwd_gid="${BASH_REMATCH[2]}"
  shell="${BASH_REMATCH[3]}"
  # A DP installed directly on Ubuntu 24.04 may still use the original CLI
  # login shell: unlike Phase 1, Phase 2 has not yet normalized it. Validate
  # known shells here, but do not mutate until all pre-download gates pass.
  case "$shell" in
    /bin/bash|/usr/bin/bash|/usr/bin/aella_cli) ;;
    *) die "PHASE2_AELLA_SHELL_PREFLIGHT=FAIL reason=unsupported_shell shell=${shell:-empty}" ;;
  esac
  [[ -x /bin/bash ]] || die "PHASE2_AELLA_SHELL_PREFLIGHT=FAIL reason=bash_missing"
  log "PHASE2_AELLA_SHELL_PREFLIGHT=PASS shell=${shell}"

  AELLA_UID="$(id -u aella)" \
    || die "AELLA_OWNERSHIP_CHECK=FAIL reason=uid_lookup_failed account=aella"
  AELLA_PRIMARY_GID="$(id -g aella)" \
    || die "AELLA_OWNERSHIP_CHECK=FAIL reason=gid_lookup_failed account=aella"
  [[ "$AELLA_UID" =~ ^[0-9]+$ ]] || die "AELLA_UID not numeric"
  [[ "$AELLA_PRIMARY_GID" =~ ^[0-9]+$ ]] || die "AELLA_PRIMARY_GID not numeric"
  [[ "$AELLA_UID" == "$passwd_uid" && "$AELLA_PRIMARY_GID" == "$passwd_gid" ]] \
    || die "AELLA_OWNERSHIP_CHECK=FAIL reason=passwd_id_mismatch account=aella"

  # File ownership uses the verified numeric IDs. The group name is display-only;
  # id -gn can print the numeric GID and exit nonzero when its name is unresolved.
  if ! AELLA_PRIMARY_GROUP="$(id -gn aella 2>/dev/null)" || [[ -z "$AELLA_PRIMARY_GROUP" ]]; then
    AELLA_PRIMARY_GROUP="UNRESOLVED"
    log "AELLA_PRIMARY_GROUP_LOOKUP=WARN reason=name_unresolved gid=${AELLA_PRIMARY_GID} ownership=numeric_ids"
  fi
  AELLA_OWNERSHIP_CHECK="PASS"
  log "AELLA_UID=${AELLA_UID}"
  log "AELLA_PRIMARY_GID=${AELLA_PRIMARY_GID}"
  log "AELLA_PRIMARY_GROUP=${AELLA_PRIMARY_GROUP}"
  log "AELLA_OWNERSHIP_CHECK=${AELLA_OWNERSHIP_CHECK}"
}


# Phase 1 changes aella to bash, but persists an account snapshot BEFORE
# each OS hop under backups/UTC-stamp/passwd/shells.txt. Use the oldest
# verified snapshot if Phase 2 sees bash. The snapshot supplies UID/GID too;
# we must never restore an unrelated user's or untrusted backup's shell.
dp2_phase1_original_aella_shell() {
  local expected_uid="$1" expected_gid="$2"
  local base="/opt/aelladata/os-upgrade/offline/backups"
  local snap parent stamp record user pw uid gid gecos home shell owner mode count=0
  [[ -d "$base" && ! -L "$base" ]] || return 1
  owner="$(stat -c %u "$base" 2>/dev/null || true)"
  [[ "$owner" == 0 ]] || return 1
  for snap in "$base"/20??????T??????Z/passwd/shells.txt; do
    [[ -f "$snap" ]] || continue
    count=$((count+1))
    if [[ "$count" -gt 128 ]]; then
      log "WARNING: AELLA_SHELL_PHASE1_EVIDENCE=INVALID reason=too_many_backups"
      return 1
    fi
    parent="$(dirname "$(dirname "$snap")")"
    stamp="$(basename "$parent")"
    [[ "$stamp" =~ ^20[0-9]{6}T[0-9]{6}Z$ ]] || continue
    [[ ! -L "$parent" && ! -L "$parent/passwd" && ! -L "$snap" ]] || continue
    owner="$(stat -c %u "$snap" 2>/dev/null || true)"
    mode="$(stat -c %a "$snap" 2>/dev/null || true)"
    [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] || continue
    if (( (8#$mode & 022) != 0 )); then continue; fi
    record="$(grep '^aella:' "$snap" 2>/dev/null || true)"
    [[ -n "$record" && "$record" != *$'\n'* ]] || continue
    IFS=: read -r user pw uid gid gecos home shell <<<"$record"
    [[ "$user" == aella && "$uid" == "$expected_uid" && "$gid" == "$expected_gid" ]] || continue
    case "$shell" in
      /usr/bin/aella_cli|/usr/bin/bash|/bin/bash)
        printf '%s' "$shell"
        return 0 ;;
    esac
  done
  return 1
}

# Durable local recovery script is installed before the login shell is changed.
# Re-staging never replaces the recorded original shell.
prepare_phase2_aella_shell_recovery() {
  local dir="/opt/aelladata/os-upgrade/offline"
  local state="$dir/aella-shell-restore.state"
  local helper="/root/restore-aella-shell.sh"
  local record user pw uid gid gecos home original saved saved_user saved_uid saved_gid saved_shell extra
  local temp_state temp_helper
  record="$(getent passwd aella)" || die "AELLA_SHELL_RECOVERY=FAIL reason=no_account"
  [[ "$record" != *$'\n'* ]] || die "AELLA_SHELL_RECOVERY=FAIL reason=multiline_account"
  IFS=: read -r user pw uid gid gecos home original <<<"$record"
  [[ "$user" == aella && "$uid" == "$AELLA_UID" && "$gid" == "$AELLA_PRIMARY_GID" ]] ||
    die "AELLA_SHELL_RECOVERY=FAIL reason=identity_changed"
  case "$original" in
    /bin/bash|/usr/bin/bash|/usr/bin/aella_cli) ;;
    *) die "AELLA_SHELL_RECOVERY=FAIL reason=unknown_shell" ;;
  esac
  mkdir -p "$dir" || die "AELLA_SHELL_RECOVERY=FAIL reason=mkdir"
  if [[ -e "$state" || -L "$state" ]]; then
    [[ -f "$state" && ! -L "$state" && "$(stat -c %u "$state")" == 0 ]] ||
      die "AELLA_SHELL_RECOVERY=FAIL reason=untrusted_state"
    saved="$(cat "$state")"
    [[ "$saved" != *$'\n'* ]] || die "AELLA_SHELL_RECOVERY=FAIL reason=multiline_state"
    IFS=: read -r saved_user saved_uid saved_gid saved_shell extra <<<"$saved"
    [[ "$saved_user" == aella && "$saved_uid" == "$uid" && "$saved_gid" == "$gid" && -z "$extra" ]] ||
      die "AELLA_SHELL_RECOVERY=FAIL reason=state_identity_changed"
    case "$saved_shell" in
      /bin/bash|/usr/bin/bash|/usr/bin/aella_cli) ;;
      *) die "AELLA_SHELL_RECOVERY=FAIL reason=unknown_recorded_shell" ;;
    esac
  else
    # Phase 1 may already have normalized the login shell to bash. Recover
    # the original from its trusted pre-hop passwd snapshot if available.
    saved_shell="$original"
    if [[ "$original" == /bin/bash || "$original" == /usr/bin/bash ]]; then
      local pre_hop_shell=""
      pre_hop_shell="$(dp2_phase1_original_aella_shell "$uid" "$gid" || true)"
      if [[ -n "$pre_hop_shell" ]]; then
        saved_shell="$pre_hop_shell"
        log "PHASE2_AELLA_SHELL_ORIGIN=PHASE1_BACKUP restored_target=$saved_shell"
      else
        log "PHASE2_AELLA_SHELL_ORIGIN=PHASE2_CURRENT retained=$saved_shell"
      fi
    fi
    temp_state="$(mktemp "$dir/.aella-shell-state.XXXXXX")" ||
      die "AELLA_SHELL_RECOVERY=FAIL reason=mktemp_state"
    printf 'aella:%s:%s:%s\n' "$uid" "$gid" "$saved_shell" >"$temp_state"
    chmod 0600 "$temp_state"
    chown root:root "$temp_state"
    if [[ -e "$state" || -L "$state" ]]; then
      rm -f "$temp_state"
      die "AELLA_SHELL_RECOVERY=FAIL reason=state_race"
    fi
    mv "$temp_state" "$state" || die "AELLA_SHELL_RECOVERY=FAIL reason=save_state"
    saved_shell="$original"
  fi
  temp_helper="$(mktemp "$dir/.aella-shell-helper.XXXXXX")" ||
    die "AELLA_SHELL_RECOVERY=FAIL reason=mktemp_helper"
  cat >"$temp_helper" <<'DP_SHELL_RESTORE_EMBEDDED_SCRIPT'
#!/usr/bin/env bash
# Local aella login-shell restoration after Phase 2 bringup.
# This script is installed before staging changes aella to /bin/bash.
set -euo pipefail
set +x

STATE=/opt/aelladata/os-upgrade/offline/aella-shell-restore.state
mode=restore
override=""
while (($#)); do
  case "$1" in
    --status) mode=status; shift ;;
    --restore) mode=restore; shift ;;
    --auto) mode=auto; shift ;;
    --target)
      if (($# < 2)); then echo "AELLA_SHELL_RESTORE=FAIL reason=missing_target" >&2; exit 2; fi
      override="$2"; shift 2 ;;
    *) echo "Usage: sudo bash $0 [--status|--restore|--auto] [--target /usr/bin/aella_cli]" >&2; exit 2 ;;
  esac
done
if [[ -n "$override" && "$mode" != restore ]]; then
  echo "AELLA_SHELL_RESTORE=FAIL reason=override_requires_manual_mode" >&2
  exit 2
fi
if (( EUID != 0 )); then
  echo "AELLA_SHELL_RESTORE=FAIL reason=root_required" >&2
  exit 1
fi
record="$(getent passwd aella)" || { echo "AELLA_SHELL_RESTORE=FAIL reason=account_missing" >&2; exit 1; }
[[ "$record" != *$'\n'* ]] || { echo "AELLA_SHELL_RESTORE=FAIL reason=invalid_account" >&2; exit 1; }
IFS=: read -r user password uid gid comment home current <<<"$record"
if [[ "$user" != aella || ! "$uid" =~ ^[0-9]+$ || ! "$gid" =~ ^[0-9]+$ ]]; then
  echo "AELLA_SHELL_RESTORE=FAIL reason=invalid_account_identity" >&2
  exit 1
fi

original=""
if [[ -e "$STATE" || -L "$STATE" ]]; then
  if [[ ! -f "$STATE" || -L "$STATE" ]] || [[ "$(stat -c %u "$STATE")" != 0 ]]; then
    echo "AELLA_SHELL_RESTORE=FAIL reason=untrusted_state" >&2
    exit 1
  fi
  saved="$(cat "$STATE")"
  [[ "$saved" != *$'\n'* ]] || { echo "AELLA_SHELL_RESTORE=FAIL reason=state_multiline" >&2; exit 1; }
  IFS=: read -r saved_user saved_uid saved_gid original extra <<<"$saved"
  if [[ "$saved_user" != aella || "$saved_uid" != "$uid" || "$saved_gid" != "$gid" || -n "$extra" ]]; then
    echo "AELLA_SHELL_RESTORE=FAIL reason=state_identity_mismatch" >&2
    exit 1
  fi
fi
if [[ "$mode" == status ]]; then
  printf 'AELLA_SHELL_CURRENT=%s\nAELLA_SHELL_RECORDED=%s\n' "$current" "$original"
  exit 0
fi
target="$original"
if [[ -n "$override" ]]; then target="$override"; fi
case "$target" in
  /usr/bin/aella_cli|/usr/bin/bash|/bin/bash) ;;
  *) echo "AELLA_SHELL_RESTORE=FAIL reason=unknown_original_shell (manual --target required)" >&2; exit 1 ;;
esac
case "$current" in
  /usr/bin/aella_cli|/usr/bin/bash|/bin/bash) ;;
  *) echo "AELLA_SHELL_RESTORE=FAIL reason=unexpected_current_shell" >&2; exit 1 ;;
esac
if [[ ! -x "$target" ]]; then
  echo "AELLA_SHELL_RESTORE=FAIL reason=target_not_executable target=$target" >&2
  exit 1
fi
if [[ "$current" == "$target" ]]; then
  echo "AELLA_SHELL_RESTORE=ALREADY target=$target"
  exit 0
fi
command -v usermod >/dev/null 2>&1 ||
  { echo "AELLA_SHELL_RESTORE=FAIL reason=usermod_missing" >&2; exit 1; }
if ! usermod -s "$target" aella; then
  echo "AELLA_SHELL_RESTORE=FAIL reason=usermod_failed" >&2
  exit 1
fi
after="$(getent passwd aella)" ||
  { echo "AELLA_SHELL_RESTORE=FAIL reason=verify_lookup_failed" >&2; exit 1; }
IFS=: read -r after_user after_pw after_uid after_gid after_gecos after_home after_shell <<<"$after"
if [[ "$after_user" != aella || "$after_uid" != "$uid" || "$after_gid" != "$gid" || "$after_shell" != "$target" ]]; then
  echo "AELLA_SHELL_RESTORE=FAIL reason=verify_mismatch" >&2
  exit 1
fi
echo "AELLA_SHELL_RESTORE=PASS from=$current to=$target"
DP_SHELL_RESTORE_EMBEDDED_SCRIPT
  bash -n "$temp_helper" || die "AELLA_SHELL_RECOVERY=FAIL reason=helper_syntax"
  [[ ! -L "$helper" ]] || die "AELLA_SHELL_RECOVERY=FAIL reason=helper_symlink"
  install -o root -g root -m 0755 "$temp_helper" "$helper" ||
    die "AELLA_SHELL_RECOVERY=FAIL reason=install_helper"
  rm -f "$temp_helper"
  log "PHASE2_AELLA_SHELL_RECOVERY=READY path=$helper recorded_shell=$saved_shell"
}

# Phase 2-only must normalize the known Stellar CLI shell itself, without
# requiring a Phase 1 OS upgrade. Run after preflight/compatibility checks and
# before any large bundle download or artifact replacement. Never alter root.
normalize_phase2_aella_login_shell() {
  local record uid gid shell after_record after_uid after_gid after_shell
  record="$(getent passwd aella)" \
    || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=passwd_lookup_failed"
  [[ "$record" != *$'\n'* \
    && "$record" =~ ^aella:[^:]*:([0-9]+):([0-9]+):[^:]*:[^:]*:([^:]*)$ ]] \
    || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=invalid_passwd_record"
  uid="${BASH_REMATCH[1]}"
  gid="${BASH_REMATCH[2]}"
  shell="${BASH_REMATCH[3]}"
  [[ "$uid" == "$AELLA_UID" && "$gid" == "$AELLA_PRIMARY_GID" ]] \
    || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=account_identity_changed"
  case "$shell" in
    /bin/bash)
      log "PHASE2_AELLA_SHELL_CHANGE=UNCHANGED shell=/bin/bash"
      return 0
      ;;
    /usr/bin/aella_cli|/usr/bin/bash)
      [[ -x /bin/bash ]] \
        || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=bash_missing"
      command -v usermod >/dev/null 2>&1 \
        || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=usermod_missing"
      if ! usermod -s /bin/bash aella; then
        die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=usermod_failed original=${shell}"
      fi
      ;;
    *) die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=unsupported_shell shell=${shell:-empty}" ;;
  esac
  after_record="$(getent passwd aella)" \
    || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=verify_lookup_failed"
  [[ "$after_record" != *$'\n'* \
    && "$after_record" =~ ^aella:[^:]*:([0-9]+):([0-9]+):[^:]*:[^:]*:([^:]*)$ ]] \
    || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=verify_invalid_passwd_record"
  after_uid="${BASH_REMATCH[1]}"
  after_gid="${BASH_REMATCH[2]}"
  after_shell="${BASH_REMATCH[3]}"
  [[ "$after_uid" == "$AELLA_UID" && "$after_gid" == "$AELLA_PRIMARY_GID" \
    && "$after_shell" == "/bin/bash" ]] \
    || die "PHASE2_AELLA_SHELL_CHANGE=FAIL reason=verify_mismatch shell=${after_shell}"
  log "PHASE2_AELLA_SHELL_CHANGE=CHANGED from=${shell} to=/bin/bash"
}

read_os_upgrade_state() {
  local state=""
  local candidates=(
    /opt/aelladata/os-upgrade/offline/state
    /opt/aelladata/os-upgrade/state
    /var/lib/dp-os-upgrade/state
    /opt/aelladata/os-upgrade/CURRENT_STATE
  )
  local f
  for f in "${candidates[@]}"; do
    if [[ -f "$f" ]]; then
      state="$(tr -d '\r\n' <"$f" || true)"
      break
    fi
  done
  printf '%s' "$state"
}

require_os_upgrade_state() {
  local state
  state="$(read_os_upgrade_state)"
  if [[ -n "$state" && "$state" != "COMPLETED_NOBLE" ]]; then
    die "OS upgrade state is '${state}', require COMPLETED_NOBLE or absent"
  fi
}

phase1_product_validation_is_not_run() {
  local logf evidence
  for logf in /var/log/aella/offline_os_upgrade.log /opt/aelladata/os-upgrade/offline/*.log; do
    [[ -f "$logf" ]] || continue
    if grep -Eq 'product_validation_result=NOT_RUN_PHASE1|PRODUCT_VALIDATION=NOT_RUN_PHASE1|JAMMY_PRODUCT_VALIDATION=NOT_RUN_PHASE1' "$logf" 2>/dev/null; then
      return 0
    fi
  done
  # Marker files written by Phase 1 finalize path
  for evidence in \
    /opt/aelladata/os-upgrade/offline/product_validation_result \
    /opt/aelladata/os-upgrade/offline/PRODUCT_VALIDATION
  do
    if [[ -f "$evidence" ]] && grep -Eq 'NOT_RUN_PHASE1' "$evidence" 2>/dev/null; then
      return 0
    fi
  done
  # COMPLETED_NOBLE with no prior bringup is the common recovery posture
  local state
  state="$(read_os_upgrade_state)"
  [[ "$state" == "COMPLETED_NOBLE" ]] || return 1
  [[ ! -x "$BRINGUP_SCRIPT" ]] || return 1
  return 0
}

bringup_already_executed() {
  # Prefer the current lifecycle contract: terminal PASS must belong to the
  # current run and include coherent state/result/exit/sentinel evidence.
  if declare -F spv_bringup_completed_marker >/dev/null 2>&1; then
    if spv_bringup_completed_marker; then
      return 0
    fi
  fi

  # Legacy BRINGUP_EXECUTED is only attempt evidence, but for the destructive
  # same-version recovery gate an existing marker remains a conservative block.
  # Never infer completion from a log mention alone.
  if [[ -f /opt/aelladata/os-upgrade/offline/BRINGUP_EXECUTED ]]; then
    return 0
  fi
  return 1
}

require_dpkg_apt_clean() {
  local audit apt_check rc
  LEGACY_PRODUCT_REPLACEMENT_REQUIRED="NO"
  # A failed audit can be silent; an empty result is clean only after exit 0.
  if audit="$(dpkg --audit 2>&1)"; then
    if [[ -n "${audit// }" ]]; then
      printf '%s\n' "$audit" >&2
      die "dpkg --audit reports issues"
    fi
  else
    rc=$?
    [[ -z "$audit" ]] || printf '%s\n' "$audit" >&2
    die "dpkg --audit failed (exit=${rc})"
  fi

  # APT prints dependency details on stdout and its summary on stderr.
  # Keep stderr visible on success too; surface stdout when the check fails.
  if apt_check="$(apt-get check)"; then
    return 0
  else
    rc=$?
    # A coherent legacy product stack can retain Python 2 Depends on Noble.
    # APT itself must prove the rest of the graph healthy in a private copy;
    # the verified target bundle must then supply every replacement package.
    if [[ "$rc" -eq 100 ]] && dp2_try_legacy_product_transition staging; then
      LEGACY_PRODUCT_REPLACEMENT_REQUIRED="YES"
      return 0
    fi
    [[ -z "$apt_check" ]] || printf '%s\n' "$apt_check" >&2
    die "apt-get check failed (exit=${rc})"
  fi
}

# Detect real upgrade/package-manager processes without matching ps/awk/grep or this helper.
require_no_active_os_upgrade() {
  local hits
  hits="$(ps -eo pid=,ppid=,comm=,args= | awk -v self_pid="$$" -v self_ppid="$PPID" '
    $1 == self_pid { next }
    $1 == self_ppid { next }
    $3 == "ps" || $3 == "awk" || $3 == "grep" || $3 == "sed" { next }
    function basename(p) { sub(/^.*\//,"",p); return p }
    function upgrade(p) { return p ~ /dp-offline-upgrade-[^[:space:]]*\.sh$/ || p ~ /^dp-os-upgrade-runner/ || p == "ubuntu-release-upgrader" || p == "do-release-upgrade" || p == "DistUpgrade" || p == "DistUpgradeMain.py" }
    {
      exe=basename($4); comm=$3; arg=basename($5)
      if (upgrade(exe) || upgrade(comm) ||
          ((exe ~ /^(bash|sh|dash|python[0-9.]*)$/ || comm ~ /^(bash|sh|dash|python[0-9.]*)$/) && (upgrade(arg) || $5 ~ /\/ubuntu-release-upgrader\//))) { print; next }
      if (exe ~ /^(apt|apt-get|dpkg)$/ || comm ~ /^(apt|apt-get|dpkg)$/) {
        if ((exe == "apt" || exe == "apt-get" || comm == "apt" || comm == "apt-get") && NF == 5 && $5 == "check") next
        if ((exe == "dpkg" || comm == "dpkg") && NF == 5 && $5 ~ /^(--audit|--print-architecture|--print-foreign-architectures|--version|-l|--list)$/) next
        print
      }
    }
  ')" || die "unable to inspect upgrade processes"

  if [[ -n "${hits// }" ]]; then
    printf '%s\n' "$hits" >&2
    die "active OS upgrade process detected"
  fi
}

is_probably_html() {
  local f="$1"
  LC_ALL=C grep -a -m1 -E -q '<(!DOCTYPE[[:space:]]+)?[Hh][Tt][Mm][Ll]' \
    < <(head -c 256 "$f" 2>/dev/null | tr -d '\000')
}

read_hash() { awk 'NF {print $1; exit}' "$1"; }

verify_sha1_pair() {
  local data="$1" sum="$2"
  local expected actual
  expected="$(read_hash "$sum")"
  [[ "$expected" =~ ^[0-9a-fA-F]{40}$ ]] || die "bad sha1 format in $(basename "$sum")"
  if ! dp2_run_with_heartbeat "phase2_verify_sha1_$(basename "$data")" "$data" -- \
      bash -c "actual=\$(sha1sum \"$data\" | awk '{print \$1}'); printf '%s' \"\$actual\" >\"${data}.sha1.actual\""
  then
    die "sha1 computation failed for $(basename "$data")"
  fi
  actual="$(cat "${data}.sha1.actual")"
  rm -f "${data}.sha1.actual"
  [[ "${expected,,}" == "${actual,,}" ]] || die "sha1 mismatch for $(basename "$data")"
}

verify_sha256_pair() {
  local data="$1" sum="$2"
  local expected actual fsize
  expected="$(read_hash "$sum")"
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "bad sha256 format in $(basename "$sum")"
  fsize="$(stat -c%s "$data" 2>/dev/null || echo 0)"
  log "SHA256_FILE_SIZE_BYTES=${fsize} file=$(basename "$data")"
  if ! dp2_run_with_heartbeat "phase2_verify_sha256_$(basename "$data")" "$data" -- \
      bash -c "actual=\$(sha256sum \"$data\" | awk '{print \$1}'); printf '%s' \"\$actual\" >\"${data}.sha256.actual\""
  then
    die "sha256 computation failed for $(basename "$data")"
  fi
  actual="$(cat "${data}.sha256.actual")"
  rm -f "${data}.sha256.actual"
  [[ "${expected,,}" == "${actual,,}" ]] || die "sha256 mismatch for $(basename "$data")"
}

assert_tar_regular_files_only() {
  local bundle="$1"
  if ! tar -tvf "$bundle" | awk '
    {
      t = substr($1, 1, 1)
      if (t != "-") {
        bad = 1
      }
    }
    END { exit bad ? 1 : 0 }
  '; then
    die "bundle tar member type validation failed (regular files only)"
  fi
}

assert_safe_tar_list() {
  local bundle="$1"
  PHASE2_STAGE_PHASE="VALIDATE_TAR_CONTENTS"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  local tmp lines
  if ! dp2_run_with_heartbeat phase2_tar_member_type_validation "$bundle" -- \
      assert_tar_regular_files_only "$bundle"
  then
    die "bundle tar member type validation failed (regular files only)"
  fi
  tmp="$(mktemp)"
  if ! dp2_run_with_heartbeat phase2_tar_list_validation "$bundle" -- \
      bash -c "tar -tf \"$bundle\" >\"$tmp\""
  then
    rm -f "$tmp"
    die "tar list validation failed"
  fi
  lines="$(wc -l <"$tmp" | tr -d ' ')"
  [[ "$lines" -eq 9 ]] || { rm -f "$tmp"; die "bundle entry count ${lines} != 9"; }
  if grep -E -q '(^/|^\.\./|/\.\./|/)' "$tmp"; then
    rm -f "$tmp"
    die "unsafe paths in bundle tar"
  fi
  local want got
  want="$(printf '%s\n' "${REQUIRED_BUNDLE_FILES[@]}" | sort)"
  got="$(sort "$tmp")"
  rm -f "$tmp"
  [[ "$want" == "$got" ]] || die "bundle file list mismatch"
}

artifact_manifest_hash() {
  local dir="$1"
  local f digest
  digest="$(
    set -o pipefail
    (
      cd "$dir" || exit 1
      for f in "${ARTIFACT_FILES[@]}"; do
        [[ -f "$f" ]] || exit 1
        dp_phase2_artifact_member_sha256 "$f" || exit 1
      done
    ) | sha256sum | awk '{print $1}'
  )" || return 1
  printf '%s\n' "$digest"
}

is_authoritative_release_image_key() {
  spv_is_authoritative_release_image_key "${1:-}"
}

detect_source_from_release_image() {
  if spv_detect_from_release_image "/opt/aelladata/release-image.yml"; then
    SOURCE_DP_VERSION_RAW="$SPV_RELEASE_SELECTED_VERSION"
    SOURCE_DP_VERSION="$SPV_RELEASE_SELECTED_VERSION"
    SOURCE_DP_VERSION_ORIGIN="release-image.yml"
    return 0
  fi
  return 1
}

detect_source_from_persisted_env() {
  if spv_read_source_product_env "$SOURCE_PRODUCT_ENV"; then
    SOURCE_DP_VERSION_RAW="$SPV_SOURCE_DP_VERSION_RAW"
    SOURCE_DP_VERSION="$SPV_SOURCE_DP_VERSION"
    SOURCE_DP_VERSION_ORIGIN="$SPV_SOURCE_DP_VERSION_ORIGIN"
    return 0
  fi
  return 1
}

emit_source_resolution_failure() {
  spv_emit_diagnostics
  log "SOURCE_DP_VERSION_RESOLUTION=FAIL"
  log "SOURCE_DP_VERSION_FAILURE_REASON=${SPV_SOURCE_DP_VERSION_FAILURE_REASON}"
  log "SOURCE_DP_VERSION_REMEDIATION=${SPV_SOURCE_DP_VERSION_REMEDIATION}"
  log "BUNDLE_DOWNLOAD_ATTEMPTED=${BUNDLE_DOWNLOAD_ATTEMPTED}"
  log "ARTIFACT_MUTATION_ATTEMPTED=${ARTIFACT_MUTATION_ATTEMPTED}"
  log "BRINGUP_INSTALL_ATTEMPTED=${BRINGUP_INSTALL_ATTEMPTED}"
}

resolve_source_dp_version() {
  local allow_write=1
  local run_id
  SOURCE_DP_VERSION=""
  SOURCE_DP_VERSION_RAW=""
  SOURCE_DP_VERSION_ORIGIN=""
  SOURCE_DP_VERSION_CHECK=""
  PHASE2_STAGE_PHASE="RESOLVE_SOURCE_VERSION"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  run_id="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)}"

  if ! spv_resolve_source_dp_version \
      "$SOURCE_PRODUCT_ENV" \
      "/var/log/aella/offline_os_upgrade.log" \
      "/opt/aelladata/release-image.yml" \
      "$OPERATOR_SOURCE_DP_VERSION" \
      "$allow_write" \
      "$run_id" \
      1; then
    SOURCE_DP_VERSION_CHECK="FAIL"
    SOURCE_DP_VERSION="${SPV_SOURCE_DP_VERSION:-}"
    SOURCE_DP_VERSION_RAW="${SPV_SOURCE_DP_VERSION_RAW:-}"
    SOURCE_DP_VERSION_ORIGIN="${SPV_SOURCE_DP_VERSION_ORIGIN:-}"
    emit_source_resolution_failure
    die "SOURCE_DP_VERSION_RESOLUTION=FAIL reason=${SPV_SOURCE_DP_VERSION_FAILURE_REASON}"
  fi

  SOURCE_DP_VERSION="$SPV_SOURCE_DP_VERSION"
  SOURCE_DP_VERSION_RAW="$SPV_SOURCE_DP_VERSION_RAW"
  SOURCE_DP_VERSION_ORIGIN="$SPV_SOURCE_DP_VERSION_ORIGIN"
  SOURCE_DP_VERSION_CHECK="PASS"
  spv_emit_diagnostics
  log "SOURCE_DP_VERSION_ORIGIN=${SOURCE_DP_VERSION_ORIGIN}"
  log "SOURCE_DP_VERSION=${SOURCE_DP_VERSION}"
  log "SOURCE_DP_VERSION_RESOLUTION=PASS"
  return 0
}

diagnose_source_version_main() {
  PHASE2_STAGE_PHASE="RESOLVE_SOURCE_VERSION"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  log "DIAGNOSE_SOURCE_VERSION=YES"
  log "DIAGNOSE_READ_ONLY=YES"
  local run_id
  run_id="diagnose-$(date -u +%Y%m%dT%H%M%SZ)"
  if spv_resolve_source_dp_version \
      "$SOURCE_PRODUCT_ENV" \
      "/var/log/aella/offline_os_upgrade.log" \
      "/opt/aelladata/release-image.yml" \
      "$OPERATOR_SOURCE_DP_VERSION" \
      0 \
      "$run_id" \
      1; then
    SOURCE_DP_VERSION="$SPV_SOURCE_DP_VERSION"
    SOURCE_DP_VERSION_RAW="$SPV_SOURCE_DP_VERSION_RAW"
    SOURCE_DP_VERSION_ORIGIN="$SPV_SOURCE_DP_VERSION_ORIGIN"
    SOURCE_DP_VERSION_CHECK="PASS"
    spv_emit_diagnostics
    log "SOURCE_DP_VERSION_RESOLUTION=PASS"
    log "BUNDLE_DOWNLOAD_ATTEMPTED=NO"
    log "ARTIFACT_MUTATION_ATTEMPTED=NO"
    log "BRINGUP_INSTALL_ATTEMPTED=NO"
    return 0
  fi
  SOURCE_DP_VERSION_CHECK="FAIL"
  emit_source_resolution_failure
  return 1
}

evaluate_version_compatibility() {
  local cmp_min cmp_tgt state post_phase1=0
  if [[ "$SOURCE_DP_VERSION_CHECK" != "PASS" || -z "$SOURCE_DP_VERSION" ]]; then
    SOURCE_DP_VERSION_CHECK="FAIL"
    die "SOURCE_DP_VERSION_RESOLUTION=FAIL (compatibility precondition)"
  fi
  cmp_min="$(compare_dp_versions "$SOURCE_DP_VERSION" "$MIN_SUPPORTED_SOURCE_DP_VERSION")"
  if [[ "$cmp_min" == "lt" ]]; then
    SOURCE_DP_VERSION_CHECK="FAIL_UNSUPPORTED"
    die "SOURCE_DP_VERSION_CHECK=FAIL_UNSUPPORTED source=${SOURCE_DP_VERSION} min=${MIN_SUPPORTED_SOURCE_DP_VERSION}"
  fi
  if [[ "$cmp_min" == "unknown" ]]; then
    SOURCE_DP_VERSION_CHECK="FAIL"
    die "SOURCE_DP_VERSION_RESOLUTION=FAIL reason=VERSION_COMPARE_FAILED"
  fi
  SOURCE_DP_VERSION_CHECK="PASS"

  cmp_tgt="$(compare_dp_versions "$SOURCE_DP_VERSION" "$TARGET_DP_VERSION")"
  case "$cmp_tgt" in
    lt)
      TARGET_VERSION_COMPATIBILITY="PASS_UPGRADE"
      ;;
    gt)
      TARGET_VERSION_COMPATIBILITY="FAIL_DOWNGRADE"
      die "TARGET_VERSION_COMPATIBILITY=FAIL_DOWNGRADE source=${SOURCE_DP_VERSION} target=${TARGET_DP_VERSION}"
      ;;
    eq)
      state="$(read_os_upgrade_state)"
      # The resolver's entry-mode classifier can prove Post-Phase1 Noble from
      # immutable capture/log evidence even when the mutable state file is lost.
      # Keep the direct state check for compatibility with older callers/tests,
      # but never downgrade a safely classified Post-Phase1 host to
      # ALREADY_AT_TARGET merely because that one state file is absent.
      if [[ "${SPV_PHASE2_ENTRY_MODE:-}" == "POST_PHASE1_NOBLE" \
        || "$state" == "COMPLETED_NOBLE" ]]; then
        post_phase1=1
      fi
      if [[ "$post_phase1" -eq 1 ]] && \
         phase1_product_validation_is_not_run && \
         ! bringup_already_executed && \
         [[ "$SAME_VERSION_RECOVERY" -eq 1 ]]; then
        TARGET_VERSION_COMPATIBILITY="SAME_VERSION_RECOVERY_REQUIRED"
        log "TARGET_VERSION_COMPATIBILITY=SAME_VERSION_RECOVERY_REQUIRED"
        log "PREREQUISITE: powered-off VM snapshot/backup confirmed by operator"
      elif [[ "$post_phase1" -eq 1 ]] && \
            phase1_product_validation_is_not_run && \
            ! bringup_already_executed && \
            [[ "$SAME_VERSION_RECOVERY" -eq 0 ]]; then
        TARGET_VERSION_COMPATIBILITY="SAME_VERSION_RECOVERY_REQUIRED"
        die "TARGET_VERSION_COMPATIBILITY=SAME_VERSION_RECOVERY_REQUIRED (pass --same-version-recovery after snapshot)"
      elif [[ "$post_phase1" -eq 1 ]]; then
        TARGET_VERSION_COMPATIBILITY="SAME_VERSION_RECOVERY_BLOCKED"
        die "TARGET_VERSION_COMPATIBILITY=SAME_VERSION_RECOVERY_BLOCKED
Safe same-version recovery could not be confirmed.

Do not run destructive bringup until the DP recovery state is verified."
      else
        TARGET_VERSION_COMPATIBILITY="ALREADY_AT_TARGET"
        die "TARGET_VERSION_COMPATIBILITY=ALREADY_AT_TARGET
DP ${TARGET_DP_VERSION} is already healthy on Ubuntu 24.04.
No Phase 2 recovery is required."
      fi
      ;;
    *)
      die "TARGET_VERSION_COMPATIBILITY=FAIL source/target compare unknown"
      ;;
  esac
  log "SOURCE_DP_VERSION_CHECK=${SOURCE_DP_VERSION_CHECK}"
  log "TARGET_VERSION_COMPATIBILITY=${TARGET_VERSION_COMPATIBILITY}"
}

load_release_env_from_mirror() {
  PHASE2_STAGE_PHASE="VERIFY_RELEASE_ENV"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  local url="${MIRROR_URL}/dp-phase2/${TARGET_DP_VERSION}/release.env"
  local tmp
  tmp="$(mktemp)"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsS --connect-timeout 15 --max-time 60 -o "$tmp" "$url"; then
    rm -f "$tmp"
    die "failed to fetch release.env from ${url}"
  fi
  is_probably_html "$tmp" && { rm -f "$tmp"; die "release.env looks like HTML"; }
  local rel_target rel_art rel_ver stable
  rel_target="$(grep -E '^(TARGET_DP_VERSION|PHASE2_ARTIFACT_VERSION|DP_PHASE2_VERSION)=' "$tmp" | head -1 | cut -d= -f2- | tr -d '"')"
  # Prefer explicit fields when present
  if grep -qE '^TARGET_DP_VERSION=' "$tmp"; then
    rel_target="$(grep -E '^TARGET_DP_VERSION=' "$tmp" | head -1 | cut -d= -f2- | tr -d '"')"
  elif grep -qE '^PHASE2_ARTIFACT_VERSION=' "$tmp"; then
    rel_target="$(grep -E '^PHASE2_ARTIFACT_VERSION=' "$tmp" | head -1 | cut -d= -f2- | tr -d '"')"
  elif grep -qE '^DP_PHASE2_VERSION=' "$tmp"; then
    rel_target="$(grep -E '^DP_PHASE2_VERSION=' "$tmp" | head -1 | cut -d= -f2- | tr -d '"')"
  fi
  rel_art="$(grep -E '^PHASE2_ARTIFACT_VERSION=' "$tmp" | head -1 | cut -d= -f2- | tr -d '"' || true)"
  rel_ver="$(normalize_dp_version "${rel_target:-}")" || {
    rm -f "$tmp"
    die "release.env target version malformed: ${rel_target}"
  }
  [[ "$rel_ver" == "$TARGET_DP_VERSION" ]] || {
    rm -f "$tmp"
    die "release.env target ${rel_ver} != requested ${TARGET_DP_VERSION}"
  }
  if [[ -n "$rel_art" ]]; then
    rel_art="$(normalize_dp_version "$rel_art")" || true
    [[ -z "$rel_art" || "$rel_art" == "$TARGET_DP_VERSION" ]] \
      || { rm -f "$tmp"; die "PHASE2_ARTIFACT_VERSION mismatch"; }
  fi
  stable="$(grep -E '^STABLE_BUNDLE_NAME=' "$tmp" | head -1 | cut -d= -f2- | tr -d '"' || true)"
  if [[ -n "$stable" && "$stable" != "dp_bundle_${TARGET_DP_VERSION}-current.tar" ]]; then
    rm -f "$tmp"
    die "STABLE_BUNDLE_NAME mismatch: ${stable}"
  fi
  rm -f "$tmp"
  log "RELEASE_ENV_CROSSCHECK=PASS target=${TARGET_DP_VERSION}"
}

acquire_stage_lock() {
  local lockfile="${CACHE_DIR}/.stage.lock"
  mkdir -p "$CACHE_DIR"
  local new_fd
  exec {new_fd}>"$lockfile"
  if ! flock -n "$new_fd"; then
    eval "exec ${new_fd}>&-" 2>/dev/null || true
    die "concurrent Phase 2 staging lock busy: ${lockfile}"
  fi
  LOCK_FD="$new_fd"
  LOCK_HELD=1
  log "STAGE_LOCK=PASS path=${lockfile}"
}

ensure_verified_bundle() {
  local bundle_url sha_url
  local cache_tar="${CACHE_DIR}/bundle.tar"
  local cache_part="${CACHE_DIR}/bundle.tar.part"
  local cache_sha="${CACHE_DIR}/bundle.tar.sha256"
  local verified_marker="${CACHE_DIR}/VERIFIED"
  local bytes_total="UNKNOWN" mode expected sidecar_hash
  bundle_url="${MIRROR_URL}/dp-phase2/${TARGET_DP_VERSION}/dp_bundle_${TARGET_DP_VERSION}-current.tar"
  sha_url="${bundle_url}.sha256"

  [[ -n "$EXPECTED_BUNDLE_SHA256" ]] || die "PRETRUSTED_BUNDLE_HASH=MISSING"
  [[ "$EXPECTED_BUNDLE_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || die "PRETRUSTED_BUNDLE_HASH=INVALID"
  expected="${EXPECTED_BUNDLE_SHA256,,}"

  PHASE2_STAGE_PHASE="DOWNLOAD_BUNDLE"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  log "DOWNLOAD_CHECKSUM url=$(dp2_progress_sanitize_target "$sha_url")"
  BUNDLE_DOWNLOAD_ATTEMPTED="YES"
  if ! dp2_run_with_heartbeat phase2_bundle_checksum_fetch "$sha_url" -- \
      curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 30 --retry 5 -o "${cache_sha}.tmp" "$sha_url"
  then
    die "bundle checksum download failed"
  fi
  mv -f "${cache_sha}.tmp" "$cache_sha"
  sidecar_hash="$(read_hash "$cache_sha")"
  if [[ "$sidecar_hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
    if [[ "${sidecar_hash,,}" == "$expected" ]]; then
      log "SIDECAR_CROSSCHECK=PASS"
    else
      log "SIDECAR_CROSSCHECK=FAIL sidecar=${sidecar_hash} pretrusted=${expected}"
    fi
  else
    log "SIDECAR_CROSSCHECK=SKIP sidecar_format_invalid"
  fi

  # Best-effort Content-Length for progress (do not invent if unavailable)
  bytes_total="$(curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSI --connect-timeout 10 --max-time 15 "$bundle_url" 2>/dev/null \
    | awk -F': ' 'BEGIN{IGNORECASE=1} /^Content-Length:/ {gsub(/\r/,"",$2); print $2; exit}')"
  [[ "$bytes_total" =~ ^[0-9]+$ ]] || bytes_total="UNKNOWN"

  if [[ -f "$verified_marker" && -f "$cache_tar" ]]; then
    PHASE2_STAGE_PHASE="VERIFY_BUNDLE_SHA256"
    log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
    local actual fsize
    fsize="$(stat -c%s "$cache_tar" 2>/dev/null || echo 0)"
    log "SHA256_FILE_SIZE_BYTES=${fsize}"
    if ! dp2_run_with_heartbeat phase2_cached_bundle_sha256 "$cache_tar" -- \
        bash -c "actual=\$(sha256sum \"$cache_tar\" | awk '{print \$1}'); printf '%s' \"\$actual\" >\"${cache_tar}.actual\""
    then
      die "cached bundle sha256 failed"
    fi
    actual="$(cat "${cache_tar}.actual")"
    rm -f "${cache_tar}.actual"
    if [[ "${expected,,}" == "${actual,,}" ]]; then
      ARTIFACT_CACHE_RESULT="REUSED"
      ARTIFACT_CHECKSUM_RESULT="PASS"
      log "ARTIFACT_CACHE_RESULT=REUSED"
      return 0
    fi
    log "ARTIFACT_CACHE_STALE=removing mismatched verified cache"
    rm -f "$verified_marker" "$cache_tar"
  fi

  if [[ -f "$cache_tar" ]]; then
    PHASE2_STAGE_PHASE="VERIFY_BUNDLE_SHA256"
    log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
    local actual
    if ! dp2_run_with_heartbeat phase2_existing_bundle_sha256 "$cache_tar" -- \
        bash -c "actual=\$(sha256sum \"$cache_tar\" | awk '{print \$1}'); printf '%s' \"\$actual\" >\"${cache_tar}.actual\""
    then
      die "existing bundle sha256 failed"
    fi
    actual="$(cat "${cache_tar}.actual")"
    rm -f "${cache_tar}.actual"
    if [[ "${expected,,}" == "${actual,,}" ]]; then
      : >"$verified_marker"
      ARTIFACT_CACHE_RESULT="REUSED"
      ARTIFACT_CHECKSUM_RESULT="PASS"
      log "ARTIFACT_CACHE_RESULT=REUSED"
      return 0
    fi
    rm -f "$cache_tar"
  fi

  ARTIFACT_CACHE_RESULT="DOWNLOADED"
  if [[ -f "$cache_part" && -s "$cache_part" ]]; then
    ARTIFACT_CACHE_RESULT="RESUMED"
    mode="RESUME"
    log "ARTIFACT_CACHE_RESULT=RESUMED"
    if ! dp2_run_download_with_progress phase2_bundle_download "$mode" "$cache_part" "$bytes_total" \
        curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 30 --retry 5 --retry-delay 5 \
        --continue-at - -o "$cache_part" "$bundle_url"
    then
      log "RESUME_UNSUPPORTED=falling back to full download"
      rm -f "$cache_part"
      ARTIFACT_CACHE_RESULT="DOWNLOADED"
      mode="FULL"
      if ! dp2_run_download_with_progress phase2_bundle_download "$mode" "$cache_part" "$bytes_total" \
          curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 30 --retry 5 --retry-delay 5 \
          -o "$cache_part" "$bundle_url"
      then
        die "bundle download failed"
      fi
    fi
  else
    mode="FULL"
    log "ARTIFACT_CACHE_RESULT=DOWNLOADED"
    if ! dp2_run_download_with_progress phase2_bundle_download "$mode" "$cache_part" "$bytes_total" \
        curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 30 --retry 5 --retry-delay 5 \
        -o "$cache_part" "$bundle_url"
    then
      die "bundle download failed"
    fi
  fi
  [[ -s "$cache_part" ]] || die "empty bundle download"
  is_probably_html "$cache_part" && die "bundle looks like HTML"

  PHASE2_STAGE_PHASE="VERIFY_BUNDLE_SHA256"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  local actual fsize
  fsize="$(stat -c%s "$cache_part" 2>/dev/null || echo 0)"
  log "SHA256_FILE_SIZE_BYTES=${fsize}"
  if ! dp2_run_with_heartbeat phase2_downloaded_bundle_sha256 "$cache_part" -- \
      bash -c "actual=\$(sha256sum \"$cache_part\" | awk '{print \$1}'); printf '%s' \"\$actual\" >\"${cache_part}.actual\""
  then
    die "downloaded bundle sha256 failed"
  fi
  actual="$(cat "${cache_part}.actual")"
  rm -f "${cache_part}.actual"
  if [[ "${expected,,}" != "${actual,,}" ]]; then
    rm -f "$cache_part" "$verified_marker"
    die "bundle sha256 mismatch (cache discarded)"
  fi
  mv -f "$cache_part" "$cache_tar"
  : >"$verified_marker"
  ARTIFACT_CHECKSUM_RESULT="PASS"
  log "ARTIFACT_CHECKSUM_RESULT=PASS"
}

# Time readiness helpers (shared with bringup lifecycle hard gate).
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-phase2-time-readiness.sh"
# Staging completion contract (invalidate on mutation; PASS only after publish).
# shellcheck source=/dev/null
source "${_STAGE_LIB_DIR}/dp-phase2-staging-contract.sh"

# Retract a previously published runnable bringup controller so an interrupted
# re-stage cannot leave an apparently-ready path without a PASS contract.
retract_live_bringup_controller() {
  local reason="${1:-staging_mutation}"
  if [[ -e "$BRINGUP_SCRIPT" || -L "$BRINGUP_SCRIPT" ]]; then
    rm -f "$BRINGUP_SCRIPT"
    log "BRINGUP_CONTROLLER=RETRACTED path=${BRINGUP_SCRIPT} reason=${reason}"
  fi
  return 0
}

# Preserve verified vendor bringup out of the candidate tree before trim removes
# it (ARTIFACT_FILES intentionally excludes bringup; live controller is published
# only after FINAL_VALIDATION + prerequisite staging).
preserve_bringup_vendor_hold() {
  local src_dir="${1:-$NEW_ART}"
  [[ -n "$src_dir" && -d "$src_dir" ]] || die "bringup hold source missing"
  [[ -f "${src_dir}/bringup_py3_dp_after_os_upgrade.sh" ]] \
    || die "bringup vendor missing before hold"
  [[ -f "${src_dir}/bringup_py3_dp_after_os_upgrade.sh.sha1" ]] \
    || die "bringup vendor sha1 missing before hold"
  BRINGUP_HOLD="${src_dir}.bringup-hold.${RUN_ID:-$$}"
  rm -rf "$BRINGUP_HOLD"
  mkdir -p "$BRINGUP_HOLD"
  cp -a "${src_dir}/bringup_py3_dp_after_os_upgrade.sh" \
    "${BRINGUP_HOLD}/bringup_py3_dp_after_os_upgrade.sh"
  cp -a "${src_dir}/bringup_py3_dp_after_os_upgrade.sh.sha1" \
    "${BRINGUP_HOLD}/bringup_py3_dp_after_os_upgrade.sh.sha1"
  log "BRINGUP_VENDOR_HOLD=${BRINGUP_HOLD}"
}

emit_final_report() {
  cat <<EOF
MIN_SUPPORTED_SOURCE_DP_VERSION=${MIN_SUPPORTED_SOURCE_DP_VERSION}
SOURCE_DP_VERSION=${SOURCE_DP_VERSION}
SOURCE_DP_VERSION_RAW=${SOURCE_DP_VERSION_RAW}
SOURCE_DP_VERSION_ORIGIN=${SOURCE_DP_VERSION_ORIGIN}
SOURCE_DP_VERSION_CHECK=${SOURCE_DP_VERSION_CHECK}
TARGET_DP_VERSION=${TARGET_DP_VERSION}
PHASE2_ARTIFACT_VERSION=${PHASE2_ARTIFACT_VERSION}
TARGET_VERSION_COMPATIBILITY=${TARGET_VERSION_COMPATIBILITY}
AELLA_UID=${AELLA_UID}
AELLA_PRIMARY_GID=${AELLA_PRIMARY_GID}
AELLA_PRIMARY_GROUP=${AELLA_PRIMARY_GROUP}
AELLA_OWNERSHIP_CHECK=${AELLA_OWNERSHIP_CHECK}
ARTIFACT_CACHE_RESULT=${ARTIFACT_CACHE_RESULT}
ARTIFACT_CHECKSUM_RESULT=${ARTIFACT_CHECKSUM_RESULT}
PHASE2_STAGE_RESULT=${PHASE2_STAGE_RESULT}
ARTIFACT_STAGING_RESULT=${ARTIFACT_STAGING_RESULT:-${PHASE2_STAGE_RESULT}}
BRINGUP_READINESS_RESULT=${BRINGUP_READINESS_RESULT:-${BRINGUP_READY}}
PHASE2_REQUIRED_FREE_BYTES=${PHASE2_REQUIRED_FREE_BYTES}
PHASE2_AVAILABLE_FREE_BYTES=${PHASE2_AVAILABLE_FREE_BYTES}
PHASE2_ESTIMATED_PEAK_BYTES=${PHASE2_ESTIMATED_PEAK_BYTES}
PHASE2_DISK_PREFLIGHT=${PHASE2_DISK_PREFLIGHT}
POST_BRINGUP_MIGRATION=${POST_BRINGUP_MIGRATION:-}
REQUIRED_POST_BRINGUP_ACTION=${REQUIRED_POST_BRINGUP_ACTION:-}
CLUSTER_VALIDATION=PENDING
DP_UPGRADE_COMPLETE=NO
TIME_READINESS=${TIME_READINESS}
CLOCK_SKEW_SECONDS=${CLOCK_SKEW_SECONDS}
MAX_CLOCK_SKEW_SECONDS=${MAX_CLOCK_SKEW_SECONDS}
NTP_SOURCE_CLASS=${NTP_SOURCE_CLASS}
NTP_SELECTED_PEER=${NTP_SELECTED_PEER}
INTERNAL_NTP_REQUIREMENT=${INTERNAL_NTP_REQUIREMENT}
NTP_BRINGUP_READINESS=${NTP_BRINGUP_READINESS}
BRINGUP_READY=${BRINGUP_READY}
BRINGUP_EXECUTED=${BRINGUP_EXECUTED}
BRINGUP_VENDOR_COMPAT=${BRINGUP_VENDOR_COMPAT}
ARTIFACT_DIR=${ARTIFACT_DIR}
BRINGUP_SCRIPT=${BRINGUP_SCRIPT}
AELLA_CLI_AVAILABLE_BEFORE_BRINGUP=NOT_REQUIRED
AELLA_CLI_CHECK_EARLIEST_POINT=AFTER_BRINGUP_RESULT_PASS
EOF
  if [[ "$BRINGUP_READY" == "YES" ]] \
    && [[ "$TIME_READINESS" == "PASS_SYNCED" || "$TIME_READINESS" == "PASS_WITH_WARNING" ]]; then
    cat <<EOF
NEXT_COMMAND=sudo bash ${BRINGUP_SCRIPT} --version ${TARGET_DP_VERSION} --skip-download
NEXT_COMMAND_BEHAVIOR=START_DETACHED_WORKER_AND_ATTACH_MONITOR
NEXT_COMMAND_NOTE=Local/standalone DP command only. For multi-node clusters, use the per-master Menu 7 command with --worker-ips; this command alone does not prove worker upgrades. Run after TIME_READINESS=PASS_SYNCED|PASS_WITH_WARNING and snapshot confirmation. Default attaches a foreground monitor; use --detach to return after handoff. Do not check aella_cli until BRINGUP_RESULT=PASS.
EOF
  else
    cat <<EOF
NEXT_COMMAND=NOT_READY
NEXT_COMMAND_NOTE=Unverifiable time may still block bringup. Measured clock skew is warning-only and does not block Phase 2; staging does not execute bringup
EOF
  fi
}

stage_phase2_ubuntu_prerequisites() {
  local extras_base="${MIRROR_URL}/dp-phase2/${TARGET_DP_VERSION}/extras"
  local state_name="phase2-ubuntu-prerequisites.state"
  local identity_name="phase2-ubuntu-prerequisites.identity"
  local name="phase2-ubuntu-prerequisites.tar.gz"
  local state_url="${extras_base}/${state_name}"
  local identity_url="${extras_base}/${identity_name}"
  local url="${extras_base}/${name}"
  local dest="${ARTIFACT_DIR}/${name}"
  local state_dest="${ARTIFACT_DIR}/${state_name}"
  local identity_dest="${ARTIFACT_DIR}/${identity_name}"
  local tmp sha_url sha_dest required count build publication artifact_name sha
  local expected_id actual_id id_required id_count id_state_sha id_art_sha id_man_sha id_side_sha
  local id_target id_target_norm state_target state_target_norm
  local state_actual man_actual

  [[ -n "${EXPECTED_PREREQ_IDENTITY_SHA256:-}" ]] || {
    log "PHASE2_PREREQ_STAGE=FAIL reason=trusted_identity_missing"
    return 1
  }
  [[ "${EXPECTED_PREREQ_IDENTITY_SHA256}" =~ ^[0-9a-fA-F]{64}$ ]] || {
    log "PHASE2_PREREQ_STAGE=FAIL reason=trusted_identity_invalid"
    return 1
  }
  expected_id="${EXPECTED_PREREQ_IDENTITY_SHA256,,}"

  retract_staged_phase2_prereq_artifacts() {
    # Remove only the currently consumable prerequisite artifact set.
    rm -f "$dest" "${dest}.sha256" \
      "${ARTIFACT_DIR}/phase2-ubuntu-prerequisites.manifest.json"
  }

  # Authenticated identity is the root of trust. Fetch and pin-check it before
  # any attacker-controlled state/manifest/archive field is consumed.
  tmp="$(mktemp "${ARTIFACT_DIR}/.${identity_name}.XXXXXX")"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 15 --max-time 30 --retry 2 -o "$tmp" "$identity_url"; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_not_published"
    return 1
  fi
  if [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_empty"
    return 1
  fi
  actual_id="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "${actual_id,,}" != "$expected_id" ]]; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_pin_mismatch"
    return 1
  fi
  mv -f "$tmp" "$identity_dest"
  chown "${AELLA_UID}:${AELLA_PRIMARY_GID}" "$identity_dest" 2>/dev/null || true
  log "PHASE2_PREREQ_IDENTITY=PASS sha256=${actual_id}"

  id_required="$(awk -F= '$1=="PHASE2_PREREQ_REQUIRED"{print $2; exit}' "$identity_dest")"
  id_count="$(awk -F= '$1=="PHASE2_PREREQ_PACKAGE_COUNT"{print $2; exit}' "$identity_dest")"
  id_state_sha="$(awk -F= '$1=="PHASE2_PREREQ_STATE_SHA256"{print $2; exit}' "$identity_dest")"
  id_art_sha="$(awk -F= '$1=="PHASE2_PREREQ_ARTIFACT_SHA256"{print $2; exit}' "$identity_dest")"
  id_man_sha="$(awk -F= '$1=="PHASE2_PREREQ_MANIFEST_SHA256"{print $2; exit}' "$identity_dest")"
  id_side_sha="$(awk -F= '$1=="PHASE2_PREREQ_SIDECAR_SHA256"{print $2; exit}' "$identity_dest")"
  id_target="$(awk -F= '$1=="TARGET_DP_VERSION"{print $2; exit}' "$identity_dest")"
  build="$(awk -F= '$1=="PHASE2_PREREQ_BUILD"{print $2; exit}' "$identity_dest")"
  publication="$(awk -F= '$1=="PHASE2_PREREQ_PUBLICATION"{print $2; exit}' "$identity_dest")"

  # Bind trusted identity to the requested target before consuming HTTP metadata.
  if [[ -z "$id_target" ]]; then
    rm -f "$identity_dest"
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_target_missing"
    return 1
  fi
  id_target_norm="$(normalize_dp_version "$id_target" 2>/dev/null || true)"
  if [[ -z "$id_target_norm" || "$id_target_norm" != "$TARGET_DP_VERSION" ]]; then
    rm -f "$identity_dest"
    log "PHASE2_PREREQ_STAGE=FAIL reason=target_version_mismatch identity=${id_target} requested=${TARGET_DP_VERSION}"
    return 1
  fi

  if [[ "$build" != "PASS" ]]; then
    retract_staged_phase2_prereq_artifacts
    rm -f "$identity_dest"
    log "PHASE2_PREREQ_STAGE=FAIL reason=build_not_pass"
    return 1
  fi
  if [[ "$publication" != "PASS" ]]; then
    retract_staged_phase2_prereq_artifacts
    rm -f "$identity_dest"
    log "PHASE2_PREREQ_STAGE=FAIL reason=publication_not_pass"
    return 1
  fi
  if [[ -z "$id_count" || ! "$id_count" =~ ^[0-9]+$ ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_count_invalid"
    return 1
  fi
  if [[ ! "$id_state_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_state_sha_invalid"
    return 1
  fi

  tmp="$(mktemp "${ARTIFACT_DIR}/.${state_name}.XXXXXX")"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 15 --max-time 30 --retry 2 -o "$tmp" "$state_url"; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=state_not_published"
    return 1
  fi
  if [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=state_empty"
    return 1
  fi
  state_actual="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "${state_actual,,}" != "${id_state_sha,,}" ]]; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=state_identity_mismatch"
    return 1
  fi
  mv -f "$tmp" "$state_dest"
  chown "${AELLA_UID}:${AELLA_PRIMARY_GID}" "$state_dest" 2>/dev/null || true

  required="$(awk -F= '$1=="PHASE2_PREREQ_REQUIRED"{print $2; exit}' "$state_dest")"
  count="$(awk -F= '$1=="PHASE2_PREREQ_PACKAGE_COUNT"{print $2; exit}' "$state_dest")"
  artifact_name="$(awk -F= '$1=="PHASE2_PREREQ_ARTIFACT"{print $2; exit}' "$state_dest")"
  sha="$(awk -F= '$1=="PHASE2_PREREQ_SHA256"{print $2; exit}' "$state_dest")"
  state_target="$(awk -F= '$1=="TARGET_DP_VERSION"{print $2; exit}' "$state_dest")"
  if [[ -n "$state_target" ]]; then
    state_target_norm="$(normalize_dp_version "$state_target" 2>/dev/null || true)"
    if [[ -z "$state_target_norm" || "$state_target_norm" != "$TARGET_DP_VERSION" ]]; then
      log "PHASE2_PREREQ_STAGE=FAIL reason=target_version_mismatch state=${state_target} requested=${TARGET_DP_VERSION}"
      return 1
    fi
  fi
  if [[ "$required" != "$id_required" || "$count" != "$id_count" ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=state_identity_field_mismatch"
    return 1
  fi
  log "PHASE2_PREREQ_REQUIRED=${required:-unknown} PHASE2_PREREQ_PACKAGE_COUNT=${count:-unknown} PHASE2_PREREQ_BUILD=${build:-unknown} PHASE2_PREREQ_PUBLICATION=${publication:-unknown}"

  if [[ "$required" == "NO" ]]; then
    retract_staged_phase2_prereq_artifacts
    if [[ "$count" != "0" ]]; then
      log "PHASE2_PREREQ_STAGE=FAIL reason=count_nonzero_when_not_required"
      return 1
    fi
    log "PHASE2_PREREQ_STAGE=NOT_REQUIRED"
    return 0
  fi
  if [[ "$required" != "YES" ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=state_invalid required=${required}"
    return 1
  fi
  if [[ "$count" -le 0 ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=count_not_positive"
    return 1
  fi
  if [[ "$artifact_name" != "$name" ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=artifact_name_invalid"
    return 1
  fi
  if [[ ! "$id_art_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_artifact_sha_missing"
    return 1
  fi
  if [[ ! "$sha" =~ ^[0-9a-fA-F]{64}$ || "${sha,,}" != "${id_art_sha,,}" ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=state_artifact_sha_mismatch"
    return 1
  fi
  if [[ ! "$id_man_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_manifest_sha_missing"
    return 1
  fi
  if [[ -n "$id_side_sha" && "${id_side_sha,,}" != "${id_art_sha,,}" ]]; then
    log "PHASE2_PREREQ_STAGE=FAIL reason=identity_sidecar_mismatch"
    return 1
  fi

  # Reuse an already-staged authentic archive when digests still match.
  if [[ -f "$dest" && -f "${dest}.sha256" \
    && -f "${ARTIFACT_DIR}/phase2-ubuntu-prerequisites.manifest.json" ]]; then
    local reuse_ok=1 reuse_actual
    reuse_actual="$(sha256sum "$dest" | awk '{print $1}')"
    [[ "${reuse_actual,,}" == "${id_art_sha,,}" ]] || reuse_ok=0
    if [[ "$reuse_ok" -eq 1 ]]; then
      man_actual="$(sha256sum "${ARTIFACT_DIR}/phase2-ubuntu-prerequisites.manifest.json" | awk '{print $1}')"
      [[ "${man_actual,,}" == "${id_man_sha,,}" ]] || reuse_ok=0
    fi
    if [[ "$reuse_ok" -eq 1 ]]; then
      local side_actual
      side_actual="$(awk 'NF {print $1; exit}' "${dest}.sha256")"
      [[ "${side_actual,,}" == "${id_art_sha,,}" ]] || reuse_ok=0
    fi
    if [[ "$reuse_ok" -eq 1 ]]; then
      log "PHASE2_PREREQ_STAGE=PASS path=${dest} mode=reused"
      return 0
    fi
  fi

  tmp="$(mktemp "${ARTIFACT_DIR}/.${name}.XXXXXX")"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 15 --max-time 120 --retry 2 -o "$tmp" "$url"; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=artifact_http"
    return 1
  fi
  if [[ ! -s "$tmp" ]] \
    || head -c 256 "$tmp" | tr -d '\0' | grep -qiE '<!DOCTYPE[[:space:]]*html|<html[[:space:]]|<html>'; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=invalid_payload"
    return 1
  fi
  local actual
  actual="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "${actual,,}" != "${id_art_sha,,}" ]]; then
    rm -f "$tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=artifact_identity_mismatch"
    return 1
  fi
  sha_url="${url}.sha256"
  sha_dest="${dest}.sha256"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 15 --max-time 30 -o "${sha_dest}.tmp" "$sha_url"; then
    rm -f "$tmp" "${sha_dest}.tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=sha256_missing"
    return 1
  fi
  local expected
  expected="$(awk 'NF {print $1; exit}' "${sha_dest}.tmp")"
  if [[ -z "$expected" || "${expected,,}" != "${id_art_sha,,}" ]]; then
    rm -f "$tmp" "${sha_dest}.tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=sidecar_identity_mismatch"
    return 1
  fi
  mv -f "${sha_dest}.tmp" "$sha_dest"
  local manifest_dest="${ARTIFACT_DIR}/phase2-ubuntu-prerequisites.manifest.json"
  if ! curl "${DP_DOWNLOAD_CURL_OPTS[@]}" -fsSL --connect-timeout 15 --max-time 30 \
    -o "${manifest_dest}.tmp" \
    "${extras_base}/phase2-ubuntu-prerequisites.manifest.json"; then
    rm -f "$tmp" "$sha_dest" "${manifest_dest}.tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=manifest_http"
    return 1
  fi
  man_actual="$(sha256sum "${manifest_dest}.tmp" | awk '{print $1}')"
  if [[ "${man_actual,,}" != "${id_man_sha,,}" ]]; then
    rm -f "$tmp" "$sha_dest" "${manifest_dest}.tmp"
    log "PHASE2_PREREQ_STAGE=FAIL reason=manifest_identity_mismatch"
    return 1
  fi
  mv -f "${manifest_dest}.tmp" "$manifest_dest"
  mv -f "$tmp" "$dest"
  chown "${AELLA_UID}:${AELLA_PRIMARY_GID}" "$dest" 2>/dev/null || true
  chown "${AELLA_UID}:${AELLA_PRIMARY_GID}" "$sha_dest" 2>/dev/null || true
  chown "${AELLA_UID}:${AELLA_PRIMARY_GID}" "$manifest_dest" 2>/dev/null || true
  log "PHASE2_PREREQ_STAGE=PASS path=${dest}"
  return 0
}

install_bringup_lifecycle_wrapper() {
  PHASE2_STAGE_PHASE="PUBLISH_BRINGUP_CONTROLLER"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  BRINGUP_INSTALL_ATTEMPTED="YES"
  local wrapper_src vendor_src lib_dest vendor_dir helper_manifest_dest helper_manifest_sha
  vendor_dir="${BRINGUP_HOLD:-${STAGE_ROOT}}"
  [[ -n "$vendor_dir" && -d "$vendor_dir" ]] \
    || die "bringup vendor hold missing; cannot publish controller"
  vendor_src="${vendor_dir}/bringup_py3_dp_after_os_upgrade.sh"
  wrapper_src="$LIFECYCLE_WRAPPER_SRC"
  if [[ ! -f "$wrapper_src" ]]; then
    if ! _stage_fetch_helper_verified "$LIFECYCLE_WRAPPER_SRC" "bringup_py3_dp_lifecycle.sh"; then
      die "lifecycle wrapper missing and generation-verified download failed"
    fi
    wrapper_src="$LIFECYCLE_WRAPPER_SRC"
  fi

  install -o "$AELLA_UID" -g "$AELLA_PRIMARY_GID" -m 0755 \
    "$vendor_src" "$VENDOR_BRINGUP_INSTALLED"
  install -o "$AELLA_UID" -g "$AELLA_PRIMARY_GID" -m 0644 \
    "${vendor_dir}/bringup_py3_dp_after_os_upgrade.sh.sha1" \
    "${VENDOR_BRINGUP_INSTALLED}.sha1"
  verify_sha1_pair "$VENDOR_BRINGUP_INSTALLED" "${VENDOR_BRINGUP_INSTALLED}.sha1"

  install -o root -g root -m 0755 "$wrapper_src" "$BRINGUP_SCRIPT"
  # Install lifecycle libs beside offline evidence for worker re-exec
  lib_dest="/opt/aelladata/os-upgrade/offline/phase2-bringup/lib"
  if declare -F p2b_dir >/dev/null 2>&1; then
    helper_manifest_dest="$(p2b_dir)/${PHASE2_HELPER_GENERATION_MANIFEST_NAME}"
  else
    helper_manifest_dest="/opt/aelladata/os-upgrade/offline/phase2-bringup/${PHASE2_HELPER_GENERATION_MANIFEST_NAME}"
  fi
  mkdir -p "$lib_dest" "$(dirname "$helper_manifest_dest")"
  chmod 0700 "$(dirname "$lib_dest")" "$lib_dest" 2>/dev/null || true
  install -o root -g root -m 0600 \
    "${SCRIPT_DIR}/${PHASE2_HELPER_GENERATION_MANIFEST_NAME}" "$helper_manifest_dest"
  helper_manifest_sha="$(sha256sum "$helper_manifest_dest" | awk '{print tolower($1)}')"
  [[ "$helper_manifest_sha" == "$PHASE2_HELPER_GENERATION_SHA256" ]] \
    || die "PHASE2_HELPER_GENERATION=FAIL reason=installed_manifest_sha_mismatch"
  install -o root -g root -m 0600 \
    "${_STAGE_LIB_DIR}/dp-phase2-bringup-lifecycle.sh" \
    "${lib_dest}/dp-phase2-bringup-lifecycle.sh"
  # Also place lib next to wrapper for SCRIPT_DIR/lib resolution
  mkdir -p "${BRINGUP_DIR}/lib"
  install -o root -g root -m 0644 \
    "${_STAGE_LIB_DIR}/dp-phase2-bringup-lifecycle.sh" \
    "${BRINGUP_DIR}/lib/dp-phase2-bringup-lifecycle.sh"
  if [[ -f "${_STAGE_LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh" ]]; then
    install -o root -g root -m 0600 \
      "${_STAGE_LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh" \
      "${lib_dest}/dp-phase2-ubuntu-prerequisites.sh"
    install -o root -g root -m 0644 \
      "${_STAGE_LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh" \
      "${BRINGUP_DIR}/lib/dp-phase2-ubuntu-prerequisites.sh"
  fi
  # The staging contract hashes artifacts with this generation-verified helper.
  install -o root -g root -m 0600 "${_STAGE_LIB_DIR}/dp-phase2-operation-progress.sh" "${lib_dest}/dp-phase2-operation-progress.sh"
  install -o root -g root -m 0644 "${_STAGE_LIB_DIR}/dp-phase2-operation-progress.sh" "${BRINGUP_DIR}/lib/dp-phase2-operation-progress.sh"
  local _extra
  for _extra in dp-phase2-time-readiness.sh dp-phase2-staging-contract.sh \
    dp-phase2-post-bringup-migration.sh dp-phase2-cluster-validation.sh; do
    if [[ -f "${_STAGE_LIB_DIR}/${_extra}" ]]; then
      install -o root -g root -m 0600 "${_STAGE_LIB_DIR}/${_extra}" "${lib_dest}/${_extra}"
      install -o root -g root -m 0644 "${_STAGE_LIB_DIR}/${_extra}" "${BRINGUP_DIR}/lib/${_extra}"
    fi
  done

  local bu bg
  bu="$(stat -c '%u' "$VENDOR_BRINGUP_INSTALLED")"
  bg="$(stat -c '%g' "$VENDOR_BRINGUP_INSTALLED")"
  [[ "$bu" == "$AELLA_UID" && "$bg" == "$AELLA_PRIMARY_GID" ]] \
    || die "vendor bringup ownership mismatch uid=${bu} gid=${bg}"
  log "BRINGUP_LIFECYCLE_WRAPPER=INSTALLED path=${BRINGUP_SCRIPT}"
  log "BRINGUP_VENDOR_SCRIPT=${VENDOR_BRINGUP_INSTALLED}"
}

# Static compatibility check: installed vendor must accept the current
# --worker-password contract used by Menu 7 and the lifecycle wrapper.
# Never executes bringup.
verify_installed_bringup_vendor_compat() {
  local vendor="$VENDOR_BRINGUP_INSTALLED"
  local wrapper="$BRINGUP_SCRIPT"
  BRINGUP_VENDOR_COMPAT="FAIL"
  if [[ ! -f "$vendor" ]]; then
    log "BRINGUP_VENDOR_COMPAT=FAIL reason=vendor_missing"
    return 1
  fi
  if [[ ! -f "$wrapper" ]]; then
    log "BRINGUP_VENDOR_COMPAT=FAIL reason=wrapper_missing"
    return 1
  fi
  if ! grep -q -- '--worker-password' "$wrapper"; then
    log "BRINGUP_VENDOR_COMPAT=FAIL reason=wrapper_missing_worker_password"
    return 1
  fi
  if ! grep -q -- '--worker-password' "$vendor"; then
    log "BRINGUP_VENDOR_COMPAT=FAIL reason=vendor_missing_worker_password"
    return 1
  fi
  if ! grep -q 'WORKER_IPS requires --worker-password\|--worker-ips requires --worker-password\|--worker-ips/--standby requires --worker-password-file' "$vendor"; then
    log "BRINGUP_VENDOR_COMPAT=FAIL reason=vendor_missing_worker_password_validation"
    return 1
  fi
  if [[ "$LEGACY_PRODUCT_REPLACEMENT_REQUIRED" == "YES" ]]; then
    # The sealed vendor stays byte-for-byte intact. Its existing Python-stage
    # helper call arms the current generation's in-memory UVP postcondition.
    if ! python3 - "$vendor" <<'PY_VENDOR_TRANSITION'
import pathlib
import sys

text = pathlib.Path(sys.argv[1]).read_text()
def body(name):
    anchor = '\n' + name + '() {\n'
    if text.count(anchor) != 1:
        raise ValueError('function_anchor_' + name)
    return text.split(anchor, 1)[1].split('\n}\n', 1)[0]

try:
    python = body('install_python3')
    prerequisite = body('install_phase2_ubuntu_prerequisites')
    body('install_uvp')
    body('source_phase2_prereq_lib')
    hook = '    install_phase2_ubuntu_prerequisites || \\\n        die "PHASE2_PREREQ_INSTALL=FAIL critical Ubuntu prerequisites missing"'
    if python.count(hook) != 1:
        raise ValueError('python_prerequisite_hook')
    before = python.split(hook, 1)[0]
    if any(line.strip() and not line.lstrip().startswith(('#', 'log_phase '))
           for line in before.splitlines()):
        raise ValueError('python_hook_not_first')
    if '        dp2_install_phase2_ubuntu_prerequisites\n        return $?\n' not in prerequisite + '\n':
        raise ValueError('prerequisite_not_in_current_shell')
    main = body('main')
    calls = ['\n    install_python3\n', '\n    install_uvp\n', '\n    prepare_system\n']
    if any(main.count(call) != 1 for call in calls):
        raise ValueError('main_call_shape')
    positions = [main.index(call) for call in calls]
    if positions != sorted(positions):
        raise ValueError('main_call_order')
    start = '\n    download_artifacts\n'
    if main.count(start) != 1 or main.index(start) >= positions[0]:
        raise ValueError('main_download_order')
    critical = main.split(start, 1)[1].split(calls[-1], 1)[0]
    commands = [line.strip() for line in critical.splitlines()
                if line.strip() and not line.lstrip().startswith('#')]
    expected = ['install_python3', 'install_pip3_packages',
                'install_docker_containerd', 'load_local_images',
                'install_kubernetes', 'install_helm', 'install_uvp']
    # The approved 6.6.0 NTPSEC vendor release installs its daemon after UVP.
    # Admit only this explicit unconditional call, never arbitrary additions,
    # reordered installation, or conditional bypass of the legacy guard.
    if commands == expected + ['ensure_ntp_daemon']:
        body('ensure_ntp_daemon')  # unique vendor function must exist
    elif commands != expected:
        raise ValueError('conditional_or_unknown_install_sequence')
except ValueError as error:
    print('PRODUCT_TRANSITION_HOOK=UNSUPPORTED reason=' + str(error))
    sys.exit(1)
PY_VENDOR_TRANSITION
    then
      log "BRINGUP_VENDOR_COMPAT=FAIL reason=legacy_transition_hook_missing"
      return 1
    fi
  fi
  BRINGUP_VENDOR_COMPAT="PASS"
  log "BRINGUP_VENDOR_COMPAT=PASS"
  return 0
}

stage_main() {
  parse_args "$@"

  if [[ "$DIAGNOSE_SOURCE_VERSION" -eq 1 ]]; then
    diagnose_source_version_main
    return $?
  fi

  require_root
  require_noble
  PHASE2_HELPER_GENERATION_SHA256="$(sha256sum "${SCRIPT_DIR}/${PHASE2_HELPER_GENERATION_MANIFEST_NAME}" | awk '{print tolower($1)}')"
  [[ "$PHASE2_HELPER_GENERATION_SHA256" =~ ^[0-9a-f]{64}$ ]] \
    || die "PHASE2_HELPER_GENERATION=FAIL reason=manifest_sha_invalid"
  # Prove TARGET is not shadowed by os-release VERSION
  local os_version_field
  os_version_field="$(os_release_field VERSION)"
  [[ "$TARGET_DP_VERSION" != "$os_version_field" ]] || true
  [[ "$TARGET_DP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || die "TARGET_DP_VERSION corrupted after OS checks: ${TARGET_DP_VERSION}"

  # Acquire the staging lock before recovering any interrupted artifact
  # transaction. Recovery runs before disk-space gates so a stale previous
  # generation cannot strand tens of GiB and block a safe retry.
  RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
  CACHE_DIR="/opt/aelladata/.dp-phase2-cache/${TARGET_DP_VERSION}"
  acquire_stage_lock
  # Recovery can rename/remove live artifacts too. Hold the same lifecycle and
  # consumer locks through recovery, staging, commit and EXIT rollback/cleanup.
  # Mutual exclusion with a live bringup worker (and start-handoff parent):
  # fail closed before invalidating the contract or mutating artifacts/controller.
  if ! p2b_assert_staging_may_mutate_artifacts; then
    ARTIFACT_MUTATION_ATTEMPTED="NO"
    die "Phase 2 staging blocked: live bringup worker or lifecycle lock holds artifact trees (re-run staging after bringup completes or clears)"
  fi
  recover_interrupted_artifact_transaction \
    || die "Phase 2 artifact crash recovery failed; inspect retained .bak trees before retry"

  require_space
  resolve_aella_ownership
  require_os_upgrade_state
  require_dpkg_apt_clean
  require_no_active_os_upgrade

  # Source version MUST resolve before any bundle/cache/artifact mutation.
  resolve_source_dp_version
  evaluate_version_compatibility
  load_release_env_from_mirror
  prepare_phase2_aella_shell_recovery
  normalize_phase2_aella_login_shell

  ensure_verified_bundle
  require_phase2_dynamic_space

  # Extract verified bundle directly into the candidate artifact tree (NEW_ART).
  # Live ARTIFACT_DIR stays intact until atomic rename.
  ARTIFACT_MUTATION_ATTEMPTED="YES"
  # Invalidate prior PASS so bringup cannot launch against an in-progress/partial
  # restage. Retract live controller until this run publishes after success.
  if declare -F dp_phase2_invalidate_staging_contract >/dev/null 2>&1; then
    dp_phase2_invalidate_staging_contract "staging_mutation_start"
  fi
  retract_live_bringup_controller "staging_mutation_start"
  NEW_ART="${ARTIFACT_DIR}.new.${RUN_ID}"
  STAGE_ROOT="$NEW_ART"
  rm -rf "$NEW_ART"
  mkdir -p "$NEW_ART"
  local cache_tar="${CACHE_DIR}/bundle.tar"
  assert_safe_tar_list "$cache_tar"

  PHASE2_STAGE_PHASE="EXTRACT_BUNDLE"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  log "PHASE2_EXTRACT_LAYOUT=direct_into_candidate"
  if ! dp2_run_extract_with_progress phase2_tar_extract "$NEW_ART" -- \
      tar -xf "$cache_tar" -C "$NEW_ART"
  then
    die "bundle extraction failed"
  fi

  PHASE2_STAGE_PHASE="VERIFY_EXTRACTED_ARTIFACTS"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  local f
  for f in "${REQUIRED_BUNDLE_FILES[@]}"; do
    [[ -f "${NEW_ART}/${f}" ]] || die "missing extracted file ${f}"
    [[ -s "${NEW_ART}/${f}" ]] || die "zero-byte extracted file ${f}"
  done
  verify_sha1_pair "${NEW_ART}/aelladeb_py3_common.tar.gz" "${NEW_ART}/aelladeb_py3_common.tar.gz.sha1"
  verify_sha1_pair \
    "${NEW_ART}/aella-uvp-2404_${TARGET_DP_VERSION}ubuntu1_amd64.deb" \
    "${NEW_ART}/aella-uvp-2404_${TARGET_DP_VERSION}ubuntu1_amd64.deb.sha1"
  verify_sha1_pair "${NEW_ART}/bringup_py3_dp_after_os_upgrade.sh" "${NEW_ART}/bringup_py3_dp_after_os_upgrade.sh.sha1"
  verify_sha256_pair \
    "${NEW_ART}/images-${TARGET_DP_VERSION}.tar" \
    "${NEW_ART}/images-${TARGET_DP_VERSION}.tar.sha256"

  if [[ "$LEGACY_PRODUCT_REPLACEMENT_REQUIRED" == "YES" ]]; then
    local transition_status
    transition_status="$(dp2_legacy_product_transition_status_path)" \
      || die "legacy product transition requires the canonical package database"
    dp2_validate_product_replacement_artifact \
      "${NEW_ART}/aella-uvp-2404_${TARGET_DP_VERSION}ubuntu1_amd64.deb" \
      "$TARGET_DP_VERSION" "$transition_status" \
      || die "legacy product transition lacks a complete target replacement"
  fi

  # Hold verified vendor bringup before trim removes it from the candidate tree.
  # Runnable controller is published only after FINAL_VALIDATION + prerequisites.
  preserve_bringup_vendor_hold "$NEW_ART"

  PHASE2_STAGE_PHASE="TRIM_CANDIDATE_TO_ARTIFACTS"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  local keep_list="" entry base
  for f in "${ARTIFACT_FILES[@]}"; do
    keep_list="${keep_list}
${f}"
  done
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    base="$(basename "$entry")"
    if ! printf '%s\n' "$keep_list" | grep -Fxq "$base"; then
      rm -rf "${NEW_ART:?}/${base}"
    fi
  done < <(find "$NEW_ART" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null || ls -A "$NEW_ART")

  PHASE2_STAGE_PHASE="APPLY_OWNERSHIP"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  if ! dp2_run_with_heartbeat phase2_chown_artifacts "$NEW_ART" -- \
      chown -R "${AELLA_UID}:${AELLA_PRIMARY_GID}" "$NEW_ART"
  then
    die "artifact chown failed"
  fi

  PHASE2_STAGE_PHASE="FINAL_VALIDATION"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  if [[ ! -e "$ARTIFACT_DIR" ]]; then
    mv -f "$NEW_ART" "$ARTIFACT_DIR"
    NEW_ART=""
    ARTIFACT_PROMOTED=1
    ARTIFACT_BACKUP=""
    log "ARTIFACT_PROMOTION=PASS previous=NONE"
  else
    if [[ -d "$ARTIFACT_DIR" ]]; then
      local old_h new_h
      old_h="$(artifact_manifest_hash "$ARTIFACT_DIR" || true)"
      if ! dp2_run_with_heartbeat phase2_manifest_hash "$NEW_ART" -- \
          du -sb "$NEW_ART"
      then
        die "manifest precheck failed"
      fi
      new_h="$(artifact_manifest_hash "$NEW_ART" || true)"
      if [[ -n "$old_h" && -n "$new_h" && "$old_h" == "$new_h" ]]; then
        log "ARTIFACT_REUSE=PASS identical manifest"
        rm -rf "$NEW_ART"
        NEW_ART=""
      else
        local bak="${ARTIFACT_DIR}.bak.${RUN_ID}"
        if [[ -e "$bak" ]]; then
          die "backup path already exists: ${bak}"
        fi
        mv -f "$ARTIFACT_DIR" "$bak"
        ARTIFACT_BACKUP="$bak"
        ARTIFACT_PROMOTED=1
        if ! mv -f "$NEW_ART" "$ARTIFACT_DIR"; then
          if mv -f "$bak" "$ARTIFACT_DIR" 2>/dev/null; then
            ARTIFACT_BACKUP=""
            ARTIFACT_PROMOTED=0
            log "ARTIFACT_PROMOTION_ROLLBACK=PASS previous_restored=YES"
          else
            log "ARTIFACT_PROMOTION_ROLLBACK=FAIL backup=${bak}"
          fi
          die "artifact promotion failed; previous tree restore attempted"
        fi
        NEW_ART=""
        log "ARTIFACT_BACKUP=${bak}"
        log "ARTIFACT_PROMOTION=PASS previous_retained=YES"
      fi
    else
      die "${ARTIFACT_DIR} exists and is not a directory"
    fi
  fi

  # Re-verify final ownership on a sample artifact
  local sample="${ARTIFACT_DIR}/images-${TARGET_DP_VERSION}.tar"
  [[ -f "$sample" ]] || die "final artifact missing ${sample}"
  local bu bg
  bu="$(stat -c '%u' "$sample")"
  bg="$(stat -c '%g' "$sample")"
  [[ "$bu" == "$AELLA_UID" && "$bg" == "$AELLA_PRIMARY_GID" ]] \
    || die "artifact ownership mismatch uid=${bu} gid=${bg}"

  # Separate Phase 2 Ubuntu prerequisite artifact (not part of the 9 ACPS files).
  stage_phase2_ubuntu_prerequisites || die "PHASE2_PREREQ_STAGE=FAIL"

  # Publish runnable bringup controller only after artifacts + prereqs succeed.
  install_bringup_lifecycle_wrapper
  if ! verify_installed_bringup_vendor_compat; then
    BRINGUP_READY="NO"
    PHASE2_STAGE_RESULT="FAIL"
    log "BRINGUP_READY=NO"
    log "PHASE2_STAGE_RESULT=FAIL"
    retract_live_bringup_controller "vendor_compat_fail"
    if declare -F dp_phase2_invalidate_staging_contract >/dev/null 2>&1; then
      dp_phase2_invalidate_staging_contract "vendor_compat_fail"
    fi
    die "installed vendor bringup is incompatible with the current lifecycle contract"
  fi
  if [[ -n "$BRINGUP_HOLD" && -d "$BRINGUP_HOLD" ]]; then
    rm -rf "$BRINGUP_HOLD"
    BRINGUP_HOLD=""
  fi

  # Candidate already published or discarded; do not delete live ARTIFACT_DIR.
  STAGE_ROOT=""

  if [[ "$KEEP_CACHE" -eq 0 ]]; then
    rm -f "${CACHE_DIR}/bundle.tar" "${CACHE_DIR}/bundle.tar.part" \
      "${CACHE_DIR}/bundle.tar.sha256" "${CACHE_DIR}/VERIFIED"
    log "ARTIFACT_CACHE_CLEANUP=PASS"
  else
    log "ARTIFACT_CACHE_CLEANUP=SKIPPED (--keep-cache)"
  fi

  PHASE2_STAGE_PHASE="TIME_READINESS"
  log "PHASE2_STAGE_PHASE=${PHASE2_STAGE_PHASE}"
  # Persist trusted INTERNAL mirror URL for bringup-time HTTP-Date fallback.
  # Lifecycle wrapper is a separate process and does not inherit MIRROR_URL.
  if [[ -n "${MIRROR_URL:-}" ]] && declare -F dp_phase2_persist_time_ref_url >/dev/null 2>&1; then
    dp_phase2_persist_time_ref_url "$MIRROR_URL" \
      || log "WARNING: PHASE2_TIME_REF_URL_PERSIST=FAIL (HTTP-Date fallback may be unavailable at bringup)"
  fi
  check_ntp_bringup_readiness || true
  PHASE2_STAGE_RESULT="PASS"
  ARTIFACT_STAGING_RESULT="PASS"
  BRINGUP_READINESS_RESULT="${BRINGUP_READY}"
  BRINGUP_EXECUTED="NO"
  local mig
  mig="$(p2b_decide_post_bringup_migration "$SOURCE_DP_VERSION" "$TARGET_DP_VERSION")"
  if ! p2b_persist_post_bringup_migration_decision "$SOURCE_DP_VERSION" "$TARGET_DP_VERSION" "$mig"; then
    if [[ "$mig" == "REQUIRED" ]]; then
      PHASE2_STAGE_RESULT="FAIL"
      ARTIFACT_STAGING_RESULT="FAIL"
      POST_BRINGUP_MIGRATION="REQUIRED"
      REQUIRED_POST_BRINGUP_ACTION="YES"
      log "ERROR: POST_BRINGUP_MIGRATION_PERSIST=FAIL decision=REQUIRED"
      log "ERROR: DP_UPGRADE_COMPLETE=NO"
      log "ERROR: REMEDIATION=Ensure $(p2b_migration_env_path) is writable, then re-run staging so the required post-bringup migration decision is persisted. Do not treat bringup process PASS as upgrade complete. Do not auto-run upgrade_script.sh."
      retract_live_bringup_controller "migration_persist_fail"
      if declare -F dp_phase2_invalidate_staging_contract >/dev/null 2>&1; then
        dp_phase2_invalidate_staging_contract "migration_persist_fail"
      fi
      die "required post-bringup migration decision could not be persisted"
    fi
    log "WARNING: POST_BRINGUP_MIGRATION_PERSIST=FAIL decision=${mig} (non-required; continuing)"
  fi
  local artifact_tree_sha
  artifact_tree_sha="$(artifact_manifest_hash "$ARTIFACT_DIR" || true)"
  [[ "$artifact_tree_sha" =~ ^[0-9a-fA-F]{64}$ ]] \
    || die "PHASE2_ARTIFACT_TREE_IDENTITY=FAIL"
  if ! dp_phase2_persist_staging_contract \
    "$TARGET_DP_VERSION" \
    "$EXPECTED_BUNDLE_SHA256" \
    "$EXPECTED_PREREQ_IDENTITY_SHA256" \
    "$PHASE2_HELPER_GENERATION_SHA256" \
    "$artifact_tree_sha"; then
    PHASE2_STAGE_RESULT="FAIL"
    ARTIFACT_STAGING_RESULT="FAIL"
    retract_live_bringup_controller "staging_contract_persist_fail"
    die "authoritative Phase 2 staging contract could not be persisted"
  fi
  commit_promoted_artifact_tree
  emit_final_report
}

# Allow tests to source functions without executing main.
if [[ "${DP_PHASE2_STAGE_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

stage_main "$@"
