#!/usr/bin/env bash
# GUI client-command generation, menu helpers, worker IP validation.
# shellcheck disable=SC2218 # installer functions are dynamically sourced/stubbed below.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${ROOT}/scripts/install-dp-upgrade-mirror.sh"
COMMON="${ROOT}/scripts/lib/mirror_manager_common.sh"
ENGINE="${ROOT}/scripts/lib/mirror_install_engine.sh"

# shellcheck source=lib/portable_ip_policy.sh
source "${ROOT}/tests/lib/portable_ip_policy.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export MM_PROJECT_ROOT="$ROOT"
# Fixture mirror addresses are RFC 5737 documentation IPs that are not
# configured on the test host; skip the interface-presence check only.
export MM_HERMETIC_TEST_MODE=1
export SKIP_MIRROR_HOST_VALIDATE=1
export MM_LOG_DIR="$TMP/logs"
export MM_CONFIG_DIR="$TMP/config"
export MM_CONFIG_FILE="$TMP/config/dp-upgrade-mirror.conf"
export MM_STATUS_FILE="$TMP/config/status"
export MM_CLIENT_ROOT="$TMP/client"
mkdir -p "$MM_CLIENT_ROOT"
python3 "${ROOT}/scripts/lib/build_client_launchers.py" \
  --project-root "$ROOT" \
  --output-dir "$MM_CLIENT_ROOT" \
  --mirror-base-url "http://192.0.2.10" \
  --signing-fingerprint "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
    --expected-keyring-sha256 "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" \
      --expected-client-build-input-sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" >/dev/null
# shellcheck source=/dev/null
source "${ROOT}/scripts/lib/phase2_helper_generation.sh"
mkdir -p "${MM_CLIENT_ROOT}/lib"
install -m 0755 "${ROOT}/client/stage-dp-phase2.sh" "${MM_CLIENT_ROOT}/stage-dp-phase2.sh"
install -m 0755 "${ROOT}/client/bringup_py3_dp_lifecycle.sh" "${MM_CLIENT_ROOT}/bringup_py3_dp_lifecycle.sh"
for hf in dp-offline-source-product-version.sh dp-phase2-operation-progress.sh \
  dp-phase2-bringup-lifecycle.sh dp-phase2-ubuntu-prerequisites.sh \
  dp-phase2-time-readiness.sh dp-phase2-staging-contract.sh dp-phase2-post-bringup-migration.sh \
  dp-phase2-cluster-validation.sh
do
  install -m 0755 "${ROOT}/client/lib/${hf}" "${MM_CLIENT_ROOT}/lib/${hf}"
done
phase2_helper_generation_write "$MM_CLIENT_ROOT" >/dev/null
# shellcheck source=lib/phase2_bundle_trust_fixture.sh
source "${ROOT}/tests/lib/phase2_bundle_trust_fixture.sh"
phase2_trust_fixture_export_dp_phase2_root "$TMP" >/dev/null
phase2_trust_fixture_write_bundle_sidecar "$MM_DP_PHASE2_ROOT" "6.6.0" >/dev/null
phase2_upgrade_wrapper_write "$MM_CLIENT_ROOT" "http://192.0.2.10" "6.6.0" >/dev/null
export SCRIPT_DIR="${ROOT}/scripts"
mkdir -p "$MM_LOG_DIR" "$MM_CONFIG_DIR" "$MM_CLIENT_ROOT"
: >"$MM_STATUS_FILE"
PREPARATION_MODE=FULL
MIRROR_HTTP_URL="http://192.0.2.10"

LIB="$TMP/installer-lib.sh"
awk -v sd="${ROOT}/scripts" '
  /^SCRIPT_DIR=/ { print "SCRIPT_DIR=\"" sd "\""; next }
  /^main "\$@"$/ { next }
  { print }
' "$INSTALLER" >"$LIB"

# shellcheck disable=SC1090
source "$LIB"

# --- worker IP validation ---
ok="$(mm_validate_worker_ips '192.0.2.23, 192.0.2.24')" \
  || fail "valid cluster worker ips rejected"
[[ "$ok" == "192.0.2.23,192.0.2.24" ]] || fail "worker ips not normalized: $ok"
ok_mgmt="$(mm_validate_worker_ips '198.51.100.23,198.51.100.24')" \
  || fail "valid management worker ips rejected"
[[ "$ok_mgmt" == "198.51.100.23,198.51.100.24" ]] || fail "mgmt ips not normalized"
mm_validate_worker_ips '' >/dev/null 2>&1 && fail "empty worker ips accepted" || true
mm_validate_worker_ips '192.0.2.1;rm -rf /' >/dev/null 2>&1 && fail "metachar accepted" || true
pass "worker IP validation"

# No Mirror-side password input/storage. Legacy config fields are ignored and
# removed on save; routing still round-trips without any password.
! declare -F mm_validate_worker_ssh_password >/dev/null || fail "retired password validator remains"
PREPARATION_MODE=FULL
MIRROR_HTTP_URL="http://192.0.2.10"
WORKER_SSH_PASSWORD='synthetic-legacy-password'
DL_WORKER_IPS='192.0.2.23,192.0.2.25'
DA_WORKER_IPS='192.0.2.24,192.0.2.26'
mm_save_gui_config >/dev/null
! grep -q 'WORKER_SSH_PASSWORD=' "$MM_CONFIG_FILE" || fail "worker password persisted"
DL_WORKER_IPS=""; DA_WORKER_IPS=""
mm_load_gui_config
[[ -z "${WORKER_SSH_PASSWORD:-}" ]] || fail "legacy password remains loaded"
[[ "$DL_WORKER_IPS" == '192.0.2.23,192.0.2.25' ]] || fail "DL worker IPs not reloaded"
[[ "$DA_WORKER_IPS" == '192.0.2.24,192.0.2.26' ]] || fail "DA worker IPs not reloaded"
echo 'WORKER_PASSWORD_STORAGE=ABSENT'
pass "routing persists without worker passwords"

# --- Configuration: Preparation Mode only; no DP version fields ---
grep -q '"1" "Preparation Mode"' "$INSTALLER" || fail "Preparation Mode menu missing"
grep -q '"3" "DL Worker IP addresses"' "$INSTALLER" || fail "DL Worker IP menu item missing"
grep -q '"4" "DA Worker IP addresses"' "$INSTALLER" || fail "DA Worker IP menu item missing"
! grep -q 'Worker SSH Password (aella)' "$INSTALLER" || fail "retired password menu remains"
grep -q '"5" "Test R2 Connection"' "$INSTALLER" || fail "R2 connection test menu item missing"
grep -q '"6" "Save Configuration"' "$INSTALLER" || fail "Save Configuration menu item missing"
grep -q 'ACPS Username\|ACPS Password\|Test ACPS Connection' "$INSTALLER" \
  && fail "ACPS credential UI still present" || true
grep -q 'entered on each master at bringup execution' "$INSTALLER" \
  || fail "runtime-only credential help missing"
grep -qE 'Current DP Version|Starting DP Version"|Target DP Version|"DP Version"' "$INSTALLER" \
  && fail "DP version config fields still present" || true
footer="$(mm_config_footer_text)"
grep -Fxq 'Starting DP Version: 6.2.0 / 6.3.0 / 6.4.0 / 6.5.0' <<<"$footer" \
  || fail "exact footer starting line missing"
grep -Fxq 'Phase 2 Target:      6.6.0 (fixed)' <<<"$footer" \
  || fail "exact footer phase2 target line missing"
grep -Fxq 'DP OS version: 16.04' <<<"$footer" \
  || fail "exact footer DP OS line missing"
grep -Fq 'If the DP is already running Ubuntu 24.04, select Phase 2 Only.' <<<"$footer" \
  || fail "Phase 2 Only notice missing"
pass "Configuration uses Preparation Mode + exact footer"
PREPARATION_MODE=PHASE2_ONLY
phase2_footer="$(mm_config_footer_text)"
grep -Fxq 'DP OS version: 24.04' <<<"$phase2_footer" \
  || fail "Phase 2 Only footer must show Ubuntu 24.04"
! grep -Fq 'DP OS version: 16.04' <<<"$phase2_footer" \
  || fail "Phase 2 Only footer still shows Ubuntu 16.04"
PREPARATION_MODE=FULL
pass "Configuration footer follows the selected preparation mode"

# Menu height must fit Configuration instruction+footer (not a fixed +12 chrome).
# Match production: trailing blank line avoids newt clipping the last footer line.
config_text="Preparation Mode: Full OS Upgrade + Phase 2
Mirror Server IP: 192.0.2.10
DL Worker IPs: 192.0.2.23,192.0.2.25
DA Worker IPs: 192.0.2.24,192.0.2.26
Worker SSH password: entered on the DP at runtime
OS Core Source: Cloudflare R2
Phase 2 Source: Cloudflare R2

${footer}
"
config_text_lines="$(printf '%b' "$config_text" | wc -l)"
# mm_term_size normally overwrites HEIGHT/WIDTH via tput; pin sizes for this check.
mm_term_size() { :; }
HEIGHT=50 WIDTH=140
read -r cfg_h cfg_w cfg_list <<<"$(mm_calc_menu_size 8 74 8 "${config_text_lines}")"
# Whiptail text rows ≈ dialog_height - list_height - chrome(10).
cfg_text_rows=$((cfg_h - cfg_list - 10))
[[ "$cfg_text_rows" -ge "$config_text_lines" ]] \
  || fail "config menu text rows ${cfg_text_rows} < footer block ${config_text_lines} (h=${cfg_h} list=${cfg_list})"
HEIGHT=40 WIDTH=100
read -r cfg_h cfg_w cfg_list <<<"$(mm_calc_menu_size 8 74 8 "${config_text_lines}")"
cfg_text_rows=$((cfg_h - cfg_list - 10))
[[ "$cfg_text_rows" -ge "$config_text_lines" ]] \
  || fail "mid-term config menu clips footer (rows=${cfg_text_rows} need=${config_text_lines} h=${cfg_h} list=${cfg_list})"
grep -q 'text_lines' "$INSTALLER" || fail "mm_calc_menu_size missing text_lines sizing"
pass "Configuration menu height fits exact footer"

# Fixed target constant
mm_force_phase2_target
[[ "$TARGET_DP_VERSION" == "6.6.0" ]] || fail "forced target not 6.6.0"
[[ "$PHASE2_TARGET_VERSION" == "6.6.0" ]] || fail "PHASE2_TARGET_VERSION not 6.6.0"
TARGET_DP_VERSION=9.9.9
mm_force_phase2_target
[[ "$TARGET_DP_VERSION" == "6.6.0" ]] || fail "production override not forced back to 6.6.0"
pass "Phase 2 target fixed at 6.6.0"

# --- FULL mode command generation ---
PREPARATION_MODE=FULL
OUT="$TMP/cmds-full.txt"
gui_build_client_commands "http://192.0.2.10" "single" "" >"$OUT"

grep -q 'Supported Starting DP Versions: 6.2.0 / 6.3.0 / 6.4.0 / 6.5.0' "$OUT" \
  || fail "missing supported starting versions"
grep -q 'DP Target Version: 6.6.0' "$OUT" || fail "missing phase2 target header"
grep -q 'Upgrade: Ubuntu 16.04 → 24.04' "$OUT" || fail "missing OS upgrade header"
grep -q 'NAVIGATION' "$OUT" || fail "missing NAVIGATION help"
grep -q 'Home       Go to the top' "$OUT" || fail "missing Home navigation help"
grep -q 'End        Go to the bottom' "$OUT" || fail "missing End navigation help"
grep -q 'Commands are also saved to:' "$OUT" || fail "missing Commands saved to"
grep -q 'DP_OS_HOP_COMMAND_VERSION=WRAPPER_V1' "$OUT" || fail "missing WRAPPER_V1"
grep -q 'Copy and paste the following entire line into the DP terminal:' "$OUT" || fail "missing one-line copy guidance"
grep -q 'Do not copy only one or two lines' "$OUT" && fail "obsolete three-line Phase2 warning still present" || true
true  # OS-hop one-line guidance is now required
grep -q 'Visual wrapping does not insert a newline' "$OUT" && fail "obsolete wrap guidance still present" || true
grep -q 'STEP 0 — DP PRECHECK' "$OUT" || fail "missing DP precheck"
grep -qE 'STEP 1 — PAUSE|Step 1 — Pause' "$OUT" || fail "missing pause"
grep -q 'STEP 2 — POWER OFF / SNAPSHOT CHECKPOINT / POWER ON' "$OUT" || fail "missing powered-off snapshot gate"
full_precheck_ln="$(grep -n 'STEP 0 — DP PRECHECK' "$OUT" | head -1 | cut -d: -f1)"
full_pause_ln="$(grep -n 'STEP 1 — PAUSE DP' "$OUT" | head -1 | cut -d: -f1)"
full_snapshot_ln="$(grep -n 'STEP 2 — POWER OFF / SNAPSHOT CHECKPOINT / POWER ON' "$OUT" | head -1 | cut -d: -f1)"
full_hop_ln="$(grep -n 'STEP 3 — UBUNTU 16.04' "$OUT" | head -1 | cut -d: -f1)"
[[ "$full_precheck_ln" -lt "$full_pause_ln" && "$full_pause_ln" -lt "$full_snapshot_ln" && "$full_snapshot_ln" -lt "$full_hop_ln" ]] \
  || fail "FULL safety order must be precheck -> pause -> powered-off snapshot -> first OS hop"
pass "FULL safety order precheck -> pause -> powered-off snapshot -> upgrade"
grep -qE 'STEP 3 — UBUNTU 16.04 → 18.04|STEP 3 — UBUNTU 16.04 TO 18.04|Step 3 — Ubuntu 16.04 to 18.04' "$OUT" \
  || fail "missing hop 16→18"
grep -q 'The Xenial-to-Bionic client automatically sets the aella and root login' "$OUT" \
  || fail "missing automatic login shell guidance"
grep -qE 'STEP 4 — UBUNTU 18.04 → 20.04|STEP 4 — UBUNTU 18.04 TO 20.04|Step 4 — Ubuntu 18.04 to 20.04' "$OUT" \
  || fail "missing hop 18→20"
grep -qE 'STEP 5 — UBUNTU 20.04 → 22.04|STEP 5 — UBUNTU 20.04 TO 22.04|Step 5 — Ubuntu 20.04 to 22.04' "$OUT" \
  || fail "missing hop 20→22"
grep -qE 'STEP 6 — UBUNTU 22.04 → 24.04|STEP 6 — UBUNTU 22.04 TO 24.04|Step 6 — Ubuntu 22.04 to 24.04' "$OUT" \
  || fail "missing hop 22→24"
grep -qE 'STEP 7 — PHASE 2 STAGING|STEP 7 — STAGE DP 6.6.0|Step 7 — Stage DP 6.6.0 files' "$OUT" \
  || fail "missing stage"
grep -qE 'STEP 8 — DP 6.6.0 BRINGUP|STEP 8 — RUN DP 6.6.0 BRINGUP|Step 8 — Run DP 6.6.0 bringup' "$OUT" \
  || fail "missing bringup"
grep -qE 'STEP 9 — RESUME|Step 9 — Resume' "$OUT" || fail "missing resume"
grep -qE 'STEP 10 — VERIFY|Step 10 — Verify' "$OUT" || fail "missing health"
grep -q 'Verify bash login shells' "$OUT" && fail "manual shell verify step still present" || true
grep -q 'getent passwd aella root' "$OUT" && fail "manual getent shell command still present" || true
grep -q 'Show complete instructions' "$OUT" && fail "Show complete instructions still present" || true
grep -q 'Show Step 2 command block' "$OUT" && fail "Show Step submenu still present" || true
grep -q 'BEGIN STEP' "$OUT" && fail "BEGIN STEP markers must be removed" || true
grep -q 'END STEP' "$OUT" && fail "END STEP markers must be removed" || true
grep -qE '\\[[:space:]]*$' "$OUT" && fail "backslash continuations must not appear in Menu 7" || true
grep -q 'upgrade-xenial-to-bionic.sh' "$OUT" || fail "missing OS wrapper in commands"
# gpgv lives inside launcher, not operator command
grep -qE 'gpgv --keyring' "$OUT" && fail "gpgv must not appear in operator OS-hop command" || true
grep -q -- '--keyring ./public.gpg' "$OUT" && fail "gpgv must not use armored public.gpg" || true
grep -q "EXPECTED_FPR=" "$OUT" && fail "EXPECTED_FPR must not appear in Menu 7 OS-hop command" || true
grep -q 'mktemp -d' "$OUT" && fail "mktemp must not appear in Menu 7 operator command" || true
grep -q 'dp-launch-xenial-to-bionic.sh' "$OUT" && fail "launcher bootstrap leaked into Menu 7" || true
grep -q 'mktemp -d' "$MM_CLIENT_ROOT/dp-launch-xenial-to-bionic.sh" || fail "missing isolated workdir in launcher"
grep -q 'dp-client-command-runner.sh' "$MM_CLIENT_ROOT/dp-launch-xenial-to-bionic.sh" || fail "missing command runner in launcher"
grep -q 'rm -f "\$SCRIPT"' "$OUT" && fail "must not rm existing files before HTTP" || true
grep -Eq 'curl -fsSLO([[:space:]]|$)' "$OUT" && fail "naked curl -fsSLO present" || true
grep -q 'less -S' "$OUT" && fail "less pager guidance must be removed" || true
# Full mode must cover precheck/pause/powered-off-snapshot plus all upgrade steps.
for n in 0 1 2 3 4 5 6 7 8 9 10; do
  grep -qE "Step ${n} —|STEP ${n} —" "$OUT" || fail "missing step ${n}"
done
for script in \
  upgrade-phase2.sh \
  bringup_py3_dp_after_os_upgrade.sh
do
  grep -Fq "$script" "$OUT" || fail "missing script name: $script"
done
for hop in xenial-to-bionic bionic-to-focal focal-to-jammy jammy-to-noble; do
  grep -q "upgrade-${hop}.sh" "$OUT" || fail "missing wrapper ${hop}"
done
true  # SCRIPT binding lives inside launcher
grep -q 'dp-client-command-runner.sh' "$MM_CLIENT_ROOT/dp-launch-xenial-to-bionic.sh" || fail "missing command runner name in launcher"
grep -Fq -- '--source-dp-version' "$OUT" && fail "FULL command has --source-dp-version" || true
grep -Fq -- '--target-version' "$MM_CLIENT_ROOT/upgrade-phase2.sh" || fail "target version missing from phase2 wrapper"
grep -Fq -- '--mirror-url' "$MM_CLIENT_ROOT/upgrade-phase2.sh" || fail "mirror-url missing from phase2 wrapper"
if grep -E 'sudo bash.*"\$SCRIPT".*--same-version-recovery' "$MM_CLIENT_ROOT/upgrade-phase2.sh" >/dev/null 2>&1; then
  fail "normal phase2 wrapper must not force same-version-recovery"
fi
[[ -f "$MM_CLIENT_ROOT/upgrade-phase2-same-version-recovery.sh" ]] \
  || fail "explicit recovery wrapper missing"
grep -Fq 'CONFIRM_SAME_VERSION_RECOVERY=YES' \
  "$MM_CLIENT_ROOT/upgrade-phase2-same-version-recovery.sh" \
  || fail "recovery wrapper missing confirmation gate"
grep -Fq -- '--target-version' "$OUT" && fail "target-version leaked into Menu 7" || true
hop_count="$(grep -cE '^cd /home/aella && curl -fsSLo upgrade-' "$OUT" || true)"
[[ "$hop_count" -eq 5 ]] || fail "expected four OS wrappers + phase2 wrapper, got ${hop_count}"
mirror_count="$(grep -c "http://192.0.2.10/client/upgrade-" "$OUT" || true)"
[[ "$mirror_count" -ge 5 ]] || fail "expected wrapper URLs, got ${mirror_count}"
second_cmd="$(gui_client_hop_command_line "http://192.0.2.20" "dp-offline-upgrade-xenial-to-bionic.sh")"
[[ "$(printf '%s\n' "$second_cmd" | wc -l | tr -d ' ')" == "1" ]] \
  || fail "hop command_line must be one physical line"
[[ "$second_cmd" == *"http://192.0.2.20/client/upgrade-xenial-to-bionic.sh"* ]] \
  || fail "second fixture URL missing from hop command"
grep -q 'License is valid' "$OUT" || fail "license check missing"
grep -q 'System Ready (DA/DR)' "$OUT" || fail "DA/DR System Ready guidance missing"
pass "FULL mode client commands"

# --- PHASE2_ONLY mode: no OS hops ---
PREPARATION_MODE=PHASE2_ONLY
P2_OUT="$TMP/cmds-p2.txt"
gui_build_client_commands "http://192.0.2.10" "single" "" >"$P2_OUT"
grep -q 'DP Phase 2 Upgrade Commands' "$P2_OUT" || fail "phase2 title missing"
grep -q 'Required OS: Ubuntu 24.04' "$P2_OUT" || fail "required OS missing"
grep -q 'Ubuntu 16.04 to 18.04\|UBUNTU 16.04 TO 18.04\|UBUNTU 16.04 → 18.04' "$P2_OUT" && fail "PHASE2_ONLY still has OS hops" || true
grep -q 'dp-offline-upgrade-xenial-to-bionic' "$P2_OUT" && fail "PHASE2_ONLY hop script present" || true
grep -q 'STEP 0 — DP PRECHECK' "$P2_OUT" || fail "PHASE2_ONLY precheck missing"
grep -q 'STEP 1 — PAUSE DP' "$P2_OUT" || fail "PHASE2_ONLY pause missing"
grep -q 'STEP 2 — POWER OFF / SNAPSHOT CHECKPOINT / POWER ON' "$P2_OUT" || fail "PHASE2_ONLY powered-off snapshot gate missing"
p2_precheck_ln="$(grep -n 'STEP 0 — DP PRECHECK' "$P2_OUT" | head -1 | cut -d: -f1)"
p2_pause_ln="$(grep -n 'STEP 1 — PAUSE DP' "$P2_OUT" | head -1 | cut -d: -f1)"
p2_snapshot_ln="$(grep -n 'STEP 2 — POWER OFF / SNAPSHOT CHECKPOINT / POWER ON' "$P2_OUT" | head -1 | cut -d: -f1)"
p2_prereq_ln="$(grep -n 'STEP 3 — VERIFY UBUNTU 24.04 AND PREREQUISITES' "$P2_OUT" | head -1 | cut -d: -f1)"
[[ "$p2_precheck_ln" -lt "$p2_pause_ln" && "$p2_pause_ln" -lt "$p2_snapshot_ln" && "$p2_snapshot_ln" -lt "$p2_prereq_ln" ]] \
  || fail "PHASE2_ONLY safety order must be precheck -> pause -> powered-off snapshot -> prerequisites"
pass "PHASE2_ONLY safety order precheck -> pause -> powered-off snapshot -> prerequisites"
grep -qE 'STEP 4 — PHASE 2 STAGING|STEP 4 — STAGE DP 6.6.0|Step 4 — Stage DP 6.6.0 files' "$P2_OUT" \
  || fail "phase2 stage step missing"
grep -qE 'STEP 5 — DP 6.6.0 BRINGUP|STEP 5 — RUN DP 6.6.0 BRINGUP|Step 5 — Run DP 6.6.0 bringup' "$P2_OUT" \
  || fail "phase2 bringup missing"
grep -q 'upgrade-phase2.sh' "$P2_OUT" || fail "phase2 wrapper missing from PHASE2_ONLY commands"
grep -Fq -- '--same-version-recovery' "$P2_OUT" && fail "same-version-recovery leaked into PHASE2_ONLY Menu 7" || true
grep -q 'BEGIN STEP\|BEGIN PHASE' "$P2_OUT" && fail "phase2 still has BEGIN markers" || true
pass "PHASE2_ONLY omits OS hop commands"

# Exercise the exact operator preflight, including the displayed paste block.
if python3 - "$ROOT" "$P2_OUT" "$TMP" <<'PY_PREFLIGHT'
from pathlib import Path
import os
import shlex
import subprocess
import sys

root, canonical_doc, tmp = map(Path, sys.argv[1:])
text = canonical_doc.read_text()
section = text.split("STEP 3 — VERIFY UBUNTU 24.04 AND PREREQUISITES", 1)[1].split("STEP 4 —", 1)[0]
commands = [line for line in section.splitlines()
            if line.startswith(("( set -euo pipefail;", "set -euo pipefail;"))]
assert len(commands) == 1, "one canonical prerequisite command required"
canonical = commands[0] + "\n"
display_doc = tmp / "preflight-display.txt"
subprocess.run(["bash", str(root / "scripts/ubuntu-offline-mirror-entrypoint.sh"),
                "--format-menu7", str(canonical_doc), str(display_doc)], check=True,
               capture_output=True, text=True)
display_section = display_doc.read_text().split(
    "STEP 3 — VERIFY UBUNTU 24.04 AND PREREQUISITES", 1)[1].split("STEP 4 —", 1)[0]
assert "Copy and paste all 3 lines together" in display_section
display_lines = display_section.strip().splitlines()[-3:]
assert len(display_lines) == 3
assert all(line.endswith("\\") for line in display_lines[:2])
assert not display_lines[-1].endswith("\\")
display = "\n".join(display_lines) + "\n"
assert display.replace("\\\n", "") == canonical, "display must preserve command bytes"
subprocess.run(["bash", "-n"], input=display, text=True, check=True)

fakebin = tmp / "preflight-bin"
fakebin.mkdir()
tools = {
    "getent": r"""#!/usr/bin/env bash
case "$PREFLIGHT_CASE" in
  bad_shell) printf 'aella:x:1000:1000::/home/aella:/bin/false\n' ;;
  stellar_cli) printf 'aella:x:1000:1000::/home/aella:/usr/bin/aella_cli\n' ;;
  usr_bin_bash) printf 'aella:x:1000:1000::/home/aella:/usr/bin/bash\n' ;;
  missing_account) exit 2 ;;
  *) printf 'aella:x:1000:1000::/home/aella:/bin/bash\n' ;;
esac
[[ "$PREFLIGHT_CASE" == missing_root ]] || printf 'root:x:0:0:root:/root:%s\n' "$(if [[ "$PREFLIGHT_CASE" == bad_root_shell ]]; then printf /bin/false; else printf /bin/bash; fi)"
""",
    "df": r"""#!/usr/bin/env bash
[[ "$PREFLIGHT_CASE" != df_error ]] || exit 1
value=$((100*1024**3))
if [[ "$PREFLIGHT_CASE" == root_space && "${!#}" == / ]]; then value=$((20*1024**3-1)); fi
if [[ "$PREFLIGHT_CASE" == data_space && "${!#}" == /opt/aelladata ]]; then value=$((70*1024**3-1)); fi
printf 'Avail\n%s\n' "$value"
""",
    "ps": r"""#!/usr/bin/env bash
case "$PREFLIGHT_CASE" in
  package_busy) printf '12345 1 apt-get apt-get update\n'; exit 0 ;;
  package_read_only) printf '12345 1 dpkg dpkg --print-architecture\n'; exit 0 ;;
  ps_error) exit 2 ;;
  *) exit 0 ;;
esac
""",
}
for name, body in tools.items():
    path = fakebin / name
    path.write_text(body)
    path.chmod(0o755)
env = dict(os.environ, PATH=str(fakebin) + os.pathsep + os.environ["PATH"])
os_release = tmp / "preflight-os-release"
command_file = tmp / "preflight-command.sh"
runner = r"""set +e
set +u
set +o pipefail
before_flags="$-"
source "$1"
rc=$?
[[ "$-" == "$before_flags" ]] || exit 97
[[ "$(set -o | awk '$1=="pipefail"{print $2}')" == off ]] || exit 98
printf 'CALLER_OPTIONS=UNCHANGED\n'
exit "$rc"
"""
cases = [
    ("success", None), ("stellar_cli", None), ("usr_bin_bash", None),
    ("wrong_os", "OS"), ("missing_os_field", "OS"),
    ("bad_shell", "LOGIN_SHELL"), ("missing_account", "LOGIN_SHELL"),
    ("missing_root", "LOGIN_SHELL"), ("bad_root_shell", "LOGIN_SHELL"),
    ("root_space", "SPACE"), ("data_space", "SPACE"), ("df_error", "SPACE"),
    ("package_busy", "PACKAGE_ACTIVITY"), ("package_read_only", None), ("ps_error", "PACKAGE_ACTIVITY"),
]
for case, failed_check in cases:
    os_release.write_text(
        "ID=ubuntu\nVERSION_ID=" + ("22.04" if case == "wrong_os" else "24.04") + "\n"
        + ("" if case == "missing_os_field" else "VERSION_CODENAME=noble\n"))
    command_file.write_text(display.replace("/etc/os-release", shlex.quote(str(os_release))))
    result = subprocess.run(["bash", "-c", runner, "preflight-test", str(command_file)],
                            env=dict(env, PREFLIGHT_CASE=case), capture_output=True,
                            text=True, timeout=10)
    output = result.stdout + result.stderr
    assert "CALLER_OPTIONS=UNCHANGED" in output, (case, result.returncode, output)
    if failed_check is None:
        assert result.returncode == 0, output
        for check in ("OS", "LOGIN_SHELL", "SPACE", "PACKAGE_ACTIVITY"):
            assert check + "=PASS" in output, output
        assert "PHASE2_PREFLIGHT=PASS" in output, output
    else:
        assert result.returncode != 0, (case, output)
        assert "PHASE2_PREFLIGHT=FAIL check=" + failed_check in output, (case, output)
        assert "PHASE2_PREFLIGHT=PASS" not in output, (case, output)
    if case == "root_space":
        assert "root_bytes=21474836479(required=21474836480)" in output, output
    if case == "data_space":
        assert "data_bytes=75161927679(required=75161927680)" in output, output
    print("PASS: displayed preflight " + case)
PY_PREFLIGHT
then
  pass "Phase 2 preflight: three-line paste, results, fail-closed checks, caller options"
else
  fail "Phase 2 preflight display/execution"
fi

# Required wrappers: FULL needs all five; PHASE2_ONLY needs upgrade-phase2.sh.
READY_FULL="$TMP/ready-full"
cp -a "$MM_CLIENT_ROOT" "$READY_FULL"
if mm_client_files_ready "$READY_FULL" 2>/dev/null; then
  pass "FULL seeded client with wrappers is ready"
else
  # Synthetic launcher tree may lack signed hop clients; wrapper presence still required.
  [[ -f "${READY_FULL}/upgrade-xenial-to-bionic.sh" ]] \
    && [[ -f "${READY_FULL}/upgrade-phase2.sh" ]] \
    && pass "FULL required wrappers present" \
    || fail "FULL required wrappers missing"
fi
rm -f "${READY_FULL}/upgrade-jammy-to-noble.sh"
if mm_client_files_ready "$READY_FULL" 2>/dev/null; then
  fail "FULL readiness passed with missing OS wrapper"
else
  pass "missing required OS wrapper makes FULL readiness FAIL"
fi
READY_P2="$TMP/ready-p2"
mkdir -p "${READY_P2}/lib"
cp -a "${MM_CLIENT_ROOT}/stage-dp-phase2.sh" "${READY_P2}/stage-dp-phase2.sh"
cp -a "${MM_CLIENT_ROOT}/stage-dp-phase2.sh.sha256" "${READY_P2}/stage-dp-phase2.sh.sha256" 2>/dev/null || \
  (cd "$READY_P2" && sha256sum stage-dp-phase2.sh >stage-dp-phase2.sh.sha256)
cp -a "${MM_CLIENT_ROOT}/bringup_py3_dp_lifecycle.sh" "${READY_P2}/bringup_py3_dp_lifecycle.sh"
cp -a "${MM_CLIENT_ROOT}/lib/." "${READY_P2}/lib/"
cp -a "${MM_CLIENT_ROOT}/phase2-helper-generation.manifest" "${READY_P2}/phase2-helper-generation.manifest"
cp -a "${MM_CLIENT_ROOT}/upgrade-phase2.sh" "${READY_P2}/upgrade-phase2.sh"
cp -a "${MM_CLIENT_ROOT}/upgrade-phase2.sh.sha256" "${READY_P2}/upgrade-phase2.sh.sha256"
cp -a "${MM_CLIENT_ROOT}/upgrade-phase2-same-version-recovery.sh" \
  "${READY_P2}/upgrade-phase2-same-version-recovery.sh"
cp -a "${MM_CLIENT_ROOT}/upgrade-phase2-same-version-recovery.sh.sha256" \
  "${READY_P2}/upgrade-phase2-same-version-recovery.sh.sha256" 2>/dev/null || true
if mm_client_files_ready_phase2 "$READY_P2"; then
  pass "PHASE2_ONLY required wrapper present"
else
  fail "PHASE2_ONLY helper set with wrapper should be ready"
fi
rm -f "${READY_P2}/upgrade-phase2.sh"
if mm_client_files_ready_phase2 "$READY_P2"; then
  fail "PHASE2_ONLY readiness passed without upgrade-phase2.sh"
else
  pass "missing upgrade-phase2.sh makes PHASE2_ONLY readiness FAIL"
fi
mm_http_probe_ok() {
  local url="$1"
  [[ "$url" == *"/client/upgrade-phase2.sh" ]] && return 1
  return 0
}
mm_http_publication_identity_ok() { return 0; }
mm_phase2_paths() { MM_WF_PHASE2_STABLE="dp_bundle_6.6.0-current.tar"; }
TARGET_DP_VERSION=6.6.0
PHASE2_TARGET_VERSION=6.6.0
PREPARATION_MODE=FULL
if mm_http_required_urls_ok; then
  fail "HTTP readiness passed without upgrade-phase2.sh probe"
else
  pass "missing wrapper over HTTP makes readiness FAIL"
fi
mm_http_probe_ok() { return 0; }
PREPARATION_MODE=PHASE2_ONLY

# Forbidden strings (no historical environment-IP denylist — portable policy below)
for bad in \
  CLIENT_DOWNLOAD_SOURCE CLIENT_R2_ACCESS CLIENT_ACPS_ACCESS \
  PROJECT_ROLLBACK_SUPPORTED 'Repeat similarly' '<mirror-ip>' \
  'Worker management IPs' '--source-dp-version' \
  'Current DP Version' 'Target DP Version'
do
  if grep -Fq -- "$bad" "$OUT"; then
    fail "forbidden string present in FULL: $bad"
  fi
  if grep -Fq -- "$bad" "$P2_OUT"; then
    fail "forbidden string present in PHASE2_ONLY: $bad"
  fi
done
pass "forbidden strings absent"

# Generated Menu 7 / client commands must not embed non-portable IPs.
portable_ip_policy_assert_file "menu7-full" "$OUT" \
  || fail "FULL client commands contain non-portable IP literals"
portable_ip_policy_assert_file "menu7-phase2-only" "$P2_OUT" \
  || fail "PHASE2_ONLY client commands contain non-portable IP literals"
pass "generated Menu 7 commands use portable IP policy"

# Cluster bringup: DL master workers + password configured (runtime prompt; no plaintext)
CLUSTER_OUT="$TMP/cluster-dl.txt"
PREPARATION_MODE=FULL
WORKER_SSH_PASSWORD='customer-password'
gui_build_client_commands "http://192.0.2.10" "cluster" "192.0.2.23,192.0.2.25" "" \
  "customer-password" >"$CLUSTER_OUT"
grep -q -- '--worker-ips' "$CLUSTER_OUT" || fail "DL --worker-ips missing"
grep -Fq '192.0.2.23' "$CLUSTER_OUT" && grep -Fq '192.0.2.25' "$CLUSTER_OUT" \
  || fail "DL worker ips missing"
grep -q -- '--prompt-worker-password' "$CLUSTER_OUT" || fail "DL --prompt-worker-password missing"
grep -Fq 'customer-password' "$CLUSTER_OUT" && fail "DL plaintext password embedded" || true
grep -q 'The command prompts for the worker SSH password at runtime' "$CLUSTER_OUT" \
  || fail "DL runtime password prompt guidance missing"
grep -q 'Cluster IP addresses are recommended' "$CLUSTER_OUT" || fail "cluster IP recommendation missing"
grep -qE 'Management or cluster IPs may be used|Management IP addresses or cluster IP addresses can be used' "$CLUSTER_OUT" \
  || fail "mgmt/cluster IP support missing"
pass "DL cluster bringup command"

assert_cluster_bringup_prompt() {
  # Interactive prompt model: password never embedded; lifecycle owns prompt.
  local file="$1" expect_ips="$2" password="${3:-}"
  local ip
  grep -q -- '--worker-ips' "$file" || fail "missing --worker-ips in cluster output"
  IFS=',' read -r -a ips <<<"$expect_ips"
  for ip in "${ips[@]}"; do
    ip="${ip// /}"
    [[ -n "$ip" ]] || continue
    grep -Fq "$ip" "$file" || fail "worker ip missing: ${ip}"
  done
  grep -q -- '--prompt-worker-password' "$file" || fail "missing --prompt-worker-password flag"
  grep -q -- '--worker-password-file' "$file" && fail "unexpected --worker-password-file in Menu 7" || true
  grep -q -- 'mktemp' "$file" && fail "unexpected mktemp password orphan in Menu 7" || true
  grep -q -- '--worker-password ' "$file" && fail "unexpected --worker-password argv in cluster command" || true
  if [[ -n "$password" ]]; then
    grep -Fq -- "$password" "$file" && fail "plaintext password present in command output" || true
  fi
}

assert_single_bringup_no_workers() {
  local file="$1"
  local line
  line="$(grep -E 'bringup_py3_dp_after_os_upgrade\.sh' "$file" | head -1)"
  [[ -n "$line" ]] || fail "missing single bringup line"
  printf '%s\n' "$line" | grep -q -- '--worker-ips' && fail "unexpected --worker-ips" || true
  printf '%s\n' "$line" | grep -q -- '--worker-password' && fail "unexpected --worker-password" || true
}

assert_cluster_bringup_prompt "$CLUSTER_OUT" "192.0.2.23,192.0.2.25" "customer-password"
pass "DL worker-ips present; password not embedded"

# DA master workers use the same configured password (prompt; not embedded)
DA_OUT="$TMP/cluster-da.txt"
gui_build_client_commands "http://192.0.2.10" "cluster" "" "192.0.2.24,192.0.2.26" \
  "customer-password" >"$DA_OUT"
grep -q -- '--worker-ips' "$DA_OUT" || fail "DA --worker-ips missing"
grep -Fq '192.0.2.24' "$DA_OUT" && grep -Fq '192.0.2.26' "$DA_OUT" \
  || fail "DA worker ips missing"
assert_cluster_bringup_prompt "$DA_OUT" "192.0.2.24,192.0.2.26" "customer-password"
pass "DA worker-ips present; password not embedded"

# DL and DA cluster commands are emitted together from one configuration.
DUAL_OUT="$TMP/cluster-dual.txt"
gui_build_client_commands "http://192.0.2.10" "cluster" \
  "192.0.2.23,192.0.2.25" "192.0.2.24,192.0.2.26" \
  "customer-password" >"$DUAL_OUT"
[[ "$(grep -cE 'bringup_py3_dp_after_os_upgrade\.sh|--prompt-worker-password' "$DUAL_OUT" || true)" -ge 2 ]] \
  || fail "dual cluster output must contain DL and DA bringup prompts"
grep -q 'STEP 8A — DL CLUSTER MASTER' "$DUAL_OUT" || fail "STEP 8A missing"
grep -q 'STEP 8B — DA CLUSTER MASTER' "$DUAL_OUT" || fail "STEP 8B missing"
grep -Fq '192.0.2.23' "$DUAL_OUT" && grep -Fq '192.0.2.25' "$DUAL_OUT" \
  || fail "dual DL worker list missing"
grep -Fq '192.0.2.24' "$DUAL_OUT" && grep -Fq '192.0.2.26' "$DUAL_OUT" \
  || fail "dual DA worker list missing"
grep -Fq 'customer-password' "$DUAL_OUT" && fail "dual plaintext password embedded" || true
pass "dual DL/DA cluster bringup commands"

# No workers: no --worker-ips / --worker-password
assert_single_bringup_no_workers "$OUT"
pass "single-node bringup omits worker flags"

# Cluster command generation uses no stored password
set +e
gui_build_client_commands "http://192.0.2.10" "cluster" "192.0.2.23" "" "" \
  >"$TMP/cluster-nopass.txt" 2>"$TMP/cluster-nopass.err"
nopass_rc=$?
set -e
[[ "$nopass_rc" -eq 0 ]] || fail "cluster should generate without a stored password"
grep -q -- '--prompt-worker-password' "$TMP/cluster-nopass.txt" || fail "runtime prompt missing"
pass "cluster generation uses runtime-only password"

# Special-character passwords must NOT appear in generated command output
for spec_pass in 'Test123!' 'Abc$123!' 'worker@Pass#2026' 'A&b!c$123'; do
  spec_out="$TMP/cluster-spec.txt"
  gui_build_client_commands "http://192.0.2.10" "cluster" "192.0.2.23" "" \
    "$spec_pass" >"$spec_out"
  assert_cluster_bringup_prompt "$spec_out" "192.0.2.23" "$spec_pass"
done
pass "special-character worker passwords not embedded in generated command"

# Config save: PREPARATION_MODE, no TARGET_DP_VERSION / CURRENT / ACPS creds
PREPARATION_MODE=FULL
MIRROR_HTTP_URL="http://192.0.2.10"
mm_save_gui_config >/dev/null
grep -q '^PREPARATION_MODE=FULL$' "$MM_CONFIG_FILE" || fail "PREPARATION_MODE not saved"
grep -q 'TARGET_DP_VERSION' "$MM_CONFIG_FILE" && fail "TARGET_DP_VERSION still written" || true
grep -q 'CURRENT_DP_VERSION' "$MM_CONFIG_FILE" && fail "CURRENT_DP_VERSION still written" || true
grep -qE 'ACPS_USERNAME=|ACPS_PASSWORD=' "$MM_CONFIG_FILE" \
  && fail "ACPS credentials still written" || true
# Legacy ignored
cat >"$MM_CONFIG_FILE" <<EOF
CURRENT_DP_VERSION=6.3.0
SOURCE_DP_VERSION=6.3.0
TARGET_DP_VERSION=9.9.9
PREPARATION_MODE=PHASE2_ONLY
ACPS_USERNAME=u
ACPS_PASSWORD=p
MIRROR_HTTP_URL=http://192.0.2.10
EOF
chmod 600 "$MM_CONFIG_FILE"
mm_load_gui_config
[[ "$PREPARATION_MODE" == "PHASE2_ONLY" ]] || fail "PHASE2_ONLY not loaded"
[[ "$TARGET_DP_VERSION" == "6.6.0" ]] || fail "legacy TARGET not forced to 6.6.0"
[[ -z "${CURRENT_DP_VERSION:-}" ]] || fail "CURRENT not unset"
mm_config_ready || fail "config_ready should pass without source version"
# Save migrates away obsolete ACPS credential keys.
mm_save_gui_config >/dev/null
grep -qE 'ACPS_USERNAME=|ACPS_PASSWORD=' "$MM_CONFIG_FILE" \
  && fail "save must strip legacy ACPS credentials" || true
pass "config save/load ignores legacy versions; mode required"

# Mode change stale commands
PREPARATION_MODE=FULL
mm_save_gui_config >/dev/null
mkdir -p "$(dirname "$(mm_client_commands_file)")"
echo stale >"$(mm_client_commands_file)"
chmod 644 "$(mm_client_commands_file)"
PREPARATION_MODE=PHASE2_ONLY
mm_save_gui_config >/dev/null
[[ ! -f "$(mm_client_commands_file)" ]] || fail "stale command file not removed on mode change"
pass "mode change invalidates client commands file"

# Configuration saves share the publication lock with Menu 2/3/7.
export MM_LOCK_FILE="$TMP/publication.lock"
PREPARATION_MODE=FULL
MIRROR_SERVER_IP="192.0.2.10"
MIRROR_HTTP_URL="http://192.0.2.10"
mm_save_gui_config_full >/dev/null
config_before_lock="$(sha256sum "$MM_CONFIG_FILE" | awk '{print $1}')"
config_lock_held="$TMP/config-lock-held"
rm -f "$config_lock_held"
(
  exec 9>"$MM_LOCK_FILE"
  flock -x 9
  : >"$config_lock_held"
  sleep 2
) &
config_lock_pid=$!
for _ in $(seq 1 200); do
  [[ -f "$config_lock_held" ]] && break
  sleep 0.01
done
[[ -f "$config_lock_held" ]] || fail "configuration lock holder did not start"
MIRROR_SERVER_IP="192.0.2.11"
MIRROR_HTTP_URL="http://192.0.2.11"
if mm_save_gui_config_full >/dev/null 2>&1; then
  fail "configuration save bypassed concurrent publication lock"
fi
config_after_lock="$(sha256sum "$MM_CONFIG_FILE" | awk '{print $1}')"
[[ "$config_before_lock" == "$config_after_lock" ]] \
  || fail "blocked configuration save mutated config"
wait "$config_lock_pid"
MIRROR_SERVER_IP="192.0.2.10"
MIRROR_HTTP_URL="http://192.0.2.10"
pass "configuration save serialized by publication lock"
echo "CONFIG_SAVE_PUBLICATION_LOCK=PASS"

# Menu 7: consumes saved DL/DA worker configuration; no topology/IP prompt.
PREPARATION_MODE=FULL
MIRROR_HTTP_URL="http://192.0.2.10"
MIRROR_SERVER_IP="192.0.2.10"
# Persist FULL before stubbing save — gui_client_instructions reloads config.
mm_save_gui_config >/dev/null
# Seed generation-bound readiness so Menu 7 preflight passes.
# The current FULL-mode preflight also checks the Menu 4 selective pool
# witness. Keep that real fail-closed guard active: seed a small local pool
# and its matching readiness receipt instead of stubbing the validator.
export MM_SELECTIVE_ROOT="$TMP/selective"
for hop in xenial-to-bionic bionic-to-focal focal-to-jammy jammy-to-noble; do
  mkdir -p "$MM_SELECTIVE_ROOT/hops/$hop/ubuntu/pool/main/f/fixture"
  printf 'menu7 fixture %s\n' "$hop" \
    >"$MM_SELECTIVE_ROOT/hops/$hop/ubuntu/pool/main/f/fixture/fixture.deb"
done
mm_status_set READINESS_POOL_WITNESS "$(mm_selective_pool_witness)"
export MM_WORKFLOW_FILE="$TMP/config/dp-upgrade-workflow.state"
mm_wf_ensure_file
mm_status_set HTTP_DISTRIBUTION ENABLED
mm_status_set UPGRADE_READINESS PASS
mm_wf_set_many \
  "WORKFLOW_STATE=READINESS_VERIFIED" \
  "CONFIG_SHA256=$(mm_wf_config_sha256)" \
  "PREPARATION_MODE=FULL" \
  "MIRROR_SERVER_IP=192.0.2.10" \
  "MIRROR_HTTP_URL=http://192.0.2.10" \
  "CLIENT_SET_GENERATION_ID=gen-test-1" \
  "CLIENT_SIGNING_FINGERPRINT=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
  "HTTP_PUBLICATION_GENERATION_ID=gen-test-1" \
  "READINESS_VERIFIED_GENERATION_ID=gen-test-1"
export MM_SKIP_HTTP_VALIDATE=1
# Selective generation binding is covered by test_post_promotion_generation_binding.sh.
# This Menu 7 section asserts viewer/command presentation, not selective freshness.
mm_wf_selective_generation_current() { return 0; }
# Fixture RFC5737 mirror IP is not on this host; URL resolution is covered elsewhere.
mm_client_mirror_url() { printf '%s\n' "${MIRROR_HTTP_URL:-http://192.0.2.10}"; return 0; }
# Satisfy launcher readiness for Menu 7 preflight (FULL mode).
{
  cat <<EOF
CLIENT_SET_GENERATION_ID=gen-test-1
CLIENT_SIGNING_FINGERPRINT=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
MIRROR_HTTP_URL=http://192.0.2.10
CLIENT_MIRROR_BASE_URL=http://192.0.2.10
PREPARATION_MODE=FULL
CLIENT_LAUNCHER_SCHEMA_VERSION=1
EOF
  for hop in xenial-to-bionic bionic-to-focal focal-to-jammy jammy-to-noble; do
    name="dp-launch-${hop}.sh"
    sha="$(sha256sum "${MM_CLIENT_ROOT}/${name}" | awk '{print $1}')"
    key="CLIENT_LAUNCHER_$(printf '%s' "$hop" | tr 'a-z-' 'A-Z_')_SHA256"
    printf '%s=%s\n' "$key" "$sha"
    wname="upgrade-${hop}.sh"
    sha="$(sha256sum "${MM_CLIENT_ROOT}/${wname}" | awk '{print $1}')"
    key="CLIENT_WRAPPER_$(printf '%s' "$hop" | tr 'a-z-' 'A-Z_')_SHA256"
    printf '%s=%s\n' "$key" "$sha"
  done
  printf 'CLIENT_WRAPPER_PHASE2_SHA256=%s\n' \
    "$(sha256sum "${MM_CLIENT_ROOT}/upgrade-phase2.sh" | awk '{print $1}')"
} >"${MM_CLIENT_ROOT}/client-set.env"
mm_client_set_current_source() { return 0; }
mm_client_launchers_ready() { return 0; }
MENU7_TRACE="$TMP/menu7.trace"
: >"$MENU7_TRACE"
INPUTBOX_COUNT=0
TEXTBOX_COUNT=0
MENU7_TEXTBOX_COUNT=0
mm_whiptail_input() {
  INPUTBOX_COUNT=$((INPUTBOX_COUNT + 1))
  printf 'INPUT\t%s\n' "$*" >>"$MENU7_TRACE"
  fail "unexpected input prompt on single path: $*"
}
# NOTE: $(mm_whiptail_menu) runs in a subshell — do not rely on call counters.
mm_whiptail_menu() {
  printf 'MENU\t%s\n' "$1" >>"$MENU7_TRACE"
  fail "Menu 7 must not ask topology or worker IPs: $1"
}
mm_whiptail_textbox() {
  TEXTBOX_COUNT=$((TEXTBOX_COUNT + 1))
  printf 'TEXTBOX\t%s\t%s\n' "$1" "$2" >>"$MENU7_TRACE"
  return 0
}
mm_menu7_textbox() {
  MENU7_TEXTBOX_COUNT=$((MENU7_TEXTBOX_COUNT + 1))
  printf 'MENU7_TEXTBOX\t%s\t%s\n' "$1" "$2" >>"$MENU7_TRACE"
  return 0
}
mm_whiptail_msg() { printf 'MSG\t%s\n' "$*" >>"$MENU7_TRACE"; return 0; }
load_mirror_defaults() { :; }
engine_resolve_paths() { :; }
mm_save_gui_config() { return 0; }
engine_http_local_smoke() { return 0; }
engine_http_advertised_smoke() { return 0; }
mm_http_completed() { return 0; }
rm -f "$(mm_client_commands_file)"

# A concurrent publication/configuration mutation must block Menu 7 before it
# can mint a command file.
menu7_lock_held="$TMP/menu7-lock-held"
rm -f "$menu7_lock_held"
(
  exec 9>"$MM_LOCK_FILE"
  flock -x 9
  : >"$menu7_lock_held"
  sleep 2
) &
menu7_lock_pid=$!
for _ in $(seq 1 200); do
  [[ -f "$menu7_lock_held" ]] && break
  sleep 0.01
done
[[ -f "$menu7_lock_held" ]] || fail "menu7 lock holder did not start"
gui_client_instructions
[[ ! -f "$(mm_client_commands_file)" ]] \
  || fail "Menu 7 minted a command while publication lock was busy"
grep -q 'BLOCK_REASON=PUBLICATION_LOCK_BUSY' "$MENU7_TRACE" || {
  cat "$MENU7_TRACE" >&2
  fail "Menu 7 did not report publication lock contention"
}
wait "$menu7_lock_pid"
echo "MENU7_CONCURRENT_PUBLICATION_LOCK=PASS"

# Deterministically mutate config between the first preflight and lock acquire.
# Menu 7 must reload and re-run preflight after acquiring the lock.
eval "$(declare -f publication_lock_acquire | sed '1s/publication_lock_acquire/_menu7_real_publication_lock_acquire/')"
MENU7_INJECT_CONFIG_CHANGE_ON_LOCK=1
publication_lock_acquire() {
  if [[ "${MENU7_INJECT_CONFIG_CHANGE_ON_LOCK:-0}" == "1" ]]; then
    MENU7_INJECT_CONFIG_CHANGE_ON_LOCK=0
    sed -i 's/192\.0\.2\.10/192.0.2.11/g' "$MM_CONFIG_FILE"
  fi
  _menu7_real_publication_lock_acquire "$@"
}
: >"$MENU7_TRACE"
gui_client_instructions
[[ ! -f "$(mm_client_commands_file)" ]] \
  || fail "Menu 7 minted stale command after config changed before lock"
grep -q 'BLOCK_REASON=STALE_CONFIG_SHA256' "$MENU7_TRACE" \
  || fail "Menu 7 did not re-preflight changed config after lock acquire"
unset -f publication_lock_acquire
eval "$(declare -f _menu7_real_publication_lock_acquire | sed '1s/_menu7_real_publication_lock_acquire/publication_lock_acquire/')"
unset -f _menu7_real_publication_lock_acquire
sed -i 's/192\.0\.2\.11/192.0.2.10/g' "$MM_CONFIG_FILE"
mm_load_gui_config
echo "MENU7_POST_LOCK_PREFLIGHT=PASS"

: >"$MENU7_TRACE"
gui_client_instructions
[[ "$INPUTBOX_COUNT" -eq 0 ]] || fail "menu7 version inputbox count=${INPUTBOX_COUNT}"
[[ "$MENU7_TEXTBOX_COUNT" -eq 1 ]] || fail "menu7 expected exactly one menu7 textbox, got ${MENU7_TEXTBOX_COUNT}"
grep -q $'MENU\tDP deployment type' "$MENU7_TRACE" && fail "Menu 7 still asks topology" || true
grep -q ' — view' "$MENU7_TRACE" && fail "secondary viewer menu still present" || true
grep -q 'Show complete instructions' "$INSTALLER" && fail "Show complete instructions string still in installer" || true
grep -q 'Show Step 2 command block' "$INSTALLER" && fail "Show Step submenu still in installer" || true
grep -q 'gui_client_commands_viewer' "$INSTALLER" && fail "gui_client_commands_viewer still present" || true
grep -q 'less -S' "$INSTALLER" && fail "less guidance still in installer" || true
grep -q 'cat "\$out_file"' "$INSTALLER" && fail "TTY reprint after GUI still present" || true
[[ -f "$(mm_client_commands_file)" ]] || fail "menu7 did not create command file"
[[ -s "$(mm_client_commands_file)" ]] || fail "menu7 created empty command file"
[[ "$(stat -c '%a' "$(mm_client_commands_file)")" == "600" ]] || fail "menu7 file mode not 600"
grep -Fq -- '--source-dp-version' "$(mm_client_commands_file)" && fail "menu7 has source" || true
grep -q 'upgrade-phase2.sh' "$(mm_client_commands_file)" || fail "menu7 missing phase2 wrapper"
grep -Fq -- '--target-version' "$(mm_client_commands_file)" && fail "menu7 leaked --target-version" || true
grep -Fq -- '--same-version-recovery' "$(mm_client_commands_file)" && fail "menu7 leaked recovery flag" || true
for n in 0 1 2 3 4 5 6 7 8 9; do
  grep -qE "STEP ${n} —|Step ${n} —" "$(mm_client_commands_file)" \
    || fail "menu7 missing step ${n}"
done
grep -q 'BEGIN STEP' "$(mm_client_commands_file)" && fail "menu7 still has BEGIN STEP" || true
grep -q 'upgrade-xenial-to-bionic.sh' "$(mm_client_commands_file)" || fail "menu7 missing OS wrapper"
grep -qE 'gpgv --keyring' "$(mm_client_commands_file)" \
  && fail "menu7 OS-hop must not expose gpgv" || true
grep -q "DP_OS_HOP_COMMAND_VERSION=WRAPPER_V1" "$(mm_client_commands_file)" || fail "menu7 missing WRAPPER_V1"
grep -q 'dp-client-command-runner.sh' "$MM_CLIENT_ROOT/dp-launch-xenial-to-bionic.sh" \
  || fail "launcher missing command runner"
# Saved file and generators must agree (same one-line hop / one-line stage content).
gen_hop="$(gui_client_hop_command_line "http://192.0.2.10" "dp-offline-upgrade-xenial-to-bionic.sh")"
grep -Fq "$gen_hop" "$(mm_client_commands_file)" \
  || fail "saved file hop command differs from gui_client_hop_command_line"
gen_stage="$(gui_phase2_stage_command_line "http://192.0.2.10" "6.6.0")"
grep -Fq "$gen_stage" "$(mm_client_commands_file)" \
  || fail "saved file stage block differs from gui_phase2_stage_command_line"
# Menu 7 production viewer: framed dialog --textbox; no clear/less/raw viewer.
fn="$(awk '/^mm_menu7_textbox\(\)/,/^}/' "$INSTALLER")"
printf '%s\n' "$fn" | grep -qE '(^|[^A-Za-z_])dialog([^A-Za-z_]|$)' \
  && printf '%s\n' "$fn" | grep -q -- '--textbox' \
  || fail "mm_menu7_textbox missing dialog --textbox"
printf '%s\n' "$fn" | grep -q -- '--no-mouse' \
  || fail "Menu 7 missing --no-mouse"
printf '%s\n' "$fn" | grep -q 'menu7_scroll_viewer.py' \
  && fail "Menu 7 still uses raw terminal scroll viewer" || true
printf '%s\n' "$fn" | grep -qE '(^|[[:space:]])clear([[:space:]]|$)' \
  && fail "Menu 7 still clears screen after viewer" || true
printf '%s\n' "$fn" | grep -q 'MENU7_VIEWER_REASON=dialog_missing' \
  || fail "Menu 7 missing dialog_missing error path"
printf '%s\n' "$fn" | grep -qE '\bless\b' \
  && fail "Menu 7 textbox invokes less" || true
pass "menu7 shows full instructions directly; no secondary viewer"

# Artifact: only 6.6.0 versioned names as the production target
grep -E 'images-6\.[234]\.0|aella-uvp-2404_6\.[234]\.0' \
  "$ROOT/scripts/lib/dp-phase2-common.sh" "$ENGINE" 2>/dev/null \
  && fail "non-target versioned ACPS artifacts referenced" || true
grep -Eq 'images-\$\{|images-6\.6\.0|images-.*VERSION' "$ROOT/scripts/lib/dp-phase2-common.sh" \
  || fail "versioned images template missing from dp2 common"
grep -q 'PHASE2_TARGET_VERSION_FIXED="6.6.0"' "$COMMON" || fail "fixed PHASE2_TARGET_VERSION_FIXED missing"
pass "Phase 2 artifacts are 6.6.0-target"

# Engine: PHASE2_ONLY skips R2
grep -q 'PHASE2_ONLY_R2_DOWNLOAD_COUNT=0' "$ENGINE" || fail "PHASE2_ONLY R2 skip marker missing"
grep -q 'mm_is_phase2_only' "$ENGINE" || fail "engine missing phase2_only branch"
pass "engine PHASE2_ONLY R2 skip present"

# Non-root official entry
NONROOT_OUT="$TMP/nonroot.out"
set +e
MM_SKIP_ROOT_CHECK=0 bash "$INSTALLER" mirror-manager >"$NONROOT_OUT" 2>&1
NONROOT_RC=$?
set -e
[[ "$NONROOT_RC" -ne 0 ]] || fail "non-root mirror-manager should fail"
grep -q 'This command requires sudo.' "$NONROOT_OUT" || fail "non-root missing sudo guidance"
pass "non-root prints clear sudo guidance"

# ---------------------------------------------------------------------------
# Required cluster workflow regression markers (distinct DL/DA IP lists).
# Never print the raw worker password in test output.
# ---------------------------------------------------------------------------
REG_DL_IPS='198.51.100.21,198.51.100.22'
REG_DA_IPS='203.0.113.21,203.0.113.22'
REG_PW='Sp3c#Pw!x9Q'

grep -q '"3" "DL Worker IP addresses"' "$INSTALLER" \
  || fail "CONFIG_HAS_DL_WORKER_IP_FIELD missing"
echo "CONFIG_HAS_DL_WORKER_IP_FIELD=YES"
grep -q '"4" "DA Worker IP addresses"' "$INSTALLER" \
  || fail "CONFIG_HAS_DA_WORKER_IP_FIELD missing"
echo "CONFIG_HAS_DA_WORKER_IP_FIELD=YES"
! grep -q '"Worker SSH Password (aella)"' "$INSTALLER" || fail "password config remains"
echo "CONFIG_HAS_COMMON_WORKER_PASSWORD=NO"

if sed -n '/^gui_client_instructions()/,/^cmd_mirror_manager()/p' "$INSTALLER" \
  | grep -q 'mm_whiptail_input'; then
  fail "MENU7_REPROMPTS_FOR_WORKER_IPS: Menu 7 still prompts"
else
  echo "MENU7_REPROMPTS_FOR_WORKER_IPS=NO"
fi

PREPARATION_MODE=FULL
REG_DUAL="$TMP/reg-dual-full.txt"
gui_build_client_commands "http://192.0.2.10" "cluster" \
  "$REG_DL_IPS" "$REG_DA_IPS" "$REG_PW" >"$REG_DUAL"

for n in 0 1 2 3 4 5 6 7; do
  step_count="$(grep -cE "^STEP ${n} —" "$REG_DUAL" || true)"
  [[ "$step_count" -eq 1 ]] || fail "STEP ${n} header count=${step_count} (expected 1 common step)"
done
grep -qE '^CLUSTER$|CLUSTER EXECUTION RULE' "$REG_DUAL" || fail "CLUSTER guidance missing"
grep -qE 'Run on every DP node being upgraded|Run the same steps on every DP node being upgraded' "$REG_DUAL" \
  || fail "common all-nodes guidance missing"
grep -q 'DL master, all DL workers, DA master, and all DA workers' "$REG_DUAL" \
  || fail "all-nodes target list missing"
echo "MENU7_COMMON_STEPS_0_TO_7=PASS"

[[ "$(grep -cE '^STEP 7 — (PHASE 2 STAGING|STAGE DP)' "$REG_DUAL")" -eq 1 ]] \
  || fail "STEP 7 heading not unique"
[[ "$(grep -cE '^cd /home/aella && curl -fsSLo upgrade-phase2\.sh\.download ' "$REG_DUAL")" -eq 1 ]] \
  || fail "expected exactly one common stage command"
grep -q 'Use the SAME staging command on every node' "$REG_DUAL" \
  || fail "same staging command guidance missing"
grep -qE 'STEP 7A|STEP 7B|DL STAGE|DA STAGE' "$REG_DUAL" \
  && fail "duplicated DL/DA STEP 7 staging commands present" || true
echo "MENU7_STEP7_SINGLE_COMMON_COMMAND=PASS"

grep -q 'STEP 8A — DL CLUSTER MASTER' "$REG_DUAL" || fail "MENU7_DL_COMMAND_PRESENT"
grep -q 'STEP 8B — DA CLUSTER MASTER' "$REG_DUAL" || fail "MENU7_DA_COMMAND_PRESENT"
echo "MENU7_DL_COMMAND_PRESENT=PASS"
echo "MENU7_DA_COMMAND_PRESENT=PASS"

REG_DL_SEC="$TMP/reg-dl-sec.txt"
REG_DA_SEC="$TMP/reg-da-sec.txt"
awk '/STEP 8A — DL CLUSTER MASTER/,/STEP 8B — DA CLUSTER MASTER/' "$REG_DUAL" \
  >"$REG_DL_SEC"
awk '/STEP 8B — DA CLUSTER MASTER/,/^STEP 9 —/' "$REG_DUAL" \
  >"$REG_DA_SEC"
grep -q -- '--worker-ips' "$REG_DL_SEC" || fail "MENU7_DL_COMMAND_USES_ONLY_DL_WORKERS"
grep -Fq '198.51.100.21' "$REG_DL_SEC" && grep -Fq '198.51.100.22' "$REG_DL_SEC" \
  || fail "MENU7_DL_COMMAND_USES_ONLY_DL_WORKERS"
grep -q -- '--worker-ips' "$REG_DA_SEC" || fail "MENU7_DA_COMMAND_USES_ONLY_DA_WORKERS"
grep -Fq '203.0.113.21' "$REG_DA_SEC" && grep -Fq '203.0.113.22' "$REG_DA_SEC" \
  || fail "MENU7_DA_COMMAND_USES_ONLY_DA_WORKERS"
echo "MENU7_DL_COMMAND_USES_ONLY_DL_WORKERS=PASS"
echo "MENU7_DA_COMMAND_USES_ONLY_DA_WORKERS=PASS"
grep -F "$REG_DA_IPS" "$REG_DL_SEC" \
  && fail "MENU7_DL_COMMAND_DOES_NOT_CONTAIN_DA_WORKERS" || true
grep -F "$REG_DL_IPS" "$REG_DA_SEC" \
  && fail "MENU7_DA_COMMAND_DOES_NOT_CONTAIN_DL_WORKERS" || true
echo "MENU7_DL_COMMAND_DOES_NOT_CONTAIN_DA_WORKERS=PASS"
echo "MENU7_DA_COMMAND_DOES_NOT_CONTAIN_DL_WORKERS=PASS"

grep -q 'Run this command on the DL MASTER ONLY' "$REG_DUAL" \
  || fail "DL master-only guidance missing"
grep -q 'Run this command on the DA MASTER ONLY' "$REG_DUAL" \
  || fail "DA master-only guidance missing"
grep -q 'STEP 8A: DL master only' "$REG_DUAL" || fail "rule missing STEP 8A master-only"
grep -q 'STEP 8B: DA master only' "$REG_DUAL" || fail "rule missing STEP 8B master-only"
echo "MENU7_STEP8_MASTER_ONLY_GUIDANCE=PASS"
grep -q 'Do NOT run this command manually on DL workers' "$REG_DUAL" \
  || fail "DL worker STEP 8 prohibition missing"
grep -q 'Do NOT run this command manually on DA workers' "$REG_DUAL" \
  || fail "DA worker STEP 8 prohibition missing"
grep -q 'Do not run STEP 8 manually on workers' "$REG_DUAL" \
  || fail "cluster rule missing worker STEP 8 prohibition"
echo "MENU7_WORKER_MANUAL_STEP8_PROHIBITED=PASS"

reg_dl_line="$(grep -E 'bringup_py3_dp_after_os_upgrade\.sh|--prompt-worker-password' "$REG_DL_SEC" | head -1)"
reg_da_line="$(grep -E 'bringup_py3_dp_after_os_upgrade\.sh|--prompt-worker-password' "$REG_DA_SEC" | head -1)"
[[ -n "$reg_dl_line" ]] || fail "DL section missing bringup/prompt"
[[ -n "$reg_da_line" ]] || fail "DA section missing bringup/prompt"
assert_cluster_bringup_prompt "$REG_DL_SEC" "$REG_DL_IPS" "$REG_PW"
assert_cluster_bringup_prompt "$REG_DA_SEC" "$REG_DA_IPS" "$REG_PW"
echo "SPECIAL_CHARACTER_WORKER_PASSWORD=PASS"

redacted="$(printf 'WORKER_SSH_PASSWORD=%s extra\n' "$REG_PW" | mm_redact)"
printf '%s\n' "$redacted" | grep -Fq "$REG_PW" && fail "mm_redact leaked worker password" || true
[[ "$redacted" == *'WORKER_SSH_PASSWORD=***'* ]] || fail "WORKER_SSH_PASSWORD not redacted"
# Password must not appear anywhere in the published dual command file.
if grep -Fq "$REG_PW" "$REG_DUAL"; then
  fail "worker password appeared in published command file"
fi
logged="$(mm_log INFO "WORKER_SSH_PASSWORD=${REG_PW} DL_WORKER_IPS=${REG_DL_IPS}")"
printf '%s\n' "$logged" | grep -Fq "$REG_PW" && fail "mm_log leaked worker password" || true
echo "WORKER_PASSWORD_NOT_LOGGED=PASS"

PREPARATION_MODE=FULL
gui_build_client_commands "http://192.0.2.10" "single" "" "" "" >"$TMP/reg-single.txt"
assert_single_bringup_no_workers "$TMP/reg-single.txt"
grep -q -- '--worker-ips' "$TMP/reg-single.txt" && fail "SINGLE_NODE_HAS_WORKER_IP_ARG" || true
grep -q -- '--worker-password' "$TMP/reg-single.txt" && fail "SINGLE_NODE_HAS_WORKER_PASSWORD_ARG" || true
echo "SINGLE_NODE_HAS_WORKER_IP_ARG=NO"
echo "SINGLE_NODE_HAS_WORKER_PASSWORD_ARG=NO"

REG_DL_ONLY="$TMP/reg-dl-only.txt"
gui_build_client_commands "http://192.0.2.10" "cluster" \
  "$REG_DL_IPS" "" "$REG_PW" >"$REG_DL_ONLY"
grep -q -- '--worker-ips' "$REG_DL_ONLY" || fail "DL-only missing --worker-ips"
grep -Fq '198.51.100.21' "$REG_DL_ONLY" && grep -Fq '198.51.100.22' "$REG_DL_ONLY" \
  || fail "DL-only missing DL workers"
grep -F "$REG_DA_IPS" "$REG_DL_ONLY" && fail "DL-only contains DA workers" || true
grep -qx 'Only if a DA master exists with no DA workers:' "$REG_DL_ONLY" \
  || fail "DL-only missing conditional DA master-only guidance"
grep -q 'If this deployment has no DA master, skip this section entirely' "$REG_DL_ONLY" \
  || fail "DL-only missing absent-master skip guidance"
[[ "$(grep -cE '^sudo bash /home/aella/bringup_py3_dp_after_os_upgrade\.sh --version .* --skip-download' "$REG_DL_ONLY" || true)" -eq 2 ]] \
  || fail "DL-only should include its conditional workerless-master command"
echo "DL_ONLY_CONFIGURATION=PASS"

REG_DA_ONLY="$TMP/reg-da-only.txt"
gui_build_client_commands "http://192.0.2.10" "cluster" \
  "" "$REG_DA_IPS" "$REG_PW" >"$REG_DA_ONLY"
grep -q -- '--worker-ips' "$REG_DA_ONLY" || fail "DA-only missing --worker-ips"
grep -Fq '203.0.113.21' "$REG_DA_ONLY" && grep -Fq '203.0.113.22' "$REG_DA_ONLY" \
  || fail "DA-only missing DA workers"
grep -F "$REG_DL_IPS" "$REG_DA_ONLY" && fail "DA-only contains DL workers" || true
grep -qx 'Only if a DL master exists with no DL workers:' "$REG_DA_ONLY" \
  || fail "DA-only missing conditional DL master-only guidance"
grep -q 'If this deployment has no DL master, skip this section entirely' "$REG_DA_ONLY" \
  || fail "DA-only missing absent-master skip guidance"
[[ "$(grep -cE '^sudo bash /home/aella/bringup_py3_dp_after_os_upgrade\.sh --version .* --skip-download' "$REG_DA_ONLY" || true)" -eq 2 ]] \
  || fail "DA-only should include its conditional workerless-master command"
echo "DA_ONLY_CONFIGURATION=PASS"

PREPARATION_MODE=PHASE2_ONLY
REG_P2="$TMP/reg-dual-p2.txt"
gui_build_client_commands "http://192.0.2.10" "cluster" \
  "$REG_DL_IPS" "$REG_DA_IPS" "$REG_PW" >"$REG_P2"
grep -qE '^CLUSTER$|CLUSTER EXECUTION RULE' "$REG_P2" || fail "PHASE2 cluster rule missing"
grep -q 'STEP 5A: DL master only' "$REG_P2" || fail "PHASE2 missing STEP 5A master-only"
grep -q 'STEP 5B: DA master only' "$REG_P2" || fail "PHASE2 missing STEP 5B master-only"
grep -q 'Use the SAME staging command on every node' "$REG_P2" \
  || fail "PHASE2 missing shared stage command guidance"
[[ "$(grep -cE '^cd /home/aella && curl -fsSLo upgrade-phase2\.sh\.download ' "$REG_P2")" -eq 1 ]] \
  || fail "PHASE2 expected exactly one stage command"
awk '/STEP 5A — DL CLUSTER MASTER/,/STEP 5B — DA CLUSTER MASTER/' "$REG_P2" \
  | grep -q -- '--worker-ips' \
  || fail "PHASE2 DL command missing --worker-ips"
awk '/STEP 5A — DL CLUSTER MASTER/,/STEP 5B — DA CLUSTER MASTER/' "$REG_P2" \
  | grep -Fq '198.51.100.21' \
  || fail "PHASE2 DL command missing DL workers"
awk '/STEP 5A — DL CLUSTER MASTER/,/STEP 5B — DA CLUSTER MASTER/' "$REG_P2" \
  | grep -F "$REG_DA_IPS" \
  && fail "PHASE2 DL command contains DA workers" || true
awk '/STEP 5B — DA CLUSTER MASTER/,/^STEP 6 —/' "$REG_P2" \
  | grep -q -- '--worker-ips' \
  || fail "PHASE2 DA command missing --worker-ips"
awk '/STEP 5B — DA CLUSTER MASTER/,/^STEP 6 —/' "$REG_P2" \
  | grep -Fq '203.0.113.21' \
  || fail "PHASE2 DA command missing DA workers"
awk '/STEP 5B — DA CLUSTER MASTER/,/^STEP 6 —/' "$REG_P2" \
  | grep -F "$REG_DL_IPS" \
  && fail "PHASE2 DA command contains DL workers" || true
pass "PHASE2_ONLY cluster routing matches FULL"

unset REG_PW REG_DL_IPS REG_DA_IPS

echo "ALL test_gui_client_commands checks passed"
