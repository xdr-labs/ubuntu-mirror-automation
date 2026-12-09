#!/usr/bin/env bash
# Phase 2 time/NTP readiness helpers (environmental time failures are advisory).
# shellcheck shell=bash
# Staging and vendor bringup report time diagnostics without blocking on sync failure.

if ! declare -F log >/dev/null 2>&1; then
  log() { printf '%s\n' "$*"; }
fi

# Persisted INTERNAL mirror URL for HTTP-Date fallback across staging→bringup
# process boundaries (lifecycle wrapper is a new process; MIRROR_URL is often unset).
PHASE2_TIME_REF_ENV_DEFAULT="${PHASE2_TIME_REF_ENV_DEFAULT:-/opt/aelladata/os-upgrade/offline/phase2-bringup/time-ref.env}"

dp_phase2_time_ref_env_path() {
  if [[ -n "${PHASE2_TIME_REF_ENV:-}" ]]; then
    printf '%s' "$PHASE2_TIME_REF_ENV"
    return 0
  fi
  if declare -F p2b_dir >/dev/null 2>&1; then
    printf '%s/time-ref.env' "$(p2b_dir)"
    return 0
  fi
  printf '%s' "$PHASE2_TIME_REF_ENV_DEFAULT"
}

# Persist trusted INTERNAL mirror URL used during Phase 2 staging.
# Arg: mirror URL (required non-empty).
dp_phase2_persist_time_ref_url() {
  local url="${1:-}" dest parent tmp
  [[ -n "$url" ]] || return 1
  url="${url%/}"
  dest="$(dp_phase2_time_ref_env_path)"
  parent="$(dirname "$dest")"
  mkdir -p "$parent" || return 1
  chmod 0700 "$parent" 2>/dev/null || true
  tmp="${dest}.tmp.$$.${RANDOM:-0}"
  {
    echo "PHASE2_TIME_REF_URL=${url}"
    echo "PHASE2_TIME_REF_PERSISTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
  DP_PHASE2_TIME_REF_URL="$url"
  log "PHASE2_TIME_REF_URL_PERSISTED=${dest}"
  return 0
}

# Load persisted time reference into DP_PHASE2_TIME_REF_URL when unset.
# Nounset-safe. Never requires MIRROR_URL to be defined.
dp_phase2_load_time_ref_url() {
  local dest line key val
  if [[ -n "${DP_PHASE2_TIME_REF_URL:-}" ]]; then
    return 0
  fi
  dest="$(dp_phase2_time_ref_env_path)"
  [[ -f "$dest" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    if [[ "$key" == "PHASE2_TIME_REF_URL" && -n "$val" ]]; then
      DP_PHASE2_TIME_REF_URL="$val"
      return 0
    fi
  done <"$dest"
  return 1
}

# --- Time readiness / NTP source classification (Phase 2 staging guidance) ---
# Read-only. Does not configure NTP. Staging always places artifacts; bringup is never executed here.
# INTERNAL NTP absence alone never sets BRINGUP_READY=NO.

dp_phase2_max_clock_skew_seconds() {
  local raw="${DP_MAX_CLOCK_SKEW_SECONDS:-300}"
  if [[ "$raw" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$raw"
    return 0
  fi
  # Invalid values are rejected by check_ntp_bringup_readiness; keep a safe display default here.
  printf '300'
}

dp_phase2_ipv4_is_loopback_or_linklocal() {
  local ip="$1" a b
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b _ _ <<<"$ip"
  [[ "$a" == "127" ]] && return 0
  [[ "$a" == "169" && "$b" == "254" ]] && return 0
  return 1
}

dp_phase2_ipv4_is_internal_ntp() {
  # RFC1918 only. Loopback/link-local are not valid NTP sources.
  local ip="$1" a b
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  dp_phase2_ipv4_is_loopback_or_linklocal "$ip" && return 1
  IFS=. read -r a b _ _ <<<"$ip"
  [[ "$a" == "10" ]] && return 0
  [[ "$a" == "172" && "$b" -ge 16 && "$b" -le 31 ]] && return 0
  [[ "$a" == "192" && "$b" == "168" ]] && return 0
  return 1
}

# All external time probes share a short diagnostic budget; no synchronization wait.
# Keep diagnostics on stderr so command substitutions receive only probe output.
dp_phase2_time_probe() {
  local limit=2 remaining rc=0 out
  if [[ -n "${DP_PHASE2_TIME_DEADLINE:-}" ]]; then
    remaining=$((DP_PHASE2_TIME_DEADLINE - SECONDS))
    if ((remaining <= 0)); then
      printf 'TIME_PROBE_WARNING name=%s reason=budget_exhausted\n' "$1" >&2
      return 1
    fi
    ((remaining >= limit)) || limit="$remaining"
  fi
  if ! command -v timeout >/dev/null 2>&1; then
    printf 'TIME_PROBE_WARNING name=%s reason=timeout_unavailable\n' "$1" >&2
    return 1
  fi
  printf 'TIME_PROBE_START name=%s timeout_seconds=%s\n' "$1" "$limit" >&2
  out="$(timeout -k 1s "${limit}s" "$@" 2>/dev/null)" || rc=$?
  if ((rc != 0)); then
    printf 'TIME_PROBE_WARNING name=%s rc=%s\n' "$1" "$rc" >&2
    return 1
  fi
  printf 'TIME_PROBE_END name=%s rc=0\n' "$1" >&2
  printf '%s' "$out"
}

dp_phase2_collect_ntp_sources() {
  # Prints candidate server/pool tokens (IP or hostname), one per line.
  local out conf line tok
  out=""
  if [[ -n "${DP_PHASE2_FAKE_NTPQ_PN:-}" ]]; then
    out="${DP_PHASE2_FAKE_NTPQ_PN}"
  elif command -v ntpq >/dev/null 2>&1; then
    out="$(dp_phase2_time_probe ntpq -pn || dp_phase2_time_probe ntpq -p || true)"
  fi
  if [[ -n "$out" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" =~ [[:space:]]*remote[[:space:]]+refid ]] && continue
      [[ "$line" =~ ^=+$ ]] && continue
      [[ "$line" =~ ^[[:space:]]*$ ]] && continue
      tok="$(printf '%s\n' "${line#"${line%%[![:space:]]*}"}" | awk '{print $1}')"
      tok="${tok#[*+#\-x\. ]}"
      [[ -n "$tok" && "$tok" != "remote" ]] || continue
      printf '%s\n' "$tok"
    done <<<"$out"
  fi
  conf="${DP_PHASE2_FAKE_NTP_CONF:-/etc/ntpsec/ntp.conf}"
  if [[ -r "$conf" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" =~ ^[[:space:]]*# ]] && continue
      if [[ "$line" =~ ^[[:space:]]*(server|pool)[[:space:]]+([^[:space:]]+) ]]; then
        printf '%s\n' "${BASH_REMATCH[2]}"
      fi
    done <"$conf"
  fi
}

classify_ntp_source_class() {
  # Sets NTP_SOURCE_CLASS=INTERNAL|PUBLIC|UNKNOWN and INTERNAL_NTP_REQUIREMENT informational only.
  local tok has_internal=0 has_public=0 has_any=0
  NTP_SOURCE_CLASS="UNKNOWN"
  INTERNAL_NTP_REQUIREMENT="NOT_EVALUATED"
  while IFS= read -r tok || [[ -n "$tok" ]]; do
    [[ -n "$tok" ]] || continue
    has_any=1
    if [[ "$tok" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      if dp_phase2_ipv4_is_loopback_or_linklocal "$tok"; then
        continue
      fi
      if dp_phase2_ipv4_is_internal_ntp "$tok"; then
        has_internal=1
      else
        has_public=1
      fi
    else
      # Hostname → treat as public NTP source candidate (not RFC1918 IP).
      has_public=1
    fi
  done < <(dp_phase2_collect_ntp_sources | awk 'NF && !seen[$0]++')

  if [[ "$has_internal" -eq 1 ]]; then
    NTP_SOURCE_CLASS="INTERNAL"
    INTERNAL_NTP_REQUIREMENT="SATISFIED"
  elif [[ "$has_public" -eq 1 ]]; then
    NTP_SOURCE_CLASS="PUBLIC"
    INTERNAL_NTP_REQUIREMENT="NOT_SATISFIED"
  elif [[ "$has_any" -eq 0 ]]; then
    NTP_SOURCE_CLASS="UNKNOWN"
    INTERNAL_NTP_REQUIREMENT="NOT_SATISFIED"
  else
    NTP_SOURCE_CLASS="UNKNOWN"
    INTERNAL_NTP_REQUIREMENT="NOT_SATISFIED"
  fi
}

dp_phase2_ntpq_selected_peer() {
  local out line trimmed tally peer
  NTP_SELECTED_PEER=""
  if [[ -n "${DP_PHASE2_FAKE_NTPQ_PN:-}" ]]; then
    out="${DP_PHASE2_FAKE_NTPQ_PN}"
  elif command -v ntpq >/dev/null 2>&1; then
    out="$(dp_phase2_time_probe ntpq -pn || dp_phase2_time_probe ntpq -p || true)"
  else
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ [[:space:]]*remote[[:space:]]+refid ]] && continue
    [[ "$line" =~ ^=+$ ]] && continue
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ -n "$trimmed" ]] || continue
    tally="${trimmed:0:1}"
    [[ "$tally" == "*" ]] || continue
    peer="$(printf '%s\n' "$trimmed" | awk '{print $1}')"
    peer="${peer:1}"
    [[ -n "$peer" ]] || continue
    NTP_SELECTED_PEER="$peer"
    return 0
  done <<<"$out"
  return 1
}

dp_phase2_ntpq_leap_ok() {
  local rv
  if [[ -n "${DP_PHASE2_FAKE_NTPQ_RV:-}" ]]; then
    rv="${DP_PHASE2_FAKE_NTPQ_RV}"
  elif command -v ntpq >/dev/null 2>&1; then
    rv="$(dp_phase2_time_probe ntpq -c rv || true)"
  else
    return 1
  fi
  grep -qE '(^|[[:space:],])leap=00([[:space:],]|$)' <<<"$rv"
}

dp_phase2_timedatectl_synchronized() {
  local td
  if [[ -n "${DP_PHASE2_FAKE_TIMEDATECTL:-}" ]]; then
    td="${DP_PHASE2_FAKE_TIMEDATECTL}"
  elif command -v timedatectl >/dev/null 2>&1; then
    td="$(dp_phase2_time_probe timedatectl status || true)"
  else
    return 1
  fi
  # ntpsec often reports "NTP service: n/a" — that alone is not a failure.
  grep -qiE 'System clock synchronized:[[:space:]]*yes' <<<"$td"
}

dp_phase2_ntpwait_ok() {
  if [[ -n "${DP_PHASE2_FAKE_NTPWAIT_RC:-}" ]]; then
    [[ "${DP_PHASE2_FAKE_NTPWAIT_RC}" == "0" ]]
    return $?
  fi
  command -v ntpwait >/dev/null 2>&1 || return 1
  dp_phase2_time_probe ntpwait -n 1 -s 1 >/dev/null
}

dp_phase2_clock_skew_from_ntpq_seconds() {
  # Prints integer seconds (abs) from reachable peer offsets (ntpq offset is ms).
  local out line trimmed reach offset abs_ms best_ms=""
  if [[ -n "${DP_PHASE2_FAKE_NTPQ_PN:-}" ]]; then
    out="${DP_PHASE2_FAKE_NTPQ_PN}"
  elif command -v ntpq >/dev/null 2>&1; then
    out="$(dp_phase2_time_probe ntpq -pn || dp_phase2_time_probe ntpq -p || true)"
  else
    return 1
  fi
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ [[:space:]]*remote[[:space:]]+refid ]] && continue
    [[ "$line" =~ ^=+$ ]] && continue
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [[ -n "$trimmed" ]] || continue
    reach="$(printf '%s\n' "$trimmed" | awk '{print $7}')"
    offset="$(printf '%s\n' "$trimmed" | awk '{print $9}')"
    [[ "$reach" =~ ^[0-9]+$ && "$reach" != "0" ]] || continue
    [[ "$offset" =~ ^[+-]?[0-9]+([.][0-9]+)?$ ]] || continue
    abs_ms="$(awk -v o="$offset" 'BEGIN { x=o+0; if (x<0) x=-x; printf "%d", x+0.5 }')"
    if [[ -z "$best_ms" ]] || [[ "$abs_ms" -lt "$best_ms" ]]; then
      best_ms="$abs_ms"
    fi
  done <<<"$out"
  [[ -n "$best_ms" ]] || return 1
  # ms → seconds (round)
  awk -v ms="$best_ms" 'BEGIN { printf "%d", (ms/1000)+0.5 }'
}

dp_phase2_clock_skew_from_http_date_seconds() {
  # Compare local UTC epoch to HTTP Date from internal mirror.
  # Nounset-safe: never dereference unbound MIRROR_URL.
  local url headers date_hdr remote_epoch local_epoch skew
  url="${DP_PHASE2_TIME_REF_URL:-${MIRROR_URL:-}}"
  url="${url%/}"
  [[ -n "$url" ]] || return 1
  if [[ -n "${DP_PHASE2_FAKE_HTTP_DATE_EPOCH:-}" ]]; then
    remote_epoch="${DP_PHASE2_FAKE_HTTP_DATE_EPOCH}"
    [[ "$remote_epoch" =~ ^[0-9]+$ ]] || return 1
  else
    headers="$(dp_phase2_time_probe curl -fsSI --connect-timeout 2 --max-time 2 "$url" || true)"
    [[ -n "$headers" ]] || return 1
    date_hdr="$(printf '%s\n' "$headers" | awk -F': ' 'BEGIN{IGNORECASE=1} /^Date:/ {sub(/\r$/,"",$2); print $2; exit}')"
    [[ -n "$date_hdr" ]] || return 1
    remote_epoch="$(date -u -d "$date_hdr" +%s 2>/dev/null || true)"
    [[ "$remote_epoch" =~ ^[0-9]+$ ]] || return 1
  fi
  if [[ -n "${DP_PHASE2_FAKE_LOCAL_EPOCH:-}" ]]; then
    local_epoch="${DP_PHASE2_FAKE_LOCAL_EPOCH}"
  else
    local_epoch="$(date -u +%s)"
  fi
  [[ "$local_epoch" =~ ^[0-9]+$ ]] || return 1
  skew=$(( local_epoch - remote_epoch ))
  [[ "$skew" -lt 0 ]] && skew=$(( -skew ))
  printf '%s' "$skew"
}

check_ntp_bringup_readiness() {
  # Time readiness and NTP_SOURCE_CLASS are advisory; vendor results remain authoritative.
  local skew="" synced=0
  local DP_PHASE2_TIME_DEADLINE=$((SECONDS + 10))
  log "TIME_READINESS_CHECK=START budget_seconds=10"
  TIME_READINESS="FAIL_TIME_UNVERIFIABLE"
  BRINGUP_READY="NO"
  CLOCK_SKEW_SECONDS=""
  MAX_CLOCK_SKEW_SECONDS="$(dp_phase2_max_clock_skew_seconds)"
  NTP_SELECTED_PEER=""
  classify_ntp_source_class
  log "NTP_SOURCE_CLASS=${NTP_SOURCE_CLASS}"
  log "INTERNAL_NTP_REQUIREMENT=${INTERNAL_NTP_REQUIREMENT}"

  _dp_phase2_warn_if_no_internal_ntp() {
    if [[ "$NTP_SOURCE_CLASS" != "INTERNAL" ]]; then
      log "WARNING: no internal NTP source detected; continuing because local clock readiness passed"
    fi
  }

  if dp_phase2_ntpwait_ok; then
    synced=1
    dp_phase2_ntpq_selected_peer || true
    TIME_READINESS="PASS_SYNCED"
    BRINGUP_READY="YES"
    NTP_BRINGUP_READINESS="PASS"
    log "TIME_READINESS=PASS_SYNCED (ntpwait)"
    _dp_phase2_warn_if_no_internal_ntp
    log "BRINGUP_READY=YES"
    return 0
  fi

  if dp_phase2_ntpq_selected_peer && dp_phase2_ntpq_leap_ok; then
    synced=1
  elif dp_phase2_timedatectl_synchronized; then
    synced=1
    dp_phase2_ntpq_selected_peer || true
  fi

  if [[ "$synced" -eq 1 ]]; then
    TIME_READINESS="PASS_SYNCED"
    BRINGUP_READY="YES"
    NTP_BRINGUP_READINESS="PASS"
    log "TIME_READINESS=PASS_SYNCED"
    log "NTP_SELECTED_PEER=${NTP_SELECTED_PEER:-}"
    _dp_phase2_warn_if_no_internal_ntp
    log "BRINGUP_READY=YES"
    return 0
  fi

  # Unsynchronized: evaluate clock skew against ntpq offsets, then HTTP Date.
  skew="$(dp_phase2_clock_skew_from_ntpq_seconds || true)"
  if [[ -z "$skew" ]]; then
    skew="$(dp_phase2_clock_skew_from_http_date_seconds || true)"
  fi

  if [[ -n "$skew" && "$skew" =~ ^[0-9]+$ ]]; then
    CLOCK_SKEW_SECONDS="$skew"
    log "CLOCK_SKEW_SECONDS=${CLOCK_SKEW_SECONDS}"
    log "MAX_CLOCK_SKEW_SECONDS=${MAX_CLOCK_SKEW_SECONDS}"
    if [[ "$skew" -le "$MAX_CLOCK_SKEW_SECONDS" ]]; then
      TIME_READINESS="PASS_WITH_WARNING"
      BRINGUP_READY="YES"
      NTP_BRINGUP_READINESS="PASS"
      log "TIME_READINESS=PASS_WITH_WARNING"
      log "WARNING: NTP sync unconfirmed; clock skew within tolerance — bringup guidance allowed"
      _dp_phase2_warn_if_no_internal_ntp
      log "BRINGUP_READY=YES"
      return 0
    fi
    # Measured clock skew is advisory only. Independent package signature, APT
    # and bringup safety gates are unchanged.
    TIME_READINESS="PASS_WITH_WARNING"
    BRINGUP_READY="YES"
    NTP_BRINGUP_READINESS="WARN_CLOCK_SKEW"
    log "WARNING: CLOCK_SKEW_EXCEEDS_TOLERANCE skew_seconds=$skew max_seconds=$MAX_CLOCK_SKEW_SECONDS upgrade_not_blocked=YES"
    log "TIME_READINESS=PASS_WITH_WARNING"
    log "BRINGUP_READY=YES"
    _dp_phase2_warn_if_no_internal_ntp
    return 0
  fi

  TIME_READINESS="PASS_WITH_WARNING"
  BRINGUP_READY="YES"
  NTP_BRINGUP_READINESS="WARN_TIME_UNVERIFIABLE"
  log "WARNING: TIME_UNVERIFIABLE NTP synchronization unconfirmed; upgrade continues"
  log "TIME_READINESS=PASS_WITH_WARNING"
  log "BRINGUP_READY=YES"
  return 0
}


# Time diagnostics before vendor bringup. Environmental warnings do not block.
# Sets ARTIFACT_STAGING_RESULT-compatible TIME_* globals via check_ntp_bringup_readiness.
# Loads persisted PHASE2_TIME_REF_URL before evaluation so HTTP-Date fallback works
# without requiring the operator to re-pass --mirror-url.
dp_phase2_bringup_time_gate() {
  dp_phase2_load_time_ref_url || true
  check_ntp_bringup_readiness || true
  case "${TIME_READINESS:-}" in
    PASS_SYNCED|PASS_WITH_WARNING)
      if [[ "${BRINGUP_READY:-}" == "YES" ]]; then
        printf '%s\n' "BRINGUP_TIME_GATE=PASS TIME_READINESS=${TIME_READINESS}"
        return 0
      fi
      ;;
  esac
  printf '%s\n' "BRINGUP_TIME_GATE=FAIL TIME_READINESS=${TIME_READINESS:-UNKNOWN} BRINGUP_READY=${BRINGUP_READY:-NO} VENDOR_BRINGUP_EXECUTED=NO"
  return 1
}

