#!/usr/bin/env python3
"""Real HTTP forwarding proxy tests; no DP, sudo, or service mutations."""
import hashlib
import http.client
import http.server
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import unittest
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
PAYLOAD = bytes(range(256)) * 128
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()


class DownloadProxy(unittest.TestCase):
    def test_real_proxy(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            public = work / "public"
            clients = public / "client"
            shutil.copytree(ROOT / "client", clients)
            hits, forwarded = [], []
            path = "/dp-phase2/6.6.0/dp_bundle_6.6.0-current.tar"
            attempts = [0]

            class Origin(http.server.BaseHTTPRequestHandler):
                def log_message(self, *args):
                    pass

                def do_HEAD(self):
                    self.do_GET()

                def do_GET(self):
                    hits.append((self.command, self.path, self.headers.get("Range")))
                    if self.path == path:
                        data = PAYLOAD
                    elif self.path == path + ".sha256":
                        attempts[0] += 1
                        if attempts[0] == 1:
                            self.send_error(503)
                            return
                        data = (DIGEST + "  bundle.tar\n").encode()
                    else:
                        f = public / self.path.lstrip("/")
                        if not f.is_file():
                            self.send_error(404)
                            return
                        data = f.read_bytes()
                    start = 0
                    if self.headers.get("Range"):
                        start = int(self.headers["Range"].split("=")[1].rstrip("-"))
                        self.send_response(206)
                        self.send_header("Content-Range",
                                         f"bytes {start}-{len(data)-1}/{len(data)}")
                    else:
                        self.send_response(200)
                    self.send_header("Content-Length", str(len(data) - start))
                    self.end_headers()
                    if self.command != "HEAD":
                        self.wfile.write(data[start:])

            origin = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin)
            origin_url = f"http://127.0.0.1:{origin.server_port}"

            class Proxy(http.server.BaseHTTPRequestHandler):
                def log_message(self, *args):
                    pass

                def do_HEAD(self):
                    self.do_GET()

                def do_GET(self):
                    u = urlsplit(self.path)
                    if u.netloc != urlsplit(origin_url).netloc:
                        self.send_error(403)
                        return
                    forwarded.append((self.command, u.path, self.headers.get("Range")))
                    conn = http.client.HTTPConnection(u.hostname, u.port, timeout=5)
                    try:
                        headers = {}
                        if self.headers.get("Range"):
                            headers["Range"] = self.headers["Range"]
                        conn.request(self.command, u.path, headers=headers)
                        response = conn.getresponse()
                        self.send_response(response.status)
                        for name in ("Content-Length", "Content-Range"):
                            if response.getheader(name):
                                self.send_header(name, response.getheader(name))
                        self.end_headers()
                        if self.command != "HEAD":
                            self.wfile.write(response.read())
                    finally:
                        conn.close()

            proxy = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
            proxy_url = f"http://127.0.0.1:{proxy.server_port}"
            for server in (origin, proxy):
                threading.Thread(target=server.serve_forever, daemon=True).start()
                self.addCleanup(server.server_close)
                self.addCleanup(server.shutdown)

            env = {k: v for k, v in os.environ.items()
                   if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
            env.update(NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
            bin_dir = work / "bin"
            bin_dir.mkdir()
            stub = bin_dir / "sudo"
            stub.write_text('#!/bin/bash\nprintf "%s\\n" "$@" >"$CAPTURE"\n'
                            'env | sort >"$CAPTURE.env"\n')
            stub.chmod(0o755)
            env.update(PATH=str(bin_dir) + ":" + env["PATH"], CAPTURE=str(work / "args"))

            def run(args, ok=True):
                result = subprocess.run(args, env=env, text=True, capture_output=True,
                                        timeout=35)
                self.assertEqual(result.returncode == 0, ok,
                                 result.stdout + result.stderr)
                return result.stdout

            run(["bash", "-c", 'source "$1"; phase2_helper_generation_write "$2"; '
                 'phase2_upgrade_wrapper_write "$2" "$3" 6.6.0 "$4" "$4"',
                 "bash", str(ROOT / "scripts/lib/phase2_helper_generation.sh"),
                 str(clients), origin_url, DIGEST])
            wrapper = clients / "upgrade-phase2.sh"
            run(["bash", str(wrapper)])
            self.assertEqual(len(hits), 11)
            self.assertFalse(forwarded)
            self.assertNotIn("--download-proxy", (work / "args").read_text())
            hits.clear()
            # Exercise the actual Menu 7 formatter and the entire bootstrap,
            # including the download and pinned SHA of the outer wrapper.
            canonical = work / "canonical.txt"
            display = work / "display.txt"
            wrapper_sha = hashlib.sha256(wrapper.read_bytes()).hexdigest()
            canonical.write_text(
                f"cd /home/aella && curl -fsSLo upgrade-phase2.sh.download "
                f"{origin_url}/client/upgrade-phase2.sh && printf '%s  %s\\n' "
                f"'{wrapper_sha}' 'upgrade-phase2.sh.download' | sha256sum -c - && "
                "mv -f upgrade-phase2.sh.download upgrade-phase2.sh && "
                "bash ./upgrade-phase2.sh\n")
            run(["bash", str(ROOT / "scripts/ubuntu-offline-mirror-entrypoint.sh"),
                 "--format-menu7", str(canonical), str(display), proxy_url])
            command = display.read_text().replace("cd /home/aella",
                                                  'cd "$1"', 1)
            run(["bash", "-c", command, "bash", str(work)])
            self.assertEqual(len(forwarded), 12)
            self.assertEqual(hits, forwarded)
            self.assertIn("--download-proxy\n" + proxy_url, (work / "args").read_text())
            self.assertNotIn(proxy_url, (work / "args.env").read_text())
            print("PASS: direct/proxy bootstrap and wrapper, verified manifest, argv only")

            # Tampering with a helper must fail before the privileged handoff.
            helper = clients / "lib/dp-offline-source-product-version.sh"
            original = helper.read_bytes()
            helper.write_bytes(original + b"# tampered\n")
            (work / "args").unlink()
            run(["bash", str(wrapper), "--download-proxy", proxy_url], ok=False)
            self.assertFalse((work / "args").exists())
            helper.write_bytes(original)
            print("PASS: proxied tampered helper rejected before sudo")

            # Proxy error must not silently reach the still-live origin.
            proxy.shutdown()
            proxy.server_close()
            hits.clear()
            run(["bash", str(wrapper), "--download-proxy", proxy_url], ok=False)
            self.assertFalse(hits)
            run(["bash", str(wrapper), "--download-proxy", "http://bad;command"], ok=False)
            self.assertFalse(hits)
            print("PASS: dead proxy fail-closed and malformed input rejected")

            # Start a fresh real forwarding proxy for the actual staging function.
            proxy = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
            proxy_url = f"http://127.0.0.1:{proxy.server_port}"
            threading.Thread(target=proxy.serve_forever, daemon=True).start()
            self.addCleanup(proxy.server_close)
            self.addCleanup(proxy.shutdown)
            cache = work / "cache"
            cache.mkdir()
            (cache / "bundle.tar.part").write_bytes(PAYLOAD[:4096])
            hits.clear()
            forwarded.clear()
            out = run(["bash", "-c", 'DP_PHASE2_STAGE_LIB_ONLY=1; '
                       'source "$1" --download-proxy "$2"; CACHE_DIR="$3"; '
                       'MIRROR_URL="$4"; TARGET_DP_VERSION=6.6.0; '
                       'EXPECTED_BUNDLE_SHA256="$5"; ensure_verified_bundle',
                       "bash", str(ROOT / "client/stage-dp-phase2.sh"),
                       proxy_url, str(cache), origin_url, DIGEST])
            self.assertIn("ARTIFACT_CACHE_RESULT=RESUMED", out)
            self.assertIn("ARTIFACT_CHECKSUM_RESULT=PASS", out)
            self.assertEqual((cache / "bundle.tar").read_bytes(), PAYLOAD)
            self.assertEqual(hits, forwarded)
            self.assertIn(("GET", path, "bytes=4096-"), forwarded)
            self.assertGreaterEqual(attempts[0], 2)
            print("PASS: real Phase 2 bundle proxy, HTTP 503 retry, range resume, SHA256")


if __name__ == "__main__":
    unittest.main()
