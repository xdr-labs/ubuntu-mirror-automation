#!/usr/bin/env python3
"""Exercise actual controller publication and hash via its installed dependency closure."""
import hashlib
import os
import pathlib
import re
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
CLIENT = ROOT / "client"
text = (CLIENT / "stage-dp-phase2.sh").read_text()
publish = re.search(r"(?ms)^install_bringup_lifecycle_wrapper\(\) \{\n.*?^\}", text).group()
# Replace only the fixed production destination with a test fixture directory.
publish = publish.replace('lib_dest="/opt/aelladata/os-upgrade/offline/phase2-bringup/lib"',
                          'lib_dest="$FIXTURE_STATE/lib"')
with tempfile.TemporaryDirectory() as tmp:
    d = pathlib.Path(tmp)
    (d / "hold").mkdir()
    vendor = d / "hold/bringup_py3_dp_after_os_upgrade.sh"
    vendor.write_text("#!/bin/bash\nexit 0\n")
    vendor.with_name(vendor.name+".sha1").write_text(hashlib.sha1(vendor.read_bytes()).hexdigest()+"  "+vendor.name+"\n")
    script = d / "publish.sh"
    script.write_text(publish + r'''
set -euo pipefail
FIXTURE_STATE="$1/state"
BRINGUP_DIR="$1/home"
BRINGUP_SCRIPT="$BRINGUP_DIR/bringup_py3_dp_after_os_upgrade.sh"
VENDOR_BRINGUP_INSTALLED="$BRINGUP_DIR/bringup_py3_dp_after_os_upgrade.vendor.sh"
BRINGUP_HOLD="$1/hold"
STAGE_ROOT="$BRINGUP_HOLD"
SCRIPT_DIR="$2"
_STAGE_LIB_DIR="$SCRIPT_DIR/lib"
LIFECYCLE_WRAPPER_SRC="$SCRIPT_DIR/bringup_py3_dp_lifecycle.sh"
PHASE2_HELPER_GENERATION_MANIFEST_NAME=phase2-helper-generation.manifest
PHASE2_HELPER_GENERATION_SHA256=$(sha256sum "$SCRIPT_DIR/$PHASE2_HELPER_GENERATION_MANIFEST_NAME" | awk '{print $1}')
AELLA_UID=$(id -u); AELLA_PRIMARY_GID=$(id -g)
p2b_dir(){ printf '%s' "$FIXTURE_STATE"; }
log(){ printf '%s\n' "$*"; }
die(){ echo "$*" >&2; exit 1; }
verify_sha1_pair(){ local expected actual; expected=$(awk 'NR==1{print $1}' "$2"); actual=$(sha1sum "$1" | awk '{print $1}'); test "$expected" = "$actual"; }
# Non-root fixture: preserve file/mode semantics, substitute only ownership.
install(){ local args=(); while (($#)); do case "$1" in -o|-g) shift 2;; *) args+=("$1"); shift;; esac; done; command install "${args[@]}"; }
mkdir -p "$BRINGUP_DIR"
install_bringup_lifecycle_wrapper
''')
    r = subprocess.run(["bash", str(script), str(d), str(CLIENT)], capture_output=True, text=True, timeout=10)
    assert r.returncode == 0, (r.stdout, r.stderr)
    names = ["aelladeb_py3_common.tar.gz", "aelladeb_py3_common.tar.gz.sha1",
             "aella-uvp-2404_6.6.0ubuntu1_amd64.deb", "aella-uvp-2404_6.6.0ubuntu1_amd64.deb.sha1",
             "images-6.6.0.list", "images-6.6.0.tar", "images-6.6.0.tar.sha256"]
    tree = d / "artifacts"
    tree.mkdir()
    for n in names:
        (tree / n).write_text(n)
    expected = hashlib.sha256("".join(hashlib.sha256(n.encode()).hexdigest()+"  "+n+"\n" for n in names).encode()).hexdigest()
    for location in ("home", "state"):
        lib = d / location / "lib"
        # A new shell has only the published controller libraries, just like the DP.
        r = subprocess.run(["bash", "-c", 'set -euo pipefail; source "$1"; dp_phase2_artifact_tree_hash 6.6.0',
                            "fixture", str(lib / "dp-phase2-staging-contract.sh")],
                           env={**os.environ, "PHASE2_STAGING_ARTIFACT_ROOT":str(tree)},
                           capture_output=True, text=True, timeout=10)
        assert r.returncode == 0 and r.stdout.strip() == expected, (location, r.returncode, r.stdout, r.stderr)
        assert "OPERATION_START name=phase2_artifact_hash_images-6.6.0.tar" in r.stderr, r.stderr
        assert (lib / "dp-phase2-operation-progress.sh").read_bytes() == (CLIENT / "lib/dp-phase2-operation-progress.sh").read_bytes()
        print("PASS installed "+location+" controller resolves heartbeat helper and hashes canonical tree")
