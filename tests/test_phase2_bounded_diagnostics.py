#!/usr/bin/env python3
"""Real subprocess timeouts and progress separation (no DP/network mutation)."""
import os
import pathlib
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
LIB = ROOT / "client/lib"

with tempfile.TemporaryDirectory() as temp:
    d = pathlib.Path(temp)
    for name in ("ntpq", "ntpwait", "timedatectl", "curl"):
        f = d / name
        f.write_text("#!/bin/sh\nexec sleep 60\n")
        f.chmod(0o755)
    (d / "ntp.conf").write_text("server 192.0.2.1\n")
    env = {**os.environ, "PATH": str(d) + os.pathsep + os.environ["PATH"],
           "DP_PHASE2_FAKE_NTP_CONF": str(d / "ntp.conf"),
           "DP_PHASE2_TIME_REF_URL": "http://192.0.2.1",
           "PHASE2_TIME_REF_ENV": str(d / "absent.env")}
    start = time.monotonic()
    r = subprocess.run(["timeout", "-k", "1", "15", "bash", "-c",
                        'set -euo pipefail; source "$1"; dp_phase2_bringup_time_gate',
                        "test", str(LIB / "dp-phase2-time-readiness.sh")],
                       env=env, capture_output=True, text=True, timeout=18)
    assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
    assert time.monotonic() - start < 14
    assert "BRINGUP_TIME_GATE=PASS TIME_READINESS=PASS_WITH_WARNING" in r.stdout
    assert "TIME_PROBE_START" in r.stderr and "TIME_PROBE_WARNING" in r.stderr
    print("PASS stalled NTP/DNS-related probes return advisory within budget")

    # A slow image digest must show heartbeat on stderr, not in the hash.
    tree = d / "artifacts"
    tree.mkdir()
    names = ["aelladeb_py3_common.tar.gz", "aelladeb_py3_common.tar.gz.sha1",
             "aella-uvp-2404_6.6.0ubuntu1_amd64.deb",
             "aella-uvp-2404_6.6.0ubuntu1_amd64.deb.sha1",
             "images-6.6.0.list", "images-6.6.0.tar", "images-6.6.0.tar.sha256"]
    import hashlib
    for name in names:
        (tree / name).write_text(name)
    expected = hashlib.sha256("".join(
        hashlib.sha256(name.encode()).hexdigest() + "  " + name + "\n"
        for name in names).encode()).hexdigest()
    sha = d / "sha256sum"
    sha.write_text('#!/bin/sh\ncase "$1" in images-*.tar) sleep 3;; esac\nexec /usr/bin/sha256sum "$@"\n')
    sha.chmod(0o755)
    env.update(PHASE2_STAGING_ARTIFACT_ROOT=str(tree), DP_PHASE2_HEARTBEAT_SECONDS="1")
    r = subprocess.run(["bash", "-c", 'set -euo pipefail; source "$1"; dp_phase2_artifact_tree_hash 6.6.0',
                        "test", str(LIB / "dp-phase2-staging-contract.sh")],
                       env=env, capture_output=True, text=True, timeout=12)
    assert r.returncode == 0 and r.stdout.strip() == expected, (r.stdout, r.stderr)
    assert "OPERATION_PROGRESS name=phase2_artifact_hash_images-6.6.0.tar" in r.stderr, r.stderr
    print("PASS artifact hash heartbeat and identical digest")
    # Even if the underlying checksum writes partial output before failing,
    # it must not publish a seemingly valid tree digest.
    sha.write_text('#!/bin/sh\ncase "$1" in images-*.tar) echo partial; exit 42;; esac\nexec /usr/bin/sha256sum "$@"\n')
    r = subprocess.run(["bash", "-c", 'source "$1"; dp_phase2_artifact_tree_hash 6.6.0',
                        "test", str(LIB / "dp-phase2-staging-contract.sh")],
                       env=env, capture_output=True, text=True, timeout=10)
    assert r.returncode != 0 and not r.stdout.strip(), (r.returncode, r.stdout, r.stderr)
    print("PASS failed image checksum cannot emit tree digest")

    # Reproduce the actual vendor logger, using the shipped production fixture
    # (do not execute the full vendor script or its package commands).
    fixture = (ROOT / "tests/fixtures/dp-phase2/production-3af369/bringup_py3_dp_after_os_upgrade.sh").read_text()
    native_log = fixture.split("\nlog() {\n", 1)[1].split("\n}\n", 1)[0]
    native_detach = fixture.split("\ndetach_guard() {\n", 1)[1].split("\n}\n", 1)[0]
    vendor = d / "vendor.sh"
    vendor.write_text('#!/bin/bash\nLOG_FILE="${LOG_FILE:-/var/log/aella/aella_py3_bringup.log}"\n'
                      + 'log() {\n' + native_log + '\n}\n'
                      + 'detach_guard() {\n' + native_detach + '\n}\n'
                      + 'log "vendor direct and stdout"\nprintf "tee payload\\\n" | tee -a "$LOG_FILE"\n'
                      + 'echo stderr-only >&2\nlog "WORKER_ORCHESTRATION=PASS"\nexit 17\n')
    log = d / "bringup.log"
    lifecycle = str(LIB / "dp-phase2-bringup-lifecycle.sh")
    r = subprocess.run(["bash", "-c", 'source "$1"; p2b_run_vendor_logged "$2" "$3"',
                        "test", lifecycle, str(vendor), str(log)],
                       env=env, capture_output=True, text=True, timeout=10)
    assert r.returncode == 17, (r.returncode, r.stdout, r.stderr)
    content = log.read_text()
    assert content.count("vendor direct and stdout") == 1, content
    assert content.count("tee payload") == 1, content
    assert content.count("stderr-only") == 1, content
    assert content.count("WORKER_ORCHESTRATION=PASS") == 1, content
    # Do not silently discard stdout from unknown or older log contracts.
    vendor.write_text('#!/bin/bash\necho stdout-only\necho stderr-only >&2\nexit 19\n')
    log.unlink()
    r = subprocess.run(["bash", "-c", 'source "$1"; p2b_run_vendor_logged "$2" "$3"',
                        "test", lifecycle, str(vendor), str(log)],
                       env=env, capture_output=True, text=True, timeout=10)
    assert r.returncode == 19 and log.read_text() == "stdout-only\nstderr-only\n"
    print("PASS vendor-native logging once, stderr and completion evidence preserved, fallback and exit status")
