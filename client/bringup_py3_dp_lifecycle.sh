#!/usr/bin/env bash
# Lifecycle wrapper around vendor bringup_py3_dp_after_os_upgrade.sh.
# Default: start detached worker (SSH-safe) and attach foreground read-only monitor.
# --detach: return after verified handoff. --status/--diagnose: read-only.
set -euo pipefail
set +x

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P2B_WRAPPER_PATH="${SCRIPT_DIR}/${SCRIPT_NAME}"

# Resolve vendor script: prefer sibling .vendor.sh installed by stage-dp-phase2.
VENDOR_BRINGUP="${BRINGUP_VENDOR_SCRIPT:-}"
if [[ -z "$VENDOR_BRINGUP" ]]; then
  if [[ -f "${SCRIPT_DIR}/bringup_py3_dp_after_os_upgrade.vendor.sh" ]]; then
    VENDOR_BRINGUP="${SCRIPT_DIR}/bringup_py3_dp_after_os_upgrade.vendor.sh"
  elif [[ -f "${SCRIPT_DIR}/.bringup_vendor.sh" ]]; then
    VENDOR_BRINGUP="${SCRIPT_DIR}/.bringup_vendor.sh"
  else
    # When this file IS the vendor (legacy), refuse to recurse — require vendor sibling.
    VENDOR_BRINGUP=""
  fi
fi

LIB_DIR="${SCRIPT_DIR}/lib"
if [[ ! -f "${LIB_DIR}/dp-phase2-bringup-lifecycle.sh" ]]; then
  # stage installs libs under /opt or beside wrapper
  for cand in \
    /opt/aelladata/os-upgrade/offline/phase2-bringup/lib \
    "${SCRIPT_DIR}/../lib"
  do
    if [[ -f "${cand}/dp-phase2-bringup-lifecycle.sh" ]]; then
      LIB_DIR="$cand"
      break
    fi
  done
fi

# shellcheck source=/dev/null
source "${LIB_DIR}/dp-phase2-bringup-lifecycle.sh"
if [[ -f "${LIB_DIR}/dp-phase2-time-readiness.sh" ]]; then
  # shellcheck source=/dev/null
  source "${LIB_DIR}/dp-phase2-time-readiness.sh"
fi
# The staging gate needs prerequisite discovery both inside its validator and
# afterward when it verifies the persisted prerequisite identity. Source this
# in the parent lifecycle shell; sourcing it only from a command-substitution
# validator loses the helper functions when that subshell exits.
if [[ -f "${LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh" ]]; then
  # shellcheck source=/dev/null
  source "${LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh"
fi
if [[ -f "${LIB_DIR}/dp-phase2-staging-contract.sh" ]]; then
  # shellcheck source=/dev/null
  source "${LIB_DIR}/dp-phase2-staging-contract.sh"
fi
if [[ -f "${LIB_DIR}/dp-phase2-post-bringup-migration.sh" ]]; then
  # shellcheck source=/dev/null
  source "${LIB_DIR}/dp-phase2-post-bringup-migration.sh"
fi
if [[ -f "${LIB_DIR}/dp-phase2-cluster-validation.sh" ]]; then
  # shellcheck source=/dev/null
  source "${LIB_DIR}/dp-phase2-cluster-validation.sh"
fi

ATTACH_MONITOR=1
STATUS_ONLY=0
DIAGNOSE_ONLY=0
WORKER_MODE=0
RECORD_MIGRATION=""
RECORD_CLUSTER_VALIDATION=""
RUN_CLUSTER_VALIDATION=0
TARGET_VERSION=""
WORKER_PASSWORD_FILE=""
WORKER_PASSWORD_FILE_OWNED=NO
P2B_PASSWORD_OWNER_ID=""
PENDING_WORKER_PASSWORD=""
PROMPT_WORKER_PASSWORD=0
P2B_PASSWORD_HANDOFF_VERIFIED=NO
PASSTHRU=()

# Parent owns a lifecycle-created password until detached-worker handoff is
# verified. Marker write failure after the file exists must still delete it.
p2b_store_worker_password() {
  local pw="$1"
  local d f marker
  d="$(p2b_dir)"
  p2b_ensure_dir
  f="$(p2b_lifecycle_owned_worker_password_path)"
  marker="$(p2b_lifecycle_owned_worker_password_marker_path)"
  printf '%s' "$pw" | p2b_atomic_write "$f" || return 1
  WORKER_PASSWORD_FILE="$f"
  WORKER_PASSWORD_FILE_OWNED=YES
  P2B_PASSWORD_OWNER_ID="$(stat -Lc '%d:%i' "$f")" || return 1
  P2B_PASSWORD_HANDOFF_VERIFIED=NO
  p2b_install_parent_pre_handoff_trap
  if [[ "${P2B_TEST_FAIL_PASSWORD_OWNED_MARKER:-0}" == "1" ]]; then
    p2b_cleanup_lifecycle_owned_worker_password
    return 1
  fi
  if ! printf '%s\nOWNER_ID=%s\n' "$f" "$P2B_PASSWORD_OWNER_ID" | p2b_atomic_write "$marker"; then
    p2b_cleanup_lifecycle_owned_worker_password
    return 1
  fi
  return 0
}

# Lifecycle-owned interactive prompt. Creates the canonical owned password file
# (0600) and never leaves Menu 7 mktemp orphans under /var/lib/dp-phase2-bringup.
p2b_prompt_worker_password() {
  local pw=""
  if [[ ! -t 0 ]]; then
    echo "ERROR: --prompt-worker-password requires an interactive terminal" >&2
    return 1
  fi
  IFS= read -rsp 'Worker SSH password (aella): ' pw || return 1
  printf '\n' >&2
  if [[ -z "$pw" ]]; then
    echo "ERROR: empty worker password" >&2
    unset pw
    return 1
  fi
  p2b_store_worker_password "$pw"
  local rc=$?
  unset pw
  return "$rc"
}

p2b_append_worker_password_file_passthru() {
  [[ -n "${WORKER_PASSWORD_FILE:-}" ]] || return 0
  local i
  for ((i = 0; i < ${#PASSTHRU[@]}; i++)); do
    if [[ "${PASSTHRU[$i]}" == "--worker-password-file" ]]; then
      return 0
    fi
  done
  PASSTHRU+=("--worker-password-file" "$WORKER_PASSWORD_FILE")
}

# Materialize credentials only after lifecycle safety checks prove that this
# invocation will actually start a new worker. Parsing a retry command must
# never overwrite a credential used by an ambiguous live worker.
p2b_prepare_worker_credentials_for_start() {
  if [[ "${PROMPT_WORKER_PASSWORD:-0}" -eq 1 ]]; then
    p2b_prompt_worker_password || return 1
    PROMPT_WORKER_PASSWORD=0
  elif [[ -n "${PENDING_WORKER_PASSWORD:-}" ]]; then
    p2b_store_worker_password "$PENDING_WORKER_PASSWORD" || return 1
    PENDING_WORKER_PASSWORD=""
  fi
  p2b_append_worker_password_file_passthru
}

usage() {
  cat <<EOF
Usage: sudo bash ${SCRIPT_NAME} --version X.Y.Z [options] [-- vendor-args...]

Detached Phase 2 bringup with authoritative lifecycle state and foreground monitor.

Options:
  --version VER       Target DP version (required for start)
  --skip-download     Passed through to vendor bringup
  --worker-ips IPS    Passed through to vendor bringup
  --worker-password PW
                      Legacy: password migrated to a private lifecycle file
                      (not passed on argv). If PW begins with --, use
                      --worker-password=PW so it cannot be parsed as a
                      lifecycle control option.
  --worker-password-file PATH
                      Mode-0600 password file (production path; passed through).
                      Truly external paths are preserved by lifecycle cleanup.
  --prompt-worker-password
                      Lifecycle-owned interactive prompt; creates the canonical
                      owned password file and cleans it up after COMPLETED/FAILED
                      (or after verified worker exit). Preferred for Menu 7.
  --standby IPS       Passed through to vendor bringup
  --detach            Return immediately after verified worker handoff
  --status            Read-only lifecycle status
  --diagnose          Read-only diagnostics (status + log tail + markers)
  --record-post-bringup-migration PASS|FAIL
                      Record operator result of skipped-version schema migration
  --record-cluster-validation PASS|FAIL|PENDING
                      Record operator cluster readiness confirmation
  --validate-cluster  Emit aella_cli/kubectl/helm status surfaces (does not auto-PASS)
  --worker-mode       Internal: run as lifecycle worker (do not use interactively)
  -h, --help          Show help

Default interactive behavior:
  start detached worker (survives SSH disconnect) + attach read-only monitor.
  Ctrl+C stops the monitor only; the worker continues.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --version)
        TARGET_VERSION="${2:-}"
        [[ -n "$TARGET_VERSION" ]] || { echo "ERROR: --version requires a value" >&2; exit 1; }
        shift 2
        ;;
      --detach)
        ATTACH_MONITOR=0
        shift
        ;;
      --status)
        STATUS_ONLY=1
        shift
        ;;
      --diagnose)
        DIAGNOSE_ONLY=1
        shift
        ;;
      --record-post-bringup-migration)
        RECORD_MIGRATION="${2:-}"
        [[ -n "$RECORD_MIGRATION" ]] || { echo "ERROR: --record-post-bringup-migration requires PASS|FAIL" >&2; exit 1; }
        shift 2
        ;;
      --record-cluster-validation)
        RECORD_CLUSTER_VALIDATION="${2:-}"
        [[ -n "$RECORD_CLUSTER_VALIDATION" ]] || { echo "ERROR: --record-cluster-validation requires PASS|FAIL|PENDING" >&2; exit 1; }
        shift 2
        ;;
      --validate-cluster)
        RUN_CLUSTER_VALIDATION=1
        shift
        ;;
      --worker-mode|--lifecycle-worker)
        WORKER_MODE=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --worker-password=*)
        local worker_password_value="${1#*=}"
        if [[ -z "$worker_password_value" ]]; then
          echo "ERROR: --worker-password requires a value" >&2
          exit 1
        fi
        PENDING_WORKER_PASSWORD="$worker_password_value"
        PROMPT_WORKER_PASSWORD=0
        WORKER_PASSWORD_FILE=""
        WORKER_PASSWORD_FILE_OWNED=NO
        shift
        ;;
      --worker-password-file=*)
        WORKER_PASSWORD_FILE="${1#*=}"
        WORKER_PASSWORD_FILE_OWNED=NO
        PENDING_WORKER_PASSWORD=""
        PROMPT_WORKER_PASSWORD=0
        if [[ -z "$WORKER_PASSWORD_FILE" ]]; then
          echo "ERROR: --worker-password-file requires a path" >&2
          exit 1
        fi
        shift
        ;;
      --prompt-worker-password)
        PROMPT_WORKER_PASSWORD=1
        PENDING_WORKER_PASSWORD=""
        WORKER_PASSWORD_FILE=""
        WORKER_PASSWORD_FILE_OWNED=NO
        shift
        ;;
      --skip-download|--worker-ips|--worker-password|--worker-password-file|--dry-run|--standby)
        if [[ "$1" == "--worker-password" ]]; then
          if [[ $# -lt 2 || -z "${2:-}" || "$2" == --* ]]; then
            echo "ERROR: $1 requires a value (use --worker-password=VALUE when VALUE begins with --)" >&2
            exit 1
          fi
          PENDING_WORKER_PASSWORD="$2"
          PROMPT_WORKER_PASSWORD=0
          WORKER_PASSWORD_FILE=""
          WORKER_PASSWORD_FILE_OWNED=NO
          shift 2
        elif [[ "$1" == "--worker-password-file" ]]; then
          if [[ $# -lt 2 || -z "${2:-}" || "$2" == --* ]]; then
            echo "ERROR: $1 requires a path" >&2
            exit 1
          fi
          WORKER_PASSWORD_FILE="$2"
          WORKER_PASSWORD_FILE_OWNED=NO
          PENDING_WORKER_PASSWORD=""
          PROMPT_WORKER_PASSWORD=0
          shift 2
        elif [[ "$1" == "--worker-ips" || "$1" == "--standby" ]]; then
          if [[ $# -lt 2 || -z "${2:-}" || "$2" == --* ]]; then
            echo "ERROR: $1 requires a value" >&2
            exit 1
          fi
          PASSTHRU+=("$1" "$2")
          shift 2
        else
          PASSTHRU+=("$1")
          shift
        fi
        ;;
      *)
        PASSTHRU+=("$1")
        shift
        ;;
    esac
  done
}

print_diagnose() {
  p2b_print_status
  local d logf
  d="$(p2b_dir)"
  logf="${BRINGUP_LOG:-${PHASE2_BRINGUP_LOG_DEFAULT}}"
  echo "--- LIFECYCLE_FILES ---"
  ls -la "$d" 2>/dev/null | grep -v 'worker-password' || echo "LIFECYCLE_DIR_MISSING"
  echo "--- RESULT_ENV ---"
  if [[ -f "${d}/result.env" ]]; then
    cat "${d}/result.env"
  else
    echo "RESULT_ENV=MISSING"
  fi
  echo "--- COMPLETION_SENTINEL_FILE ---"
  if [[ -f "${d}/completion.sentinel" ]]; then
    cat "${d}/completion.sentinel"
  else
    echo "COMPLETION_SENTINEL_FILE=MISSING"
  fi
  echo "--- TERMINAL_MARKERS_CURRENT_RUN ---"
  if [[ -f "$logf" ]]; then
    # Exact markers only — never unanchored 'Bringup complete:' alone
    grep -nE '^(BRINGUP_TERMINAL_STATE=|BRINGUP_RESULT=|PHASE2_BRINGUP=COMPLETE|IMAGE_IMPORT_|ERROR|FAILED|FATAL|Traceback)' "$logf" \
      | tail -n 40 || true
  fi
  echo "--- LOG_TAIL ---"
  if [[ -f "$logf" ]]; then
    tail -n 40 "$logf" || true
  fi
  echo "--- EXPECTED_CLI_PATHS ---"
  local p
  for p in "${PHASE2_AELLA_CLI_CANDIDATES[@]}"; do
    if [[ -e "$p" ]]; then
      echo "CLI_CANDIDATE=${p} exists=YES"
    else
      echo "CLI_CANDIDATE=${p} exists=NO"
    fi
  done
  if command -v dpkg >/dev/null 2>&1; then
    echo "--- PACKAGE_STATUS ---"
    dpkg -l 'aella-uvp*' 2>/dev/null | tail -n 5 || echo "PACKAGE_STATUS=UNAVAILABLE"
  fi
  echo "DIAGNOSE_MUTATION=NO"
  echo "DIAGNOSE_SIGNALS_SENT=NO"
}

# Non-secret topology identity for idempotent reentry. Do not bind the SSH
# password, which can legitimately change without changing the cluster.
p2b_requested_topology_identity() {
  local workers="" standby="" i
  for ((i=0; i<${#PASSTHRU[@]}; i++)); do
    case "${PASSTHRU[$i]}" in
      --worker-ips)
        workers="${PASSTHRU[$((i+1))]:-}"
        ;;
      --standby)
        standby="${PASSTHRU[$((i+1))]:-}"
        ;;
      --worker-ips=*) workers="${PASSTHRU[$i]#*=}" ;;
      --standby=*) standby="${PASSTHRU[$i]#*=}" ;;
    esac
  done
  printf 'workers=%s;standby=%s' "$workers" "$standby"
}

start_or_monitor() {
  local d run_id pid logf started
  local requested_topology stored_topology
  d="$(p2b_dir)"
  logf="${PHASE2_BRINGUP_LOG_DEFAULT}"

  if [[ -z "$VENDOR_BRINGUP" || ! -f "$VENDOR_BRINGUP" ]]; then
    p2b_lifecycle_die "vendor bringup script not found (expected bringup_py3_dp_after_os_upgrade.vendor.sh beside wrapper)"
  fi

  if ! p2b_acquire_lock; then
    p2b_lifecycle_die "could not acquire bringup lifecycle lock"
  fi
  p2b_install_parent_pre_handoff_trap

  p2b_status_snapshot
  requested_topology="$(p2b_requested_topology_identity)"
  stored_topology="$(p2b_read_file "${d}/orchestration-topology")"
  local existing_target
  existing_target="$(p2b_read_file "${d}/target-version")"
  if [[ -n "$TARGET_VERSION" && -n "${BRINGUP_RUN_ID}" \
     && -n "$existing_target" && "$TARGET_VERSION" != "$existing_target" ]]; then
    printf '%s\n' "BRINGUP_RETRY_BLOCKED=YES" "ACTION=BLOCK_TARGET_MISMATCH" \
      "FAILURE_REASON=LIFECYCLE_TARGET_MISMATCH" \
      "REQUESTED_TARGET=${TARGET_VERSION}" "EXISTING_TARGET=${existing_target}"
    p2b_release_lock
    trap - EXIT
    return 1
  fi
  if [[ "${BRINGUP_STATE}" == "RUNNING" || "${BRINGUP_STATE}" == "STARTING" ]] \
    && [[ "${BRINGUP_WORKER_ALIVE}" == "YES" && "${BRINGUP_PROCESS_IDENTITY_MATCH}" == "YES" ]]; then
    echo "BRINGUP_ALREADY_RUNNING=YES"
    echo "ACTION=MONITOR_EXISTING"
    echo "BRINGUP_WORKER_PID=${BRINGUP_WORKER_PID}"
    echo "BRINGUP_RUN_ID=${BRINGUP_RUN_ID}"
    p2b_mark_password_handoff_verified
    p2b_release_lock
    if [[ "$ATTACH_MONITOR" -eq 1 ]]; then
      p2b_emit_handoff "${BRINGUP_RUN_ID}" "${BRINGUP_WORKER_PID}" "${BRINGUP_LOG}"
      p2b_monitor_loop "${BRINGUP_RUN_ID}"
      return $?
    fi
    return 0
  fi

  if p2b_current_run_completion_coherent; then
    # A completed vendor bringup is never silently reused for another worker
    # set. Legacy completions without a stored topology cannot prove equality.
    if [[ "$requested_topology" != "workers=;standby=" && "$requested_topology" != "$stored_topology" ]]; then
      echo "BRINGUP_RETRY_BLOCKED=YES"
      echo "ACTION=BLOCK_COMPLETED_TOPOLOGY_MISMATCH"
      echo "FAILURE_REASON=COMPLETED_TOPOLOGY_UNVERIFIED_OR_CHANGED"
      echo "NEXT_COMMAND=sudo bash ${P2B_WRAPPER_PATH} --validate-cluster"
      echo "OPERATOR_NOTE=Bringup is already completed. Changed/unverified worker routing requires an explicit reviewed recovery plan; this command did not rerun the vendor."
      p2b_release_lock
      trap - EXIT
      return 1
    fi
    echo "BRINGUP_ALREADY_COMPLETED=YES"
    p2b_print_status
    if p2b_discover_aella_cli; then
      echo "AELLA_CLI_AVAILABLE=YES"
      echo "AELLA_CLI_PATH=${AELLA_CLI_PATH}"
      echo "AELLA_CLI_READY=YES"
      # p2b_print_status already emitted current-run confirmation semantics.
      # Do not overwrite a verified completion with a hardcoded PENDING.
      echo "NEXT_COMMAND=sudo bash ${P2B_WRAPPER_PATH} --validate-cluster"
      echo "OPERATOR_NOTE=Bringup already completed; do not re-run bringup. Validate cluster, resume if paused, then record validation/migration as required."
    fi
    return 0
  fi

  # A live PID with failed identity verification is ambiguous: it may be
  # the real bringup worker with damaged/stale metadata. After coherent
  # completion has been handled above, never archive/overwrite lifecycle state
  # or launch a second bringup while an unverified persisted PID is still alive.
  if [[ "${BRINGUP_WORKER_ALIVE}" == "YES" && "${BRINGUP_PROCESS_IDENTITY_MATCH}" != "YES" ]]; then
    echo "BRINGUP_RETRY_BLOCKED=YES"
    echo "ACTION=BLOCK_LIVE_UNVERIFIED_WORKER"
    echo "BRINGUP_STATE=${BRINGUP_STATE}"
    echo "BRINGUP_RUN_ID=${BRINGUP_RUN_ID}"
    echo "BRINGUP_WORKER_PID=${BRINGUP_WORKER_PID}"
    echo "BRINGUP_WORKER_ALIVE=${BRINGUP_WORKER_ALIVE}"
    echo "BRINGUP_PROCESS_IDENTITY_MATCH=${BRINGUP_PROCESS_IDENTITY_MATCH}"
    echo "FAILURE_REASON=LIVE_WORKER_IDENTITY_MISMATCH"
    echo "NEXT_ACTION=sudo bash ${P2B_WRAPPER_PATH} --diagnose"
    p2b_release_lock
    trap - EXIT
    return 1
  fi

  if [[ "${BRINGUP_STATE}" == "FAILED" ]]; then
    if [[ "${BRINGUP_WORKER_ALIVE}" == "YES" && "${BRINGUP_PROCESS_IDENTITY_MATCH}" == "YES" ]]; then
      echo "BRINGUP_ALREADY_RUNNING=YES"
      echo "ACTION=MONITOR_EXISTING"
      echo "BRINGUP_WORKER_PID=${BRINGUP_WORKER_PID}"
      echo "BRINGUP_RUN_ID=${BRINGUP_RUN_ID}"
      p2b_mark_password_handoff_verified
      p2b_release_lock
      if [[ "$ATTACH_MONITOR" -eq 1 ]]; then
        p2b_emit_handoff "${BRINGUP_RUN_ID}" "${BRINGUP_WORKER_PID}" "${BRINGUP_LOG}"
        p2b_monitor_loop "${BRINGUP_RUN_ID}"
        return $?
      fi
      return 0
    fi
    echo "BRINGUP_PREVIOUS_FAILED=YES"
    echo "ACTION=RETRY"
    echo "BRINGUP_RETRY=YES"
    echo "BRINGUP_PREVIOUS_RUN_ID=${BRINGUP_RUN_ID}"
    p2b_archive_failed_run
    echo "BRINGUP_PREVIOUS_FAILED_ARCHIVED=$(p2b_dir)/previous-failed"
  fi

  [[ -n "$TARGET_VERSION" ]] || p2b_lifecycle_die "--version is required to start bringup"

  # Report time diagnostics before detaching. DNS/NTP warnings do not block;
  # missing or invalid helper contracts still fail closed.
  if declare -F p2b_emit_mtu_warning >/dev/null 2>&1; then
    p2b_emit_mtu_warning || true
  fi
  # Load INTERNAL mirror URL persisted by stage-dp-phase2 (separate process; no MIRROR_URL).
  if declare -F dp_phase2_load_time_ref_url >/dev/null 2>&1; then
    dp_phase2_load_time_ref_url || true
  fi
  if declare -F dp_phase2_bringup_time_gate >/dev/null 2>&1; then
    if ! dp_phase2_bringup_time_gate; then
      echo "BRINGUP_READINESS_RESULT=NO"
      echo "VENDOR_BRINGUP_EXECUTED=NO"
      echo "ARTIFACT_STAGING_RESULT=NOT_CHECKED_HERE"
      p2b_lifecycle_die "bringup blocked: TIME_READINESS=${TIME_READINESS:-UNKNOWN} (time diagnostic helper failed)"
    fi
  else
    p2b_lifecycle_die "bringup blocked: time readiness helper missing"
  fi
  echo "BRINGUP_TIME_GATE=PASS"
  echo "BRINGUP_READINESS_RESULT=YES"
  echo "TIME_READINESS=${TIME_READINESS}"

  # Hard gate: require authoritative Phase 2 staging PASS + consumable prereq
  # state (REQUIRED=YES or REQUIRED=NO). Do not launch the detached worker when
  # staging was interrupted after an early controller publish historically.
  if declare -F dp_phase2_bringup_staging_gate >/dev/null 2>&1; then
    if ! dp_phase2_bringup_staging_gate "$TARGET_VERSION"; then
      echo "BRINGUP_READINESS_RESULT=NO"
      echo "VENDOR_BRINGUP_EXECUTED=NO"
      p2b_lifecycle_die "bringup blocked: Phase 2 staging contract incomplete (re-run stage-dp-phase2.sh to PASS, then retry)"
    fi
  else
    p2b_lifecycle_die "bringup blocked: staging contract helper missing"
  fi
  echo "BRINGUP_STAGING_GATE=PASS"

  if ! p2b_prepare_worker_credentials_for_start; then
    p2b_lifecycle_die "could not prepare worker credentials"
  fi

  run_id="$(p2b_new_run_id)"
  started="$(p2b_utc_now)"
  p2b_ensure_dir
  # Install lifecycle libs for worker re-exec
  mkdir -p "${d}/lib"
  cp -a "${LIB_DIR}/dp-phase2-bringup-lifecycle.sh" "${d}/lib/" 2>/dev/null || true
  if [[ -f "${LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh" ]]; then
    cp -a "${LIB_DIR}/dp-phase2-ubuntu-prerequisites.sh" "${d}/lib/" 2>/dev/null || true
  fi
  local _extra
  for _extra in dp-phase2-time-readiness.sh dp-phase2-staging-contract.sh \
    dp-phase2-post-bringup-migration.sh dp-phase2-cluster-validation.sh; do
    if [[ -f "${LIB_DIR}/${_extra}" ]]; then
      cp -a "${LIB_DIR}/${_extra}" "${d}/lib/" 2>/dev/null || true
    fi
  done
  chmod 0700 "$d" "${d}/lib" 2>/dev/null || true

  printf '%s\n' "$run_id" | p2b_atomic_write "${d}/run-id"
  printf '%s\n' "$TARGET_VERSION" | p2b_atomic_write "${d}/target-version"
  printf '%s\n' "$requested_topology" | p2b_atomic_write "${d}/orchestration-topology"
  printf '%s\n' "$logf" | p2b_atomic_write "${d}/log-path"
  printf '%s\n' "$started" | p2b_atomic_write "${d}/started-at"
  rm -f "${d}/completed-at" "${d}/exit-code" "${d}/completion.sentinel" "${d}/result.env" \
    "${d}/worker.pid" "${d}/worker-start-ticks" "${d}/log-start-offset" 2>/dev/null || true
  p2b_write_state "STARTING"

  mkdir -p "$(dirname "$logf")" 2>/dev/null || true
  # Detach worker: new session, survives SSH. Worker re-enters this script with --worker-mode.
  if command -v setsid >/dev/null 2>&1; then
    setsid bash "$P2B_WRAPPER_PATH" --worker-mode --version "$TARGET_VERSION" "${PASSTHRU[@]}" \
      </dev/null >/dev/null 2>>"$logf" &
  else
    nohup bash "$P2B_WRAPPER_PATH" --worker-mode --version "$TARGET_VERSION" "${PASSTHRU[@]}" \
      </dev/null >/dev/null 2>>"$logf" &
  fi
  pid=$!
  # setsid background pid may be the setsid parent; wait briefly and re-read worker.pid
  sleep 1
  local recorded
  recorded="$(p2b_read_file "${d}/worker.pid")"
  if [[ -n "$recorded" ]]; then
    pid="$recorded"
  fi
  # Verify worker
  local tries=0
  while [[ "$tries" -lt 10 ]]; do
    if p2b_pid_alive_and_matches "$pid" "bringup"; then
      break
    fi
    recorded="$(p2b_read_file "${d}/worker.pid")"
    if [[ -n "$recorded" ]]; then
      pid="$recorded"
    fi
    sleep 0.5
    tries=$((tries + 1))
  done
  if ! p2b_pid_alive_and_matches "$pid" "bringup"; then
    # Worker may have written state already (fast fail)
    p2b_status_snapshot
    if [[ "${BRINGUP_STATE}" == "FAILED" || "${BRINGUP_STATE}" == "COMPLETED" ]]; then
      # Worker already reached a terminal state; its EXIT trap is authoritative
      # if it installed one. If it died before that, parent still owns cleanup.
      p2b_cleanup_pre_handoff_lifecycle_password
      p2b_release_lock
      trap - EXIT
      p2b_print_status
      return 1
    fi
    p2b_write_state "FAILED"
    p2b_lifecycle_die "BRINGUP_HANDOFF=FAIL worker pid not verified"
  fi

  # Publish the exact identity the parent just verified before declaring handoff
  # success or attaching the monitor. The detached worker republishes the same
  # identity at entry, but monitor correctness must not depend on how long its
  # worker-side readiness checks take.
  if ! p2b_publish_worker_identity "$pid"; then
    p2b_write_state "FAILED"
    p2b_lifecycle_die "BRINGUP_HANDOFF=FAIL worker identity publication failed"
  fi

  p2b_emit_handoff "$run_id" "$pid" "$logf"
  p2b_mark_password_handoff_verified
  p2b_release_lock

  if [[ "$ATTACH_MONITOR" -eq 0 ]]; then
    echo "BRINGUP_MONITOR_MODE=DETACHED"
    echo "BRINGUP_STATUS_COMMAND=sudo bash ${P2B_WRAPPER_PATH} --status"
    return 0
  fi

  # Noninteractive without TTY: detach message
  if [[ ! -t 0 && ! -t 1 ]]; then
    echo "BRINGUP_MONITOR_MODE=AUTO_DETACH_NONINTERACTIVE"
    echo "BRINGUP_STATUS_COMMAND=sudo bash ${P2B_WRAPPER_PATH} --status"
    return 0
  fi

  p2b_monitor_loop "$run_id"
}

p2b_try_auto_restore_local_aella_shell() {
  # Explicit operator PASS and coherent current-run completion are required.
  # Worker shells are never remotely changed by this controller.
  local bp=NO fields="" helper="/root/restore-aella-shell.sh"
  declare -F p2b_emit_completion_semantics >/dev/null 2>&1 || return 0
  p2b_status_snapshot || true
  if p2b_current_run_completion_coherent; then bp=YES; fi
  p2b_load_cluster_validation || true
  fields="$(p2b_emit_completion_semantics "$bp" "${CLUSTER_VALIDATION:-PENDING}")"
  printf "%s\n" "$fields"
  if ! grep -qx "DP_UPGRADE_COMPLETE=YES" <<<"$fields"; then
    echo "PHASE2_AELLA_SHELL_RESTORE=DEFERRED reason=upgrade_not_complete"
    return 0
  fi
  # Phase 1 writes a static MOTD fragment. Remove only that fragment after
  # the existing full-completion gate; never alter other login messages.
  local phase1_motd="/etc/motd.d/99-stellar-offline-upgrade"
  if rm -f -- "$phase1_motd"; then
    echo "PHASE2_MOTD_CLEANUP=PASS"
  else
    echo "PHASE2_MOTD_CLEANUP=WARN reason=local_remove_failed path=$phase1_motd" >&2
  fi
  if [[ -f "$helper" ]]; then
    if bash "$helper" --auto; then
      echo "PHASE2_AELLA_SHELL_RESTORE=AUTO_LOCAL_PASS"
    else
      echo "PHASE2_AELLA_SHELL_RESTORE=WARN reason=local_restore_failed command=$helper" >&2
    fi
  else
    echo "PHASE2_AELLA_SHELL_RESTORE=MANUAL_REQUIRED reason=legacy_staging_missing_helper"
  fi
  echo "PHASE2_WORKER_SHELL_RESTORE=MANUAL_PER_NODE command=sudo_${helper}_--restore"
}

main() {
  parse_args "$@"

  if [[ "$STATUS_ONLY" -eq 1 ]]; then
    p2b_print_status
    exit 0
  fi
  if [[ "$DIAGNOSE_ONLY" -eq 1 ]]; then
    print_diagnose
    exit 0
  fi
  if [[ -n "$RECORD_MIGRATION" ]]; then
    declare -F p2b_record_post_bringup_migration >/dev/null 2>&1 \
      || p2b_lifecycle_die "post-bringup migration helper missing"
    p2b_record_post_bringup_migration "$RECORD_MIGRATION" || exit $?
    p2b_try_auto_restore_local_aella_shell
    exit 0
  fi
  if [[ -n "$RECORD_CLUSTER_VALIDATION" ]]; then
    declare -F p2b_record_cluster_validation >/dev/null 2>&1 \
      || p2b_lifecycle_die "cluster validation helper missing"
    p2b_record_cluster_validation "$RECORD_CLUSTER_VALIDATION" || exit $?
    p2b_try_auto_restore_local_aella_shell
    exit 0
  fi
  if [[ "$RUN_CLUSTER_VALIDATION" -eq 1 ]]; then
    declare -F p2b_run_cluster_validation_surface >/dev/null 2>&1 \
      || p2b_lifecycle_die "cluster validation helper missing"
    p2b_run_cluster_validation_surface
    exit $?
  fi

  if [[ "$WORKER_MODE" -eq 1 ]]; then
    p2b_resolve_lifecycle_password_ownership
    p2b_install_parent_pre_handoff_trap
    [[ -n "$VENDOR_BRINGUP" && -f "$VENDOR_BRINGUP" ]] \
      || p2b_lifecycle_die "vendor bringup missing in worker mode"
    # Re-add a consumed --worker-password-file for the vendor invocation.
    p2b_append_worker_password_file_passthru
    # Filter passthru: drop our meta flags already consumed
    p2b_worker_main "$VENDOR_BRINGUP" --version "$TARGET_VERSION" "${PASSTHRU[@]}"
    exit $?
  fi

  [[ "${EUID}" -eq 0 || "${PHASE2_BRINGUP_ALLOW_NONROOT:-0}" == "1" ]] \
    || p2b_lifecycle_die "must run as root"

  # Default attach monitor for interactive; honor --detach
  if [[ ! -t 0 || ! -t 1 ]]; then
    # noninteractive may auto-detach unless explicitly attaching
    :
  fi

  start_or_monitor
}

# Lib-only for tests
if [[ "${DP_PHASE2_BRINGUP_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

main "$@"
