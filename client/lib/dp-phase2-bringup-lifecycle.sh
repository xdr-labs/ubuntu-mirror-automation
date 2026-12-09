#!/usr/bin/env bash
# Phase 2 bringup lifecycle state — authoritative run identity, completion sentinel.
# shellcheck shell=bash
# Never treat instructional "Bringup complete:" text as completion.

PHASE2_BRINGUP_DIR_DEFAULT="${PHASE2_BRINGUP_DIR_DEFAULT:-/opt/aelladata/os-upgrade/offline/phase2-bringup}"
PHASE2_BRINGUP_LOG_DEFAULT="${PHASE2_BRINGUP_LOG_DEFAULT:-/var/log/aella/aella_py3_bringup.log}"
PHASE2_BRINGUP_MONITOR_SECONDS="${PHASE2_BRINGUP_MONITOR_SECONDS:-30}"
PHASE2_BRINGUP_STARTING_GRACE_SECONDS="${PHASE2_BRINGUP_STARTING_GRACE_SECONDS:-15}"

# Known aella_cli paths (bounded discovery — never full filesystem scan)
PHASE2_AELLA_CLI_CANDIDATES=(
  /usr/bin/aella_cli
  /usr/local/bin/aella_cli
  /opt/aella/bin/aella_cli
  /opt/aelladata/bin/aella_cli
)

p2b_dir() {
  printf '%s' "${PHASE2_BRINGUP_DIR:-${PHASE2_BRINGUP_DIR_DEFAULT}}"
}

p2b_ensure_dir() {
  local d
  d="$(p2b_dir)"
  mkdir -p "$d"
  chmod 0700 "$d" 2>/dev/null || true
  if [[ "$(id -u)" -eq 0 ]]; then
    chown root:root "$d" 2>/dev/null || true
  fi
}

p2b_atomic_write() {
  local dest="$1"
  local parent tmp
  parent="$(dirname "$dest")"
  mkdir -p "$parent"
  chmod 0700 "$parent" 2>/dev/null || true
  tmp="${dest}.tmp.$$.${RANDOM:-0}"
  cat >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  if [[ "$(id -u)" -eq 0 ]]; then
    chown root:root "$tmp" 2>/dev/null || true
  fi
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
  chmod 0600 "$dest" 2>/dev/null || true
  return 0
}

# Canonical lifecycle-owned password path. External --worker-password-file
# paths are never this file.
p2b_lifecycle_owned_worker_password_path() {
  printf '%s/worker-password' "$(p2b_dir)"
}

p2b_lifecycle_owned_worker_password_marker_path() {
  printf '%s/worker-password.owned' "$(p2b_dir)"
}

# Delete only the lifecycle-owned worker password copy. Never delete an
# externally supplied --worker-password-file path. Idempotent if absent.
p2b_cleanup_lifecycle_owned_worker_password() {
  # Ownership is invocation-local, not inferred from another run's marker.
  # Bind cleanup to the exact file created/adopted by this parent or worker;
  # an old process must never remove a replacement credential for a new run.
  [[ "${WORKER_PASSWORD_FILE_OWNED:-NO}" == "YES" ]] || return 0
  local f marker marked current_id marker_id
  f="$(p2b_lifecycle_owned_worker_password_path)"
  marker="$(p2b_lifecycle_owned_worker_password_marker_path)"
  [[ "${WORKER_PASSWORD_FILE:-}" == "$f" && -n "${P2B_PASSWORD_OWNER_ID:-}" ]] || return 0
  marked="$(p2b_read_file "$marker" 2>/dev/null || true)"
  [[ -z "$marked" || "$marked" == "$f" ]] || return 0
  marker_id="$(sed -n 's/^OWNER_ID=//p' "$marker" 2>/dev/null | head -1 || true)"
  [[ -z "$marker_id" || "$marker_id" == "$P2B_PASSWORD_OWNER_ID" ]] || return 0
  current_id="$(stat -Lc '%d:%i' "$f" 2>/dev/null || true)"
  if [[ "$current_id" == "$P2B_PASSWORD_OWNER_ID" ]]; then
    rm -f "$f" "$marker" 2>/dev/null || true
  elif [[ -z "$current_id" && "$marker_id" == "$P2B_PASSWORD_OWNER_ID" ]]; then
    rm -f "$marker" 2>/dev/null || true
  fi
  return 0
}

# Parent/pre-start cleanup. After verified detached-worker handoff this is a
# no-op so a foreground monitor Ctrl+C or parent exit cannot steal the
# credential from a still-running worker. The worker EXIT trap remains the
# post-handoff authority.
p2b_cleanup_pre_handoff_lifecycle_password() {
  if [[ "${P2B_PASSWORD_HANDOFF_VERIFIED:-NO}" == "YES" ]]; then
    return 0
  fi
  p2b_cleanup_lifecycle_owned_worker_password
}

p2b_parent_exit_cleanup() {
  p2b_cleanup_pre_handoff_lifecycle_password
  p2b_release_lock
}

p2b_install_parent_pre_handoff_trap() {
  if [[ "${P2B_PASSWORD_HANDOFF_VERIFIED:-NO}" == "YES" ]]; then
    return 0
  fi
  # Sourced lib-only tests keep their own EXIT traps.
  if [[ "${DP_PHASE2_BRINGUP_LIB_ONLY:-0}" == "1" ]]; then
    return 0
  fi
  trap 'p2b_parent_exit_cleanup' EXIT
}

p2b_mark_password_handoff_verified() {
  P2B_PASSWORD_HANDOFF_VERIFIED=YES
  if [[ "${DP_PHASE2_BRINGUP_LIB_ONLY:-0}" != "1" ]]; then
    trap - EXIT
  fi
}

p2b_lifecycle_die() {
  echo "ERROR: $*" >&2
  p2b_cleanup_pre_handoff_lifecycle_password
  p2b_release_lock
  if [[ "${DP_PHASE2_BRINGUP_LIB_ONLY:-0}" != "1" ]]; then
    trap - EXIT
  fi
  exit 1
}

p2b_resolve_lifecycle_password_ownership() {
  local f marker marked
  f="$(p2b_lifecycle_owned_worker_password_path)"
  marker="$(p2b_lifecycle_owned_worker_password_marker_path)"
  marked="$(p2b_read_file "$marker" 2>/dev/null || true)"
  WORKER_PASSWORD_FILE_OWNED=NO
  P2B_PASSWORD_OWNER_ID=""
  if [[ "${WORKER_PASSWORD_FILE:-}" == "$f" && -f "$f" ]] \
    && [[ -z "$marked" || "$marked" == "$f" ]]; then
    P2B_PASSWORD_OWNER_ID="$(stat -Lc '%d:%i' "$f" 2>/dev/null || true)"
    [[ -n "$P2B_PASSWORD_OWNER_ID" ]] && WORKER_PASSWORD_FILE_OWNED=YES
  fi
  return 0
}

p2b_read_file() {
  local f="$1"
  [[ -f "$f" ]] || { printf ''; return 0; }
  tr -d '\r' <"$f" | head -1 | tr -d '\n'
}

p2b_utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

p2b_new_run_id() {
  date -u +%Y%m%dT%H%M%SZ-$$-${RANDOM:-0}
}

p2b_starting_grace_seconds() {
  local raw="${PHASE2_BRINGUP_STARTING_GRACE_SECONDS:-15}"
  local normalized=""
  if [[ "$raw" =~ ^[0-9]+$ ]]; then
    normalized="$raw"
    # Bash arithmetic treats leading-zero integers as octal. Normalize the
    # operator-facing decimal setting as text before any numeric comparison.
    while [[ "${#normalized}" -gt 1 && "$normalized" == 0* ]]; do
      normalized="${normalized#0}"
    done
    # Bound arithmetic width so a hostile/mistyped environment value cannot
    # overflow the later integer comparison. Invalid values use the safe default.
    if [[ "${#normalized}" -le 6 ]]; then
      printf '%s' "$normalized"
      return 0
    fi
  fi
  printf '15'
}

p2b_canonical_utc_epoch() {
  local raw="${1:-}" epoch="" normalized=""
  # Lifecycle timestamps are written by p2b_utc_now(). Never let GNU date
  # relative expressions such as "now" or "15 seconds ago" become durable
  # identity evidence, because re-evaluating them would reset age on every read.
  [[ "$raw" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  epoch="$(date -u -d "$raw" +%s 2>/dev/null || true)"
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  normalized="$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
  [[ "$normalized" == "$raw" ]] || return 1
  printf '%s' "$epoch"
}

# Validate PID identity: cmdline must contain expected token; reject pgrep self-match.
p2b_pid_alive_and_matches() {
  local pid="$1"
  local expect_token="${2:-bringup}"
  local cmdline start_file recorded_start proc_start
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  [[ -d "/proc/${pid}" ]] || return 1
  cmdline="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
  [[ -n "$cmdline" ]] || return 1
  # Reject diagnostic tools matching themselves
  case "$cmdline" in
    *pgrep*|*pidof*" ${expect_token}"*) return 1 ;;
  esac
  case "$cmdline" in
    *"${expect_token}"*) ;;
    *) return 1 ;;
  esac
  start_file="$(p2b_dir)/worker-start-ticks"
  recorded_start="$(p2b_read_file "$start_file")"
  if [[ -z "$recorded_start" ]]; then
    recorded_start="$(p2b_read_file "$(p2b_dir)/worker-start-time")"
  fi
  if [[ -n "$recorded_start" && -r "/proc/${pid}/stat" ]]; then
    # Field 22 is starttime (clock ticks); soft check only when recorded.
    proc_start="$(awk '{print $22}' "/proc/${pid}/stat" 2>/dev/null || true)"
    if [[ -n "$proc_start" && -n "$recorded_start" && "$recorded_start" =~ ^[0-9]+$ ]]; then
      # Allow equality match of recorded starttime tick when present.
      if [[ "$proc_start" != "$recorded_start" ]]; then
        # Also accept if recorded value was epoch seconds (legacy) — skip hard fail.
        if [[ "$recorded_start" -gt 1000000000 ]]; then
          :
        else
          return 1
        fi
      fi
    fi
  fi
  return 0
}

p2b_publish_worker_identity() {
  local pid="${1:-$$}" start_tick=""
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  [[ -r "/proc/${pid}/stat" ]] || return 1
  start_tick="$(awk '{print $22}' "/proc/${pid}/stat" 2>/dev/null || true)"
  [[ "$start_tick" =~ ^[0-9]+$ ]] || return 1
  # Publish the identity anchor first and the PID last. Consumers read
  # worker.pid as the commit marker, so pid-present always implies the matching
  # start-tick record has already been durably published.
  printf '%s\n' "$start_tick" | p2b_atomic_write "$(p2b_dir)/worker-start-ticks" || return 1
  printf '%s\n' "$pid" | p2b_atomic_write "$(p2b_dir)/worker.pid" || return 1
  return 0
}

p2b_read_state() {
  p2b_read_file "$(p2b_dir)/state"
}

p2b_write_state() {
  local st="$1"
  p2b_ensure_dir
  printf '%s\n' "$st" | p2b_atomic_write "$(p2b_dir)/state"
}

p2b_write_result_env() {
  local run_id="$1" worker_pid="$2" target="$3" started="$4" completed="$5"
  local exit_code="$6" result="$7" terminal="$8" log_path="$9"
  p2b_ensure_dir
  {
    echo "BRINGUP_TERMINAL_STATE=${terminal}"
    echo "BRINGUP_RESULT=${result}"
    echo "BRINGUP_RUN_ID=${run_id}"
    echo "BRINGUP_WORKER_PID=${worker_pid}"
    echo "BRINGUP_TARGET_VERSION=${target}"
    echo "BRINGUP_STARTED_AT=${started}"
    echo "BRINGUP_COMPLETED_AT=${completed}"
    echo "BRINGUP_EXIT_CODE=${exit_code}"
    echo "BRINGUP_LOG_PATH=${log_path}"
    echo "BRINGUP_COMPLETION_SENTINEL=$([ "$terminal" = "COMPLETED" ] && echo PASS || echo FAIL)"
  } | p2b_atomic_write "$(p2b_dir)/result.env"
}

# Deterministic FAILED lifecycle artifacts. Does not return.
p2b_fail_run() {
  local d="$1"
  local run_id="$2"
  local worker_pid="$3"
  local target="$4"
  local started="$5"
  local logf="$6"
  local rc="$7"
  local reason="$8"
  local completed
  completed="$(p2b_utc_now)"
  printf '%s\n' "$rc" | p2b_atomic_write "${d}/exit-code"
  printf '%s\n' "$completed" | p2b_atomic_write "${d}/completed-at"
  {
    echo "BRINGUP_TERMINAL_STATE=FAILED"
    echo "BRINGUP_RESULT=FAIL"
    echo "FAILURE_REASON=${reason}"
    echo "BRINGUP_EXIT_CODE=${rc}"
    echo "BRINGUP_RUN_ID=${run_id}"
    echo "BRINGUP_COMPLETION_SENTINEL=FAIL"
  } | p2b_atomic_write "${d}/completion.sentinel"
  p2b_write_result_env "$run_id" "$worker_pid" "$target" "$started" "$completed" "$rc" "FAIL" "FAILED" "$logf"
  p2b_write_state "FAILED"
  p2b_cleanup_lifecycle_owned_worker_password
  exit "$rc"
}

p2b_read_log_start_offset() {
  local off
  off="$(p2b_read_file "$(p2b_dir)/log-start-offset")"
  if [[ ! "$off" =~ ^[0-9]+$ ]]; then
    printf '0'
    return 0
  fi
  printf '%s' "$off"
}

p2b_current_run_log_marker_line() {
  local run_id="${1:-}"
  [[ -n "$run_id" ]] || run_id="$(p2b_read_file "$(p2b_dir)/run-id")"
  printf 'PHASE2_LIFECYCLE_RUN_BEGIN run_id=%s' "$run_id"
}

p2b_write_current_run_log_marker() {
  local logf="$1"
  local run_id="${2:-}"
  local line
  [[ -n "$run_id" ]] || run_id="$(p2b_read_file "$(p2b_dir)/run-id")"
  if [[ -z "$logf" || -z "$run_id" ]]; then
    return 1
  fi
  if [[ ! "$run_id" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    return 1
  fi
  mkdir -p "$(dirname "$logf")" 2>/dev/null || true
  line="$(p2b_current_run_log_marker_line "$run_id")"
  printf '%s\n' "$line" >>"$logf" || return 1
}

# Offset-scoped bytes only. Does not prove current-run identity.
# Never loads the whole file into memory.
# Return codes:
#   0  offset-scoped view streamed (may be empty if offset==size)
#   1  log file missing
#   2  truncation/rotation: recorded offset is past current size
p2b_current_run_log_offset_stream() {
  local logf="$1"
  local offset="${2:-}"
  local size
  if [[ -z "$offset" ]]; then
    offset="$(p2b_read_log_start_offset)"
  fi
  if [[ ! -f "$logf" ]]; then
    return 1
  fi
  if [[ ! "$offset" =~ ^[0-9]+$ ]]; then
    return 2
  fi
  size="$(wc -c <"$logf" | tr -d ' ')"
  if [[ ! "$size" =~ ^[0-9]+$ ]]; then
    return 2
  fi
  if [[ "$offset" -gt "$size" ]]; then
    return 2
  fi
  # GNU tail -c +N is 1-based: skip the first `offset` bytes.
  tail -c "+$((offset + 1))" "$logf"
  return 0
}

# Drain stdin while searching. grep -q / head close the pipe on the first match
# and can SIGPIPE a still-writing producer; under pipefail that becomes a
# false FAIL on valid current-run evidence. These consumers always read to EOF.
p2b_stdin_has_exact_line() {
  awk -v m="$1" '$0 == m { found = 1 } END { exit found ? 0 : 1 }'
}

p2b_stdin_has_ere() {
  awk -v pat="$1" '$0 ~ pat { found = 1 } END { exit found ? 0 : 1 }'
}

# Current-run evidence is valid only when the active run-id marker exists in
# the offset-scoped stream. Historical pre-offset bytes are never searched.
# Return codes:
#   0  current run-id marker present in scoped stream
#   1  log file missing
#   2  truncation/rotation or invalid offset
#   3  marker missing or belongs to a different run-id
p2b_current_run_log_identity_valid() {
  local logf="$1"
  local run_id="${2:-}"
  local offset="${3:-}"
  local marker prev_e=0 stream_rc=0 grep_rc=0
  [[ -n "$run_id" ]] || run_id="$(p2b_read_file "$(p2b_dir)/run-id")"
  if [[ ! -f "$logf" ]]; then
    return 1
  fi
  if [[ -z "$run_id" || ! "$run_id" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    return 3
  fi
  marker="$(p2b_current_run_log_marker_line "$run_id")"
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_current_run_log_offset_stream "$logf" "$offset" >/dev/null
  stream_rc=$?
  if [[ "$stream_rc" -ne 0 ]]; then
    [[ "$prev_e" -eq 1 ]] && set -e
    return "$stream_rc"
  fi
  p2b_current_run_log_offset_stream "$logf" "$offset" | p2b_stdin_has_exact_line "$marker"
  grep_rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e
  if [[ "$grep_rc" -eq 0 ]]; then
    return 0
  fi
  return 3
}

# Stream current-run log bytes only when offset arithmetic and run identity
# are both valid. Never loads the whole file into memory.
# Return codes:
#   0  current-run view streamed
#   1  log file missing
#   2  current-run evidence invalid (truncation/rotation/missing or wrong marker)
p2b_current_run_log_stream() {
  local logf="$1"
  local offset="${2:-}"
  local ident_rc=0 prev_e=0
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_current_run_log_identity_valid "$logf" "" "$offset"
  ident_rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e
  if [[ "$ident_rc" -ne 0 ]]; then
    if [[ "$ident_rc" -eq 1 ]]; then
      return 1
    fi
    return 2
  fi
  p2b_current_run_log_offset_stream "$logf" "$offset"
  return 0
}

# Return codes:
#   0  pattern found in a valid current-run stream
#   1  valid current-run stream, pattern absent
#   2  current-run stream invalid (never treat as pattern-absent)
p2b_current_run_log_contains() {
  local logf="$1"
  local pattern="$2"
  local prev_e=0 stream_rc=0 grep_rc=0
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_current_run_log_stream "$logf" >/dev/null
  stream_rc=$?
  if [[ "$stream_rc" -ne 0 ]]; then
    [[ "$prev_e" -eq 1 ]] && set -e
    # Missing/truncated/wrong-run evidence is invalid, not "pattern absent".
    return 2
  fi
  p2b_current_run_log_stream "$logf" | p2b_stdin_has_ere "$pattern"
  grep_rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e
  if [[ "$grep_rc" -eq 0 ]]; then
    return 0
  fi
  if [[ "$grep_rc" -eq 1 ]]; then
    return 1
  fi
  return 2
}

# Probe current-run identity. Return codes match p2b_current_run_log_stream:
#   0 valid, nonzero invalid. Callers must not treat nonzero as success.
p2b_require_current_run_log_identity() {
  local logf="$1"
  local prev_e=0 ident_rc=0
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_current_run_log_stream "$logf" >/dev/null
  ident_rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e
  return "$ident_rc"
}

# Exact anchored vendor completion line for current run context (optional corroboration).
# Does NOT accept instructional text. Pattern: timestamped "Bringup complete:" at line start
# after optional spaces, not preceded by instructional keywords on same line.
p2b_log_has_anchored_completion() {
  local logf="$1"
  local run_started_epoch="${2:-0}"
  local stream_rc=0 prev_e=0
  [[ -f "$logf" ]] || return 1
  # Prefer machine-readable PHASE2_BRINGUP=COMPLETE written by post notice — still not
  # sufficient alone; lifecycle sentinel is authoritative. This is corroboration only.
  # Historical log bytes before log-start-offset are ignored.
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_current_run_log_stream "$logf" >/dev/null
  stream_rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e
  if [[ "$stream_rc" -ne 0 ]]; then
    return 1
  fi
  p2b_current_run_log_stream "$logf" | awk -v since="$run_started_epoch" '
    /^[[:space:]]*\[[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9:.]+\][[:space:]]+Bringup complete:/ { found=1 }
    /^[[:space:]]*Bringup complete:[[:space:]]/ {
      # Reject lines that are clearly instructional
      if ($0 ~ /Completes when|run this command|when installation completes|Wait until|shows:/) next
      if ($0 ~ /IMPORTANT|Do NOT|NEXT_COMMAND/) next
      found=1
    }
    END { exit found ? 0 : 1 }
  ' 2>/dev/null
}

p2b_discover_aella_cli() {
  local p
  AELLA_CLI_PATH=""
  AELLA_CLI_AVAILABLE="NO"
  # Clean login-compatible PATH check
  if command -v aella_cli >/dev/null 2>&1; then
    AELLA_CLI_PATH="$(command -v aella_cli)"
    AELLA_CLI_AVAILABLE="YES"
    return 0
  fi
  for p in "${PHASE2_AELLA_CLI_CANDIDATES[@]}"; do
    if [[ -x "$p" ]]; then
      AELLA_CLI_PATH="$p"
      AELLA_CLI_AVAILABLE="YES"
      return 0
    fi
  done
  return 1
}

# Stream observability text for the active lifecycle run only when run
# identity metadata exists. A missing/invalid current-run marker must not fall
# back to the whole persistent log, because that can leak stale progress from a
# previous bringup. Legacy/unit contexts with no lifecycle identity still read
# the whole log for backwards compatibility.
p2b_observability_log_stream() {
  local logf="$1"
  local d run_id offset_file
  d="$(p2b_dir)"
  run_id="$(p2b_read_file "${d}/run-id")"
  offset_file="${d}/log-start-offset"
  if [[ -n "$run_id" || -f "$offset_file" ]]; then
    [[ -n "$run_id" && -f "$offset_file" ]] || return 2
    p2b_current_run_log_stream "$logf"
    return $?
  fi
  [[ -f "$logf" ]] || return 1
  cat "$logf"
}

# Observability only: these fields never authorize completion or remote actions.
# Remote vendor lines are prefixed with [worker-ip]; an unprefixed line is local.
p2b_log_target() {
  P2B_LOG_TARGET=LOCAL
  if [[ "$1" =~ \[([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\] ]]; then
    P2B_LOG_TARGET="${BASH_REMATCH[1]}"
  fi
}

p2b_parse_image_import_progress() {
  local logf="${1:-${PHASE2_BRINGUP_LOG_DEFAULT}}"
  IMAGE_IMPORT_STATE=UNKNOWN
  IMAGE_IMPORT_PROGRESS=""
  IMAGE_IMPORT_NAMESPACE=""
  IMAGE_IMPORT_TARGET=LOCAL
  IMAGE_IMPORT_RESULTS=""
  [[ -f "$logf" ]] || return 1
  local line scoped_log ns="" key result rc progress_token
  local -A results=()
  local -a order=()
  scoped_log="$(mktemp)"
  if ! p2b_observability_log_stream "$logf" >"$scoped_log"; then
    rm -f "$scoped_log"
    return 2
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ (^|[[:space:]])IMAGE_IMPORT_(START|PROGRESS|END|COMPLETE|FAILED)([[:space:]]|$) ]] || continue
    local event="${BASH_REMATCH[2]}"
    p2b_log_target "$line"
    if [[ "$line" =~ namespace=([^[:space:]]+) ]]; then
      ns="${BASH_REMATCH[1]}"
    else
      ns="${IMAGE_IMPORT_NAMESPACE:-UNKNOWN}"
    fi
    # Never render arbitrary log text as a machine-readable namespace.
    [[ "$ns" =~ ^[A-Za-z0-9_.-]+$ ]] || ns=UNKNOWN
    key="${P2B_LOG_TARGET}/${ns}"
    if [[ -z "${results[$key]+present}" ]]; then order+=("$key"); fi
    if [[ "$IMAGE_IMPORT_NAMESPACE" != "$ns" || "$IMAGE_IMPORT_TARGET" != "$P2B_LOG_TARGET" ]]; then
      IMAGE_IMPORT_PROGRESS=""
    fi
    IMAGE_IMPORT_NAMESPACE="$ns"
    IMAGE_IMPORT_TARGET="$P2B_LOG_TARGET"
    case "$event" in
      START|PROGRESS)
        IMAGE_IMPORT_STATE=RUNNING
        result=RUNNING; rc=UNKNOWN
        [[ "$event" == START ]] && IMAGE_IMPORT_PROGRESS=""
        if [[ "$event" == PROGRESS ]]; then
          IMAGE_IMPORT_PROGRESS=""
          if [[ "$line" =~ progress=([^[:space:]]+) ]]; then
            progress_token="${BASH_REMATCH[1]}"
            # No generic percent matching: cpu=37.5% is not import progress.
            if [[ "$progress_token" =~ ^[0-9]+%?$ ]]; then
              IMAGE_IMPORT_PROGRESS="$progress_token"
            fi
          fi
        fi
        ;;
      END|COMPLETE|FAILED)
        IMAGE_IMPORT_PROGRESS=""
        rc=UNKNOWN; result=UNKNOWN; IMAGE_IMPORT_STATE=UNKNOWN
        if [[ "$line" =~ rc=([0-9]+)($|[[:space:]]) ]]; then rc="${BASH_REMATCH[1]}"; fi
        if [[ "$event" == FAILED || ( "$rc" != UNKNOWN && "$rc" != 0 ) ]]; then
          result=FAIL; IMAGE_IMPORT_STATE=FAILED
        elif [[ "$event" == COMPLETE || "$rc" == 0 ]]; then
          result=PASS; rc=0; IMAGE_IMPORT_STATE=DONE
        fi
        ;;
    esac
    results[$key]="IMAGE_IMPORT_RESULT target=${P2B_LOG_TARGET} namespace=${ns} result=${result} exit_code=${rc}"
  done <"$scoped_log"
  rm -f "$scoped_log"
  for key in "${order[@]}"; do
    IMAGE_IMPORT_RESULTS+="${results[$key]}"$'\n'
  done
  return 0
}

p2b_current_phase_from_log() {
  local logf="${1:-${PHASE2_BRINGUP_LOG_DEFAULT}}"
  CURRENT_PHASE=UNKNOWN
  CURRENT_OPERATION=UNKNOWN
  CURRENT_TARGET=LOCAL
  [[ -f "$logf" ]] || return 1
  local line phase event scoped_log=""
  scoped_log="$(mktemp)"
  if ! p2b_observability_log_stream "$logf" >"$scoped_log"; then
    rm -f "$scoped_log"
    return 2
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    p2b_log_target "$line"
    if [[ "$line" =~ PHASE:[[:space:]]+(.+) ]]; then
      phase="${BASH_REMATCH[1]}"
      CURRENT_TARGET="$P2B_LOG_TARGET"
      case "$phase" in
        Pre-flight*|Pre-Upgrade*) CURRENT_PHASE=PREFLIGHT; CURRENT_OPERATION=preflight ;;
        Download*) CURRENT_PHASE=ARTIFACTS; CURRENT_OPERATION=download_artifacts ;;
        Install\ Python*) CURRENT_PHASE=PYTHON; CURRENT_OPERATION=install_python3 ;;
        Install\ pip*) CURRENT_PHASE=PYTHON; CURRENT_OPERATION=install_python_packages ;;
        Install\ Docker*) CURRENT_PHASE=DOCKER; CURRENT_OPERATION=install_docker ;;
        Load\ Local\ Image*) CURRENT_PHASE=LOAD_IMAGES; CURRENT_OPERATION=load_images ;;
        Install\ Kubernetes*) CURRENT_PHASE=KUBERNETES; CURRENT_OPERATION=install_kubernetes ;;
        Install\ Helm*) CURRENT_PHASE=HELM; CURRENT_OPERATION=install_helm ;;
        Install\ UVP*) CURRENT_PHASE=UVP; CURRENT_OPERATION=install_uvp ;;
        System\ Preparation*) CURRENT_PHASE=SYSTEM_PREPARATION; CURRENT_OPERATION=prepare_system ;;
        Start\ Aella*) CURRENT_PHASE=SERVICES; CURRENT_OPERATION=start_services ;;
        Initialize\ Kubernetes*) CURRENT_PHASE=KUBERNETES; CURRENT_OPERATION=initialize_master ;;
        Deploy\ K8s*) CURRENT_PHASE=KUBERNETES; CURRENT_OPERATION=deploy_services ;;
        Install\ elasticdump*) CURRENT_PHASE=ELASTICDUMP; CURRENT_OPERATION=install_elasticdump ;;
        Comprehensive\ Validation*) CURRENT_PHASE=VALIDATION; CURRENT_OPERATION=validate_host ;;
        Orchestrate\ Worker*) CURRENT_PHASE=WORKER_DEPLOYMENT; CURRENT_OPERATION=orchestrate_workers ;;
        Join\ K8s*) CURRENT_PHASE=WORKER_JOIN; CURRENT_OPERATION=join_cluster ;;
        Wait\ for\ aella_cli*) CURRENT_PHASE=SERVICE_READINESS; CURRENT_OPERATION=wait_for_services ;;
        *) CURRENT_PHASE=VENDOR_PHASE; CURRENT_OPERATION=unmapped_vendor_phase ;;
      esac
    elif [[ "$line" =~ Deploying\ worker:[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]]; then
      CURRENT_TARGET="${BASH_REMATCH[1]}"
      CURRENT_PHASE=WORKER_DEPLOYMENT; CURRENT_OPERATION=deploy_worker
    elif [[ "$line" =~ Waiting\ for\ master\ token\ API ]]; then
      CURRENT_TARGET="$P2B_LOG_TARGET"
      CURRENT_PHASE=MASTER_API; CURRENT_OPERATION=wait_for_master_api
    elif [[ "$line" =~ (^|[[:space:]])IMAGE_IMPORT_(START|PROGRESS|END|COMPLETE|FAILED)([[:space:]]|$) ]]; then
      event="${BASH_REMATCH[2]}"
      CURRENT_TARGET="$P2B_LOG_TARGET"
      if [[ "$event" == FAILED ]] || { [[ "$line" =~ rc=([0-9]+)($|[[:space:]]) ]] && [[ "${BASH_REMATCH[1]}" != 0 ]]; }; then
        CURRENT_PHASE=IMAGE_IMPORT_FAILED; CURRENT_OPERATION=image_import_failed
      else
        case "$event" in
          START|PROGRESS) CURRENT_PHASE=IMAGE_IMPORT; CURRENT_OPERATION=image_import ;;
          COMPLETE) CURRENT_PHASE=IMAGE_IMPORT_COMPLETE; CURRENT_OPERATION=image_import_complete ;;
          END) CURRENT_PHASE=POST_IMAGE_IMPORT; CURRENT_OPERATION=image_import_end ;;
        esac
      fi
    elif [[ "$line" =~ Installing\ Docker|Install\ Docker ]]; then
      CURRENT_TARGET="$P2B_LOG_TARGET"
      CURRENT_PHASE=DOCKER; CURRENT_OPERATION=install_docker
    elif [[ "$line" =~ ^[[:space:]]*(\[[^]]*\][[:space:]]*)*(load_local_images|Loading[[:space:]]images)([[:space:]]|$) ]]; then
      CURRENT_TARGET="$P2B_LOG_TARGET"
      CURRENT_PHASE=LOAD_IMAGES; CURRENT_OPERATION=load_images
    fi
  done <"$scoped_log"
  rm -f "$scoped_log"
}

# Read process names only (never arguments, credentials or tokens). ps failure
# is observational UNKNOWN, never a bringup failure or a reason to kill it.
p2b_child_process_names() {
  local pid="${1:-}"
  [[ "$pid" =~ ^[0-9]+$ ]] || { printf UNKNOWN; return 0; }
  ps -eo pid=,ppid=,comm= 2>/dev/null | awk -v root="$pid" '
    { parent[$1]=$2; name[$1]=$3 }
    END {
      for (p in parent) {
        q=p
        for (depth=0; depth<32 && q in parent && q!=root; depth++) q=parent[q]
        if (q==root && p!=root && name[p] !~ /^(ps|awk)$/ && count<6) {
          gsub(/[^a-zA-Z0-9_.-]/, "_", name[p])
          out=out (out ? "," : "") name[p]; count++
        }
      }
      print out ? out : "UNKNOWN"
    }' || printf 'UNKNOWN\n'
}

p2b_status_snapshot() {
  local d pid state run_id started logf alive="NO" identity="NO"
  local result_file result_run_id result_terminal="NO" sentinel="NOT_PRESENT" exit_code="" elapsed=""
  local result_env="" terminal_state=""
  d="$(p2b_dir)"
  state="$(p2b_read_state)"
  [[ -n "$state" ]] || state="NOT_STARTED"
  run_id="$(p2b_read_file "${d}/run-id")"
  pid="$(p2b_read_file "${d}/worker.pid")"
  started="$(p2b_read_file "${d}/started-at")"
  logf="$(p2b_read_file "${d}/log-path")"
  [[ -n "$logf" ]] || logf="${PHASE2_BRINGUP_LOG_DEFAULT}"
  result_file="${d}/result.env"
  exit_code="$(p2b_read_file "${d}/exit-code")"

  if [[ -n "$pid" ]] && p2b_pid_alive_and_matches "$pid" "bringup"; then
    alive="YES"
    identity="YES"
  elif [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    alive="YES"
    identity="NO"
  fi

  if [[ -f "$result_file" ]]; then
    result_run_id="$(grep -E '^BRINGUP_RUN_ID=' "$result_file" 2>/dev/null | head -1 | cut -d= -f2-)"
    # A terminal result belongs only to the active lifecycle run.  A retained
    # result from a previous run must never make the new run look complete.
    if [[ -n "$run_id" && "$result_run_id" != "$run_id" ]]; then
      result_run_id=""
    fi
  fi
  if [[ -f "$result_file" && -n "${result_run_id:-}" ]]; then
    if grep -qE '^BRINGUP_TERMINAL_STATE=(COMPLETED|FAILED)$' "$result_file" 2>/dev/null; then
      result_terminal="YES"
    fi
    terminal_state="$(grep -E '^BRINGUP_TERMINAL_STATE=' "$result_file" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    result_env="$(grep -E '^BRINGUP_RESULT=' "$result_file" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    if grep -qE '^BRINGUP_COMPLETION_SENTINEL=PASS$' "$result_file" 2>/dev/null; then
      sentinel="PASS"
    elif grep -qE '^BRINGUP_COMPLETION_SENTINEL=' "$result_file" 2>/dev/null; then
      sentinel="$(grep -E '^BRINGUP_COMPLETION_SENTINEL=' "$result_file" | head -1 | cut -d= -f2-)"
    fi
    if [[ -z "$exit_code" ]]; then
      exit_code="$(grep -E '^BRINGUP_EXIT_CODE=' "$result_file" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    fi
  fi

  if [[ -n "$started" ]]; then
    local start_epoch now_epoch
    start_epoch="$(p2b_canonical_utc_epoch "$started" 2>/dev/null || true)"
    now_epoch="$(date -u +%s)"
    if [[ "$start_epoch" =~ ^[0-9]+$ ]]; then
      elapsed=$((now_epoch - start_epoch))
    fi
  fi

  # Stale PID detection. A no-PID STARTING state is legitimate only during the
  # short parent/worker handoff window. If that state outlives the bounded grace,
  # or its age cannot be verified, fail closed instead of reporting IN_PROGRESS
  # forever after a starter crash. Once a PID is published, both STARTING and
  # RUNNING remain fail-closed on dead/mismatched process identity.
  if [[ "$state" == "RUNNING" ]]; then
    if [[ "$alive" != "YES" || "$identity" != "YES" ]]; then
      if [[ "$result_terminal" != "YES" ]]; then
        state="STALE_OR_UNKNOWN"
      fi
    fi
  elif [[ "$state" == "STARTING" ]]; then
    if [[ -n "$pid" ]]; then
      if [[ "$alive" != "YES" || "$identity" != "YES" ]]; then
        if [[ "$result_terminal" != "YES" ]]; then
          state="STALE_OR_UNKNOWN"
        fi
      fi
    elif [[ "$result_terminal" != "YES" ]]; then
      local starting_grace
      starting_grace="$(p2b_starting_grace_seconds)"
      if [[ ! "${elapsed:-}" =~ ^[0-9]+$ ]] || [[ "$elapsed" -gt "$starting_grace" ]]; then
        state="STALE_OR_UNKNOWN"
      fi
    fi
  fi

  p2b_parse_image_import_progress "$logf" || true
  p2b_current_phase_from_log "$logf" || true

  AELLA_CLI_AVAILABLE="NOT_CHECKED"
  AELLA_CLI_PATH=""
  if [[ "$state" == "COMPLETED" ]] || [[ "$sentinel" == "PASS" ]]; then
    p2b_discover_aella_cli || true
  fi

  BRINGUP_STATE="$state"
  BRINGUP_RUN_ID="$run_id"
  BRINGUP_WORKER_PID="$pid"
  BRINGUP_WORKER_ALIVE="$alive"
  BRINGUP_PROCESS_IDENTITY_MATCH="$identity"
  BRINGUP_STARTED_AT="$started"
  BRINGUP_ELAPSED_SECONDS="${elapsed:-}"
  BRINGUP_COMPLETION_SENTINEL="$sentinel"
  BRINGUP_EXIT_CODE="$exit_code"
  BRINGUP_TERMINAL_STATE="${terminal_state:-}"
  BRINGUP_RESULT_ENV="${result_env:-}"
  BRINGUP_LOG="$logf"
}

# A lifecycle PASS requires a coherent current-run terminal record. A persisted
# state=COMPLETED file is not sufficient by itself.
p2b_current_run_completion_coherent() {
  [[ "${BRINGUP_STATE:-}" == "COMPLETED" ]] || return 1
  [[ -n "${BRINGUP_RUN_ID:-}" ]] || return 1
  [[ "${BRINGUP_TERMINAL_STATE:-}" == "COMPLETED" ]] || return 1
  [[ "${BRINGUP_RESULT_ENV:-}" == "PASS" ]] || return 1
  [[ "${BRINGUP_EXIT_CODE:-}" == "0" ]] || return 1
  [[ "${BRINGUP_COMPLETION_SENTINEL:-}" == "PASS" ]] || return 1
  return 0
}

p2b_print_status() {
  p2b_status_snapshot
  local result="UNKNOWN"
  local do_not="YES"
  case "${BRINGUP_STATE}" in
    RUNNING|STARTING)
      result="IN_PROGRESS"
      do_not="YES"
      AELLA_CLI_AVAILABLE="${AELLA_CLI_AVAILABLE:-NOT_CHECKED}"
      ;;
    COMPLETED)
      if p2b_current_run_completion_coherent \
        && [[ "${AELLA_CLI_AVAILABLE}" == "YES" ]]; then
        result="PASS"
        do_not="NO"
      elif p2b_current_run_completion_coherent; then
        result="FAIL_POSTCONDITION"
        do_not="NO"
      else
        result="FAIL_INCONSISTENT_STATE"
        do_not="YES"
      fi
      ;;
    FAILED|STALE_OR_UNKNOWN)
      result="FAIL"
      do_not="YES"
      ;;
    NOT_STARTED)
      result="NOT_STARTED"
      do_not="YES"
      ;;
  esac
  BRINGUP_RESULT="$result"
  cat <<EOF
BRINGUP_STATE=${BRINGUP_STATE}
BRINGUP_RESULT=${BRINGUP_RESULT}
BRINGUP_RUN_ID=${BRINGUP_RUN_ID}
BRINGUP_WORKER_PID=${BRINGUP_WORKER_PID}
BRINGUP_WORKER_ALIVE=${BRINGUP_WORKER_ALIVE}
BRINGUP_PROCESS_IDENTITY_MATCH=${BRINGUP_PROCESS_IDENTITY_MATCH}
BRINGUP_STARTED_AT=${BRINGUP_STARTED_AT}
BRINGUP_ELAPSED_SECONDS=${BRINGUP_ELAPSED_SECONDS}
BRINGUP_COMPLETION_SENTINEL=${BRINGUP_COMPLETION_SENTINEL}
BRINGUP_EXIT_CODE=${BRINGUP_EXIT_CODE}
CURRENT_PHASE=${CURRENT_PHASE:-UNKNOWN}
CURRENT_OPERATION=${CURRENT_OPERATION:-UNKNOWN}
CURRENT_TARGET=${CURRENT_TARGET:-LOCAL}
BRINGUP_WORKER_SCOPE=LIFECYCLE_PROCESS
IMAGE_IMPORT_STATE=${IMAGE_IMPORT_STATE:-UNKNOWN}
IMAGE_IMPORT_PROGRESS=${IMAGE_IMPORT_PROGRESS:-}
AELLA_CLI_AVAILABLE=${AELLA_CLI_AVAILABLE}
AELLA_CLI_PATH=${AELLA_CLI_PATH:-}
AELLA_CLI_READY=$([ "$do_not" = YES ] && echo NO || echo YES)
DO_NOT_RUN_AELLA_CLI_YET=${do_not}
BRINGUP_LOG=${BRINGUP_LOG}
EOF
  [[ -z "${IMAGE_IMPORT_RESULTS:-}" ]] || printf '%s' "$IMAGE_IMPORT_RESULTS"
  local bp=NO
  if [[ "$result" == "PASS" ]]; then bp=YES; fi
  if declare -F p2b_load_cluster_validation >/dev/null 2>&1; then
    p2b_load_cluster_validation || true
  fi
  if declare -F p2b_emit_completion_semantics >/dev/null 2>&1; then
    p2b_emit_completion_semantics "$bp" "${CLUSTER_VALIDATION:-PENDING}"
  else
    cat <<EOF
BRINGUP_PROCESS_SUCCESS=${bp}
CLUSTER_VALIDATION=${CLUSTER_VALIDATION:-PENDING}
DP_WORKER_READINESS=NOT_CHECKED
DP_CLUSTER_UPGRADE_COMPLETE=NO
DP_UPGRADE_COMPLETE=NO
EOF
  fi
}

p2b_archive_failed_run() {
  local d dest f
  d="$(p2b_dir)"
  dest="${d}/previous-failed"
  rm -rf "$dest"
  mkdir -p "$dest"
  chmod 0700 "$dest" 2>/dev/null || true
  for f in state result.env completion.sentinel run-id exit-code \
    completed-at started-at log-path worker.pid worker-start-ticks target-version \
    orchestration-topology log-start-offset
  do
    if [[ -f "${d}/${f}" ]]; then
      cp -a "${d}/${f}" "${dest}/${f}" 2>/dev/null || true
    fi
  done
}

p2b_acquire_lock() {
  local d lockfd
  d="$(p2b_dir)"
  p2b_ensure_dir
  exec {lockfd}>"${d}/lock"
  if ! flock -n "$lockfd"; then
    eval "exec ${lockfd}>&-" 2>/dev/null || true
    return 1
  fi
  P2B_LOCK_FD="$lockfd"
  return 0
}

p2b_release_lock() {
  if [[ -n "${P2B_LOCK_FD:-}" ]]; then
    flock -u "$P2B_LOCK_FD" 2>/dev/null || true
    eval "exec ${P2B_LOCK_FD}>&-" 2>/dev/null || true
    P2B_LOCK_FD=""
  fi
}

# Exclusive artifact-consumer lock: held by a live bringup worker for its entire
# lifetime, and by Phase 2 staging for the mutation window. Prevents restage from
# replacing /opt/aelladata/aelladeb_py3 (and related trees) while bringup consumes them.
p2b_artifact_consumer_lock_path() {
  printf '%s/artifact-consumer.lock' "$(p2b_dir)"
}

p2b_acquire_artifact_consumer_lock() {
  local lockfile lockfd
  p2b_ensure_dir
  lockfile="$(p2b_artifact_consumer_lock_path)"
  exec {lockfd}>"$lockfile"
  if ! flock -n "$lockfd"; then
    eval "exec ${lockfd}>&-" 2>/dev/null || true
    return 1
  fi
  P2B_ARTIFACT_LOCK_FD="$lockfd"
  return 0
}

p2b_release_artifact_consumer_lock() {
  if [[ -n "${P2B_ARTIFACT_LOCK_FD:-}" ]]; then
    flock -u "$P2B_ARTIFACT_LOCK_FD" 2>/dev/null || true
    eval "exec ${P2B_ARTIFACT_LOCK_FD}>&-" 2>/dev/null || true
    P2B_ARTIFACT_LOCK_FD=""
  fi
}

# True when a verified live bringup worker is consuming staged artifacts.
p2b_live_bringup_blocks_mutation() {
  p2b_status_snapshot
  if [[ "${BRINGUP_STATE}" == "RUNNING" || "${BRINGUP_STATE}" == "STARTING" ]] \
    && [[ "${BRINGUP_WORKER_ALIVE}" == "YES" && "${BRINGUP_PROCESS_IDENTITY_MATCH}" == "YES" ]]; then
    return 0
  fi
  return 1
}

# Fail closed before staging mutates contract/artifacts/controller.
# Covers: (1) parent still holding lifecycle lock during start handoff,
# (2) post-handoff live worker via status identity, (3) worker-held artifact lock.
# On success, holds lifecycle + artifact locks for the remainder of this process
# (FDs released on exit) so a bringup cannot start mid-mutation.
p2b_assert_staging_may_mutate_artifacts() {
  if ! p2b_acquire_lock; then
    echo "STAGE_BLOCKED_BY_BRINGUP_LIFECYCLE_LOCK=YES"
    echo "STAGE_MUTATION_ALLOWED=NO"
    return 1
  fi
  if p2b_live_bringup_blocks_mutation; then
    p2b_release_lock
    echo "STAGE_BLOCKED_BY_LIVE_BRINGUP=YES"
    echo "BRINGUP_STATE=${BRINGUP_STATE}"
    echo "BRINGUP_WORKER_PID=${BRINGUP_WORKER_PID}"
    echo "BRINGUP_RUN_ID=${BRINGUP_RUN_ID}"
    echo "STAGE_MUTATION_ALLOWED=NO"
    return 1
  fi
  if ! p2b_acquire_artifact_consumer_lock; then
    p2b_release_lock
    echo "STAGE_BLOCKED_BY_ARTIFACT_CONSUMER_LOCK=YES"
    echo "STAGE_MUTATION_ALLOWED=NO"
    return 1
  fi
  echo "STAGE_MUTATION_ALLOWED=YES"
  return 0
}

# Worker body: run vendor script, write exact completion sentinel.
# Match the vendor's documented AELDEV-71725 self-logging contract.
# Unknown log contracts retain the existing stdout+stderr capture.
p2b_run_vendor_logged() {
  local vendor="$1" logf="$2"
  shift 2
  if grep -Fq 'AELDEV-71725: redirect stdout to /dev/null, ONLY stderr to LOG_FILE.' "$vendor" \
    && grep -Fq 'echo "$msg" >> "$LOG_FILE" 2>/dev/null || true' "$vendor" \
    && grep -Fxq 'LOG_FILE="${LOG_FILE:-/var/log/aella/aella_py3_bringup.log}"' "$vendor"; then
    LOG_FILE="$logf" bash "$vendor" "$@" >/dev/null 2>>"$logf"
  else
    bash "$vendor" "$@" >>"$logf" 2>&1
  fi
}

p2b_worker_main() {
  local vendor="$1"
  shift
  local d run_id target logf started completed rc=0 start_tick
  local marker_rc=0 current_log_rc=0 apt_log_rc=0 orch_fail_rc=0
  local orch_pass_rc=0 final_log_rc=0
  d="$(p2b_dir)"
  p2b_ensure_dir
  # Hold artifact-consumer lock for the full worker lifetime so staging cannot
  # replace trees this process is actively reading.
  if ! p2b_acquire_artifact_consumer_lock; then
    echo "BRINGUP_ARTIFACT_LOCK=BUSY" >&2
    echo "BRINGUP_BLOCKED_BY_STAGING_OR_OTHER_CONSUMER=YES" >&2
    p2b_write_state "FAILED"
    exit 1
  fi
  p2b_resolve_lifecycle_password_ownership
  trap 'p2b_cleanup_lifecycle_owned_worker_password' EXIT
  # Worker re-exec may need helpers from the lifecycle lib dir.
  local _wlib
  for _wlib in \
    "${d}/lib/dp-phase2-time-readiness.sh" \
    "${LIB_DIR:-}/dp-phase2-time-readiness.sh"
  do
    if [[ -f "$_wlib" ]]; then
      # shellcheck source=/dev/null
      source "$_wlib"
      break
    fi
  done
  for _wlib in \
    "${d}/lib/dp-phase2-post-bringup-migration.sh" \
    "${LIB_DIR:-}/dp-phase2-post-bringup-migration.sh"
  do
    if [[ -f "$_wlib" ]]; then
      # shellcheck source=/dev/null
      source "$_wlib"
      break
    fi
  done
  for _wlib in \
    "${d}/lib/dp-phase2-cluster-validation.sh" \
    "${LIB_DIR:-}/dp-phase2-cluster-validation.sh"
  do
    if [[ -f "$_wlib" ]]; then
      # shellcheck source=/dev/null
      source "$_wlib"
      break
    fi
  done
  run_id="$(p2b_read_file "${d}/run-id")"
  target="$(p2b_read_file "${d}/target-version")"
  logf="$(p2b_read_file "${d}/log-path")"
  [[ -n "$logf" ]] || logf="${PHASE2_BRINGUP_LOG_DEFAULT}"
  started="$(p2b_read_file "${d}/started-at")"
  mkdir -p "$(dirname "$logf")" 2>/dev/null || true

  # Publish the canonical worker identity before any potentially slow worker-side
  # readiness checks. Parent handoff and the foreground monitor consume these
  # files; delaying them until after NTP/preflight can falsely classify a live
  # STARTING worker as stale.
  if ! p2b_publish_worker_identity "$$"; then
    rc=1
    p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "WORKER_IDENTITY_PUBLISH"
  fi

  # Re-check time gate inside the detached worker before any vendor execution.
  # Use the same persisted PHASE2_TIME_REF_URL that the parent pre-detach gate used.
  if declare -F dp_phase2_load_time_ref_url >/dev/null 2>&1; then
    dp_phase2_load_time_ref_url || true
  fi
  if declare -F dp_phase2_bringup_time_gate >/dev/null 2>&1; then
    if ! dp_phase2_bringup_time_gate >>"$logf" 2>&1; then
      rc=1
      {
        echo "BRINGUP_TERMINAL_STATE=FAILED"
        echo "BRINGUP_RESULT=FAIL"
        echo "FAILURE_REASON=BRINGUP_TIME_GATE"
        echo "TIME_READINESS=${TIME_READINESS:-UNKNOWN}"
        echo "VENDOR_BRINGUP_EXECUTED=NO"
        echo "BRINGUP_EXIT_CODE=${rc}"
        echo "BRINGUP_RUN_ID=${run_id}"
        echo "BRINGUP_COMPLETION_SENTINEL=FAIL"
      } | p2b_atomic_write "${d}/completion.sentinel"
      completed="$(p2b_utc_now)"
      p2b_write_result_env "$run_id" "$$" "$target" "$started" "$completed" "$rc" "FAIL" "FAILED" "$logf"
      p2b_write_state "FAILED"
      p2b_cleanup_lifecycle_owned_worker_password
      exit "$rc"
    fi
  else
    rc=1
    p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "BRINGUP_TIME_GATE_HELPER_MISSING"
  fi

  # Record log byte offset so completion markers can be scoped to this run.
  if [[ -f "$logf" ]]; then
    printf '%s\n' "$(wc -c <"$logf" | tr -d ' ')" | p2b_atomic_write "${d}/log-start-offset"
  else
    printf '0\n' | p2b_atomic_write "${d}/log-start-offset"
  fi
  # Identity marker lives in the current-run stream (after the recorded offset).
  # Secondary log gates must not accept a later truncated/regrown file as the
  # same stream if this marker is gone. This is not a completion sentinel.
  # Marker write is mandatory: do not start vendor bringup without it.
  prev_e=0
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_write_current_run_log_marker "$logf" "$run_id"
  marker_rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e
  if [[ "$marker_rc" -ne 0 ]]; then
    rc=1
    p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "CURRENT_RUN_LOG_MARKER_WRITE"
  fi
  p2b_write_state "RUNNING"

  export BRINGUP_DETACHED=1
  export BRINGUP_LIFECYCLE_MANAGED=1

  # Offline Ubuntu prerequisites before vendor Phase 2 (ACPS artifacts untouched).
  local prereq_lib
  for prereq_lib in \
    "${d}/lib/dp-phase2-ubuntu-prerequisites.sh" \
    "${LIB_DIR:-}/dp-phase2-ubuntu-prerequisites.sh"
  do
    if [[ -f "$prereq_lib" ]]; then
      # shellcheck source=/dev/null
      source "$prereq_lib"
      if declare -F dp2_install_phase2_ubuntu_prerequisites >/dev/null 2>&1; then
        prev_e=0
        [[ $- == *e* ]] && prev_e=1
        set +e
        dp2_install_phase2_ubuntu_prerequisites >>"$logf" 2>&1
        rc=$?
        [[ "$prev_e" -eq 1 ]] && set -e
        if [[ "$rc" -ne 0 ]]; then
          completed="$(p2b_utc_now)"
          printf '%s\n' "$rc" | p2b_atomic_write "${d}/exit-code"
          printf '%s\n' "$completed" | p2b_atomic_write "${d}/completed-at"
          {
            echo "BRINGUP_TERMINAL_STATE=FAILED"
            echo "BRINGUP_RESULT=FAIL"
            echo "FAILURE_REASON=PHASE2_PREREQ_INSTALL"
            echo "BRINGUP_EXIT_CODE=${rc}"
            echo "BRINGUP_RUN_ID=${run_id}"
            echo "BRINGUP_COMPLETION_SENTINEL=FAIL"
          } | p2b_atomic_write "${d}/completion.sentinel"
          p2b_write_result_env "$run_id" "$$" "$target" "$started" "$completed" "$rc" "FAIL" "FAILED" "$logf"
          p2b_write_state "FAILED"
          p2b_cleanup_lifecycle_owned_worker_password
          exit "$rc"
        fi
      fi
      break
    fi
  done

  prev_e=0
  [[ $- == *e* ]] && prev_e=1
  set +e
  p2b_run_vendor_logged "$vendor" "$logf" "$@"
  rc=$?
  [[ "$prev_e" -eq 1 ]] && set -e

  completed="$(p2b_utc_now)"
  printf '%s\n' "$rc" | p2b_atomic_write "${d}/exit-code"
  printf '%s\n' "$completed" | p2b_atomic_write "${d}/completed-at"

  if [[ "$rc" -eq 0 ]]; then
    # Current-run log identity is a mandatory prerequisite for any secondary
    # log-based PASS decision. Invalid evidence is not "pattern absent".
    prev_e=0
    [[ $- == *e* ]] && prev_e=1
    set +e
    p2b_require_current_run_log_identity "$logf"
    current_log_rc=$?
    [[ "$prev_e" -eq 1 ]] && set -e
    if [[ "$current_log_rc" -ne 0 ]]; then
      rc=1
      p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "CURRENT_RUN_LOG_IDENTITY_INVALID"
    fi

    # Remote orchestration runs cannot become PASS unless the vendor recorded
    # WORKER_ORCHESTRATION=PASS. Per-target hostname Ready validation in the
    # vendor script is authoritative; global Ready-count equality is not.
    local want_remote=""
    local arg next=""
    for arg in "$@"; do
      if [[ -n "$next" ]]; then
        want_remote="$arg"
        next=""
        continue
      fi
      if [[ "$arg" == "--worker-ips" || "$arg" == "--standby" ]]; then
        next=1
      fi
    done
    prev_e=0
    [[ $- == *e* ]] && prev_e=1
    set +e
    p2b_current_run_log_contains "$logf" 'APT_DEPENDENCY_CHECK=FAIL'
    apt_log_rc=$?
    [[ "$prev_e" -eq 1 ]] && set -e
    case "$apt_log_rc" in
      0)
        rc=1
        p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "APT_DEPENDENCY_CHECK"
        ;;
      1)
        ;;
      *)
        rc=1
        p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "CURRENT_RUN_LOG_IDENTITY_INVALID"
        ;;
    esac
    prev_e=0
    [[ $- == *e* ]] && prev_e=1
    set +e
    p2b_current_run_log_contains "$logf" 'WORKER_ORCHESTRATION=FAIL'
    orch_fail_rc=$?
    [[ "$prev_e" -eq 1 ]] && set -e
    case "$orch_fail_rc" in
      0)
        rc=1
        p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "WORKER_ORCHESTRATION"
        ;;
      1)
        ;;
      *)
        rc=1
        p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "CURRENT_RUN_LOG_IDENTITY_INVALID"
        ;;
    esac
    if [[ -n "$want_remote" ]]; then
      prev_e=0
      [[ $- == *e* ]] && prev_e=1
      set +e
      p2b_current_run_log_contains "$logf" 'WORKER_ORCHESTRATION=PASS'
      orch_pass_rc=$?
      [[ "$prev_e" -eq 1 ]] && set -e
      case "$orch_pass_rc" in
        0)
          ;;
        1)
          rc=1
          p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "WORKER_ORCHESTRATION"
          ;;
        *)
          rc=1
          p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "CURRENT_RUN_LOG_IDENTITY_INVALID"
          ;;
      esac
    fi
    # Identity may change after the last secondary check (copytruncate). AIO
    # and cluster both require a final valid current-run stream before PASS.
    prev_e=0
    [[ $- == *e* ]] && prev_e=1
    set +e
    p2b_require_current_run_log_identity "$logf"
    final_log_rc=$?
    [[ "$prev_e" -eq 1 ]] && set -e
    if [[ "$final_log_rc" -ne 0 ]]; then
      rc=1
      p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" "$rc" "CURRENT_RUN_LOG_IDENTITY_INVALID"
    fi
    # A historical or current PASS log is not fresh package-state evidence.
    # The vendor's UVP guard checks before services; check again here because
    # later vendor operations may have changed the actual dependency graph.
    if ! declare -F dp2_validate_installed_product_replacement >/dev/null 2>&1 \
      || ! declare -F dp2_validate_apt_dependency_graph >/dev/null 2>&1; then
      p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" 1 "PRODUCT_REPLACEMENT_HELPER_MISSING"
    fi
    if ! dp2_validate_installed_product_replacement "$target" >>"$logf" 2>&1; then
      p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" 1 "PRODUCT_REPLACEMENT"
    fi
    if ! dp2_validate_apt_dependency_graph lifecycle_completion >>"$logf" 2>&1; then
      p2b_fail_run "$d" "$run_id" "$$" "$target" "$started" "$logf" 1 "APT_DEPENDENCY_CHECK"
    fi
    completed="$(p2b_utc_now)"
    printf '%s\n' "$completed" | p2b_atomic_write "${d}/completed-at"
    # Write machine-readable sentinel bound to this run — authoritative completion.
    {
      echo "BRINGUP_TERMINAL_STATE=COMPLETED"
      echo "BRINGUP_RESULT=PASS"
      echo "BRINGUP_COMPLETED_AT=${completed}"
      echo "BRINGUP_EXIT_CODE=0"
      echo "BRINGUP_RUN_ID=${run_id}"
      echo "BRINGUP_WORKER_PID=$$"
      echo "BRINGUP_TARGET_VERSION=${target}"
      echo "BRINGUP_STARTED_AT=${started}"
      echo "BRINGUP_LOG_PATH=${logf}"
      echo "BRINGUP_COMPLETION_SENTINEL=PASS"
    } | p2b_atomic_write "${d}/completion.sentinel"

    p2b_write_result_env "$run_id" "$$" "$target" "$started" "$completed" 0 "PASS" "COMPLETED" "$logf"
    p2b_write_state "COMPLETED"
    # Postcondition CLI check is performed by monitor/status, not here alone.
  else
    {
      echo "BRINGUP_TERMINAL_STATE=FAILED"
      echo "BRINGUP_RESULT=FAIL"
      echo "BRINGUP_COMPLETED_AT=${completed}"
      echo "BRINGUP_EXIT_CODE=${rc}"
      echo "BRINGUP_RUN_ID=${run_id}"
      echo "BRINGUP_WORKER_PID=$$"
      echo "BRINGUP_TARGET_VERSION=${target}"
      echo "BRINGUP_STARTED_AT=${started}"
      echo "BRINGUP_LOG_PATH=${logf}"
      echo "BRINGUP_COMPLETION_SENTINEL=FAIL"
    } | p2b_atomic_write "${d}/completion.sentinel"
    p2b_write_result_env "$run_id" "$$" "$target" "$started" "$completed" "$rc" "FAIL" "FAILED" "$logf"
    p2b_write_state "FAILED"
  fi
  exit "$rc"
}

p2b_emit_handoff() {
  local run_id="$1" pid="$2" logf="$3"
  cat <<EOF
BRINGUP_HANDOFF=PASS
BRINGUP_STATE=RUNNING
BRINGUP_RUN_ID=${run_id}
BRINGUP_WORKER_PID=${pid}
BRINGUP_LOG=${logf}
BRINGUP_MONITOR_MODE=FOREGROUND_READ_ONLY
BRINGUP_SURVIVES_SSH_DISCONNECT=YES
AELLA_CLI_READY=NO
AELLA_CLI_AVAILABLE=NOT_CHECKED
DO_NOT_RUN_AELLA_CLI_YET=YES
EOF
}

p2b_monitor_loop() {
  local run_id="$1"
  local d pid logf state start_epoch now elapsed last_log_age
  local monitor_stopped=0
  local last_detail_key="" last_import_results="" phase_key="" phase_started=0
  local detail_key new_phase_key phase_elapsed=0 log_activity children hint
  d="$(p2b_dir)"
  logf="$(p2b_read_file "${d}/log-path")"
  [[ -n "$logf" ]] || logf="${PHASE2_BRINGUP_LOG_DEFAULT}"

  trap 'monitor_stopped=1' INT TERM

  while true; do
    if [[ "$monitor_stopped" -eq 1 ]]; then
      cat <<EOF
BRINGUP_MONITOR_STOPPED=YES
BRINGUP_WORKER_CONTINUES=YES
BRINGUP_STATUS_COMMAND=sudo bash ${P2B_WRAPPER_PATH:-/home/aella/bringup_py3_dp_after_os_upgrade.sh} --status
BRINGUP_LOG_COMMAND=sudo tail -n 100 ${logf}
EOF
      return 130
    fi

    p2b_status_snapshot
    if [[ "${BRINGUP_RUN_ID}" != "$run_id" ]]; then
      printf '%s\n' "BRINGUP_RESULT=FAIL_RUN_CHANGED" \
        "FAILURE_REASON=MONITORED_RUN_REPLACED" \
        "MONITORED_RUN_ID=${run_id}" "ACTIVE_RUN_ID=${BRINGUP_RUN_ID}"
      return 1
    fi
    state="${BRINGUP_STATE}"
    pid="${BRINGUP_WORKER_PID}"
    elapsed="${BRINGUP_ELAPSED_SECONDS:-0}"
    last_log_age="UNKNOWN"
    if [[ -f "$logf" ]]; then
      local mtime now_e
      mtime="$(stat -c %Y "$logf" 2>/dev/null || echo 0)"
      now_e="$(date -u +%s)"
      last_log_age=$((now_e - mtime))
    fi

    if [[ "${IMAGE_IMPORT_RESULTS:-}" != "$last_import_results" ]]; then
      [[ -z "${IMAGE_IMPORT_RESULTS:-}" ]] || printf '%s' "$IMAGE_IMPORT_RESULTS"
      last_import_results="${IMAGE_IMPORT_RESULTS:-}"
    fi

    if p2b_current_run_completion_coherent; then
      # Verified completion — check CLI postcondition
      AELLA_CLI_AVAILABLE="NO"
      AELLA_CLI_PATH=""
      if p2b_discover_aella_cli; then
        local _wrap="${P2B_WRAPPER_PATH:-/home/aella/bringup_py3_dp_after_os_upgrade.sh}"
        cat <<EOF
BRINGUP_PROGRESS run_id=${run_id} state=COMPLETED elapsed_seconds=${elapsed} worker=GONE last_log_age_seconds=${last_log_age} current_phase=COMPLETE current_operation=done
BRINGUP_RESULT=PASS
BRINGUP_STATE=COMPLETED
BRINGUP_COMPLETION_SENTINEL=PASS
BRINGUP_EXIT_CODE=0
AELLA_CLI_AVAILABLE=YES
AELLA_CLI_PATH=${AELLA_CLI_PATH}
AELLA_CLI_READY=YES
DO_NOT_RUN_AELLA_CLI_YET=NO

OPERATOR_POST_BRINGUP_SEQUENCE=START
Bringup process completed successfully. Completion below reflects current-run confirmations.

1) Inspect status / detect pause (non-interactive):
     sudo bash ${_wrap} --validate-cluster
   Or interactively:
     sudo ${AELLA_CLI_PATH}
     show status

2) If status contains:
     System paused. Type resume in cli to start data processor services
   Then resume is required (manual; never auto-run by this wrapper):
     sudo ${AELLA_CLI_PATH}
     resume
     show status

3) After services start, re-run validation:
     sudo bash ${_wrap} --validate-cluster
   Authoritative readiness signals include cluster nodes ready, host services
   ready, plus role-appropriate vendor readiness: "License is valid" on DL/AIO
   or "System Ready" on DA/DR. Pod "at least N expected" is informational.

4) If POST_BRINGUP_MIGRATION=REQUIRED, run the vendor migration manually, then:
     sudo bash ${_wrap} --record-post-bringup-migration PASS

5) Only when not paused and readiness looks healthy (and migration PASS/NOT_REQUIRED):
     sudo bash ${_wrap} --record-cluster-validation PASS

DP_UPGRADE_COMPLETE=YES only after bringup PASS + migration OK + CLUSTER_VALIDATION=PASS.
OPERATOR_POST_BRINGUP_SEQUENCE=END
DP_RESUME_AUTOMATIC=NO
CLUSTER_VALIDATION_AUTO_PASS=NO
EOF
        if declare -F p2b_load_cluster_validation >/dev/null 2>&1; then
          p2b_load_cluster_validation || true
        fi
        if declare -F p2b_emit_completion_semantics >/dev/null 2>&1; then
          p2b_emit_completion_semantics YES "${CLUSTER_VALIDATION:-PENDING}"
        else
          printf '%s\n' BRINGUP_PROCESS_SUCCESS=YES CLUSTER_VALIDATION=PENDING DP_UPGRADE_COMPLETE=NO
        fi
        return 0
      fi
      # Observation never overwrites worker-owned terminal evidence.
      cat <<EOF
BRINGUP_RESULT=FAIL_POSTCONDITION
BRINGUP_STATE=COMPLETED
AELLA_CLI_AVAILABLE=NO
FAILURE_REASON=AELLA_CLI_MISSING_AFTER_BRINGUP_COMPLETE
EXPECTED_PACKAGE_STATUS=aella_cli not found in PATH or known install paths
NEXT_ACTION=Review the current run's bringup log and installed UVP package
EOF
      return 1
    fi

    if [[ "$state" == "COMPLETED" ]]; then
      cat <<EOF
BRINGUP_PROGRESS run_id=${run_id} state=COMPLETED elapsed_seconds=${elapsed} worker=${BRINGUP_WORKER_ALIVE} last_log_age_seconds=${last_log_age} current_phase=${CURRENT_PHASE:-UNKNOWN} current_operation=${CURRENT_OPERATION:-UNKNOWN}
BRINGUP_RESULT=FAIL_INCONSISTENT_STATE
BRINGUP_STATE=COMPLETED
BRINGUP_COMPLETION_SENTINEL=${BRINGUP_COMPLETION_SENTINEL}
BRINGUP_EXIT_CODE=${BRINGUP_EXIT_CODE}
AELLA_CLI_AVAILABLE=NOT_CHECKED
DO_NOT_RUN_AELLA_CLI_YET=YES
FAILURE_REASON=INCONSISTENT_COMPLETION_RECORD
EOF
      return 1
    fi

    if [[ "$state" == "FAILED" ]]; then
      cat <<EOF
BRINGUP_PROGRESS run_id=${run_id} state=FAILED elapsed_seconds=${elapsed} worker=${BRINGUP_WORKER_ALIVE} last_log_age_seconds=${last_log_age} current_phase=${CURRENT_PHASE:-UNKNOWN} current_operation=${CURRENT_OPERATION:-UNKNOWN}
BRINGUP_RESULT=FAIL
BRINGUP_STATE=FAILED
BRINGUP_COMPLETION_SENTINEL=${BRINGUP_COMPLETION_SENTINEL}
BRINGUP_EXIT_CODE=${BRINGUP_EXIT_CODE}
AELLA_CLI_AVAILABLE=NOT_CHECKED
DO_NOT_RUN_AELLA_CLI_YET=YES
EOF
      return 1
    fi

    if [[ "$state" == "STALE_OR_UNKNOWN" ]]; then
      local stale_worker_flag="GONE"
      if [[ "${BRINGUP_WORKER_ALIVE}" == "YES" && "${BRINGUP_PROCESS_IDENTITY_MATCH}" != "YES" ]]; then
        stale_worker_flag="ALIVE_IDENTITY_MISMATCH"
      fi
      cat <<EOF
BRINGUP_PROGRESS run_id=${run_id} state=STALE_OR_UNKNOWN elapsed_seconds=${elapsed} worker=${stale_worker_flag} last_log_age_seconds=${last_log_age} current_phase=${CURRENT_PHASE:-UNKNOWN} current_operation=${CURRENT_OPERATION:-UNKNOWN}
BRINGUP_RESULT=FAIL
BRINGUP_STATE=STALE_OR_UNKNOWN
BRINGUP_WORKER_ALIVE=${BRINGUP_WORKER_ALIVE}
BRINGUP_PROCESS_IDENTITY_MATCH=${BRINGUP_PROCESS_IDENTITY_MATCH}
FAILURE_REASON=STALE_PID_OR_MISSING_TERMINAL_RESULT
AELLA_CLI_AVAILABLE=NOT_CHECKED
DO_NOT_RUN_AELLA_CLI_YET=YES
EOF
      return 1
    fi

    # Still running. Keep legacy worker= for consumers; identify its scope.
    local worker_flag="GONE"
    [[ "${BRINGUP_WORKER_ALIVE}" == "YES" && "${BRINGUP_PROCESS_IDENTITY_MATCH}" == "YES" ]] && worker_flag="ALIVE"
    now="$(date -u +%s)"
    new_phase_key="${CURRENT_TARGET:-LOCAL}/${CURRENT_PHASE:-UNKNOWN}/${CURRENT_OPERATION:-UNKNOWN}"
    if [[ "$phase_key" != "$new_phase_key" ]]; then
      phase_key="$new_phase_key"; phase_started="$now"
    fi
    phase_elapsed=$((now - phase_started))
    log_activity=UNKNOWN; hint=NONE
    if [[ "$last_log_age" =~ ^[0-9]+$ ]]; then
      log_activity=RECENT
      if [[ "$last_log_age" -ge 300 ]]; then
        log_activity=QUIET; hint=INSPECT_LOG_AND_CHILD_PROCESSES
      fi
    fi
    children="$(p2b_child_process_names "$pid")"
    printf '%s\n' "BRINGUP_PROGRESS run_id=${run_id} state=RUNNING elapsed_seconds=${elapsed} worker=${worker_flag} last_log_age_seconds=${last_log_age} current_phase=${CURRENT_PHASE:-UNKNOWN} current_operation=${CURRENT_OPERATION:-UNKNOWN} process_alive=${worker_flag} worker_scope=LIFECYCLE_PROCESS target=${CURRENT_TARGET:-LOCAL} dp_worker_readiness=NOT_CHECKED log_activity=${log_activity} phase_observed_seconds=${phase_elapsed} child_processes=${children} diagnostic_hint=${hint}"
    detail_key="${new_phase_key}/${worker_flag}/${log_activity}/${IMAGE_IMPORT_STATE:-UNKNOWN}/${IMAGE_IMPORT_NAMESPACE:-}/${IMAGE_IMPORT_PROGRESS:-}"
    if [[ "$detail_key" != "$last_detail_key" ]]; then
      printf '%s\n' BRINGUP_RESULT=IN_PROGRESS AELLA_CLI_AVAILABLE=NOT_CHECKED AELLA_CLI_READY=NO DO_NOT_RUN_AELLA_CLI_YET=YES
      if [[ "${IMAGE_IMPORT_STATE:-}" == RUNNING ]]; then
        printf '%s\n' "IMAGE_IMPORT_PROGRESS namespace=${IMAGE_IMPORT_NAMESPACE:-UNKNOWN} progress=${IMAGE_IMPORT_PROGRESS:-UNKNOWN} process_alive=${worker_flag} target=${IMAGE_IMPORT_TARGET:-LOCAL}" IMAGE_IMPORT_STATE=RUNNING
      fi
      last_detail_key="$detail_key"
    fi

    sleep "${PHASE2_BRINGUP_MONITOR_SECONDS}"
  done
}
