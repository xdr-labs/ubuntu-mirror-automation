#!/usr/bin/env python3
"""Hermetic regressions for the five owner-selected audit fixes."""
import pathlib
import re
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
STAGE = (ROOT / "client/stage-dp-phase2.sh").read_text()
HOPS = sorted((ROOT / "client").glob("dp-offline-upgrade-*.sh.in"))
MENU = (ROOT / "scripts/install-dp-upgrade-mirror.sh").read_text()

def fn(text, name):
    return re.search(r"(?m)^" + name + r"\(\) \{\n.*?^\}", text, re.S | re.M).group(0)

def run(script, *args):
    return subprocess.run(["bash", "-c", script, "fixture", *map(str, args)],
                          capture_output=True, text=True, timeout=10)

with tempfile.TemporaryDirectory() as temp:
    d = pathlib.Path(temp)
    (d / "old").mkdir()
    (d / "bundle.tar").touch()
    script = fn(STAGE, "phase2_estimate_peak_bytes") + "\n" + fn(STAGE, "require_phase2_dynamic_space") + r'''
CACHE_DIR="$1"; ARTIFACT_DIR="$1/old"; available="$2"
log(){ echo "$*"; }
die(){ echo "$*" >&2; exit 1; }
stat(){ echo $((33*1024**3)); }
du(){ printf '%s\t%s\n' "$((33*1024**3))" "$ARTIFACT_DIR"; }
free_bytes(){ echo "$available"; }
require_phase2_dynamic_space
'''
    r = run(script, d, 40*1024**3)
    assert r.returncode == 0 and "PHASE2_DISK_PREFLIGHT=PASS" in r.stdout, (r.stdout,r.stderr)
    assert "PHASE2_REQUIRED_FREE_BYTES=40802189312" in r.stdout
    assert run(script,d,37*1024**3).returncode != 0
print("PASS AUD-04 incremental disk requirement and actual shortage")

for rows, allowed in [
    ("1001 1 less less /var/log/dp-offline-upgrade-jammy-to-noble.log\n1002 1 dpkg dpkg --print-architecture\n1003 1 apt-get apt-get check", True),
    ("1001 1 bash bash /tmp/dp-offline-upgrade-jammy-to-noble.sh", False),
    ("1001 1 dpkg dpkg --configure -a", False),
    ("1001 1 apt-get apt-get install foo", False),
    ("1001 1 apt apt upgrade", False),
    ("1001 1 python3 python3 /usr/lib/ubuntu-release-upgrader/DistUpgradeMain.py", False),
    ("1001 1 dpkg dpkg --audit --configure -a", False),
]:
    r = run(fn(STAGE, "require_no_active_os_upgrade") + r'''
rows="$1"; ps(){ printf '%s\n' "$rows"; }; die(){ exit 1; }
require_no_active_os_upgrade
''', rows)
    assert (r.returncode == 0) == allowed, (rows,r.stdout,r.stderr)
    menu_awk = MENU.split("check=PACKAGE_ACTIVITY; hits=$(ps -eo",1)[1].split("if [ -n",1)[0]
    menu_awk = menu_awk.split(' -v self_ppid="$PPID" ',1)[1].rsplit(");",1)[0]
    r = run('printf "%s\\n" "$1" | awk -v self_pid=0 -v self_ppid=0 '+menu_awk, rows)
    assert r.returncode == 0 and (not r.stdout.strip()) == allowed, (rows,r.stdout,r.stderr)
print("PASS AUD-06 read-only and mutating process classification")

assert "df -B1 --output=avail" in MENU
assert 'test "' + '$' + '{avail_root:-0}" -ge 21474836480' in MENU
assert 'test "' + '$' + '{avail_data:-0}" -ge 75161927680' in MENU
assert "MIN_ROOT_GIB * 1024 * 1024 * 1024" in fn(STAGE,"require_space")
assert "df -B1 --output=avail" in fn(STAGE,"free_bytes")
print("PASS AUD-08 identical byte thresholds")

for p in HOPS:
    t=p.read_text()
    assert t.count("active_apt_source_text() {") == 2, p
    with tempfile.TemporaryDirectory() as temp:
        d=pathlib.Path(temp)
        (d/"sources.list.d").mkdir()
        (d/"sources.list").write_text("# deb http://archive.ubuntu.com/ubuntu noble main\n"
                                      "deb http://192.0.2.1/ubuntu noble main # security.ubuntu.com\n")
        (d/"sources.list.d"/"old.list.save").write_text("deb http://security.ubuntu.com/ubuntu noble main\n")
        (d/"sources.list.d"/"disabled.sources").write_text("Types: deb\nURIs: http://archive.ubuntu.com/ubuntu\nSuites: noble\nEnabled: no\n")
        script=fn(t,"active_apt_source_text")+'\nactive_apt_source_text "$1/sources.list" "$1/sources.list.d"'
        r=run(script,d)
        assert r.returncode==0 and "192.0.2.1" in r.stdout and "ubuntu.com" not in r.stdout, (p,r.stdout,r.stderr)
        (d/"sources.list.d"/"enabled.sources").write_text("Types: deb\nURIs:\n http://security.ubuntu.com/ubuntu\nSuites: noble-security\nEnabled: yes\n")
        r=run(script,d)
        assert r.returncode==0 and "security.ubuntu.com" in r.stdout
        (d/"sources.list.d"/"active.list").write_text("deb [trusted=yes] http://archive.ubuntu.com/ubuntu noble main\n")
        r=run(script,d)
        assert "trusted=yes" in r.stdout and "archive.ubuntu.com" in r.stdout
        guard = fn(t,"active_apt_source_text") + "\n" + fn(t,"assert_no_external_apt") + r"""
ROOT="$1"; META_RELEASE_FILE="$ROOT/meta-release"
_hp(){ printf '%s%s' "$ROOT" "$1"; }
log(){ :; }
fail_stage(){ echo "$2" >&2; exit 1; }
assert_no_external_apt
"""
        apt = d/"etc/apt"; apt.mkdir(parents=True)
        (apt/"sources.list.d").mkdir()
        (d/"meta-release").touch()
        (apt/"sources.list").write_text("# deb [trusted=yes] http://archive.ubuntu.com/ubuntu noble main\n"
                                         "deb http://192.0.2.1/ubuntu noble main\n")
        assert run(guard,d).returncode == 0
        for line, reason in [
            ("deb http://archive.ubuntu.com/ubuntu noble main", "external Ubuntu repository present"),
            ("deb [trusted=yes] http://192.0.2.1/ubuntu noble main", "trusted=yes forbidden"),
            ("deb [signed-by=/tmp/key.gpg] http://192.0.2.1/ubuntu noble main", "FAIL_SIGNED_BY_PRESENT_IN_DISTUPGRADE_SOURCE"),
        ]:
            (apt/"sources.list").write_text(line+"\n")
            r=run(guard,d)
            assert r.returncode != 0 and reason in r.stderr, (p,line,r.returncode,r.stderr)

print("PASS AUD-02 inactive sources excluded; active external/trusted entries retained")

t=next(p.read_text() for p in HOPS if "jammy-to-noble" in p.name)
block=t.split("if ! check_basic_network_route; then",1)[1].split("# 4) DNS",1)[0]
assert "DEFAULT_ROUTE_CHECK=WARN" in block and "write_state FAILED" not in block and "exit 1" not in block
r=run("check_basic_network_route(){ return 1; }; log(){ echo \"$*\"; }; write_state(){ echo STATE=\"$1\"; }\nif ! check_basic_network_route; then"+block+"\necho CONTINUED")
assert r.returncode==0 and "DEFAULT_ROUTE_CHECK=WARN" in r.stdout and "CONTINUED" in r.stdout
print("PASS AUD-01 no-default route is advisory")
