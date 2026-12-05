#!/usr/bin/env python3
"""A plugin installed without a backend downloads its own, the way a fresh
`omarchy plugin add` does. The release is a local stand-in built from the
binary under test and served on 127.0.0.1, so no network is needed.

usage: fetch_e2e.py path/to/omafin
"""
import hashlib
import http.server
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ui_e2e import Harness  # noqa: E402
from backend_e2e import free_port, wait_for  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def make_release(binary, version, folder, tamper=False):
    """A stand-in release; returns the backend.sha256 lines for the genuine
    build: the archive's checksum and the binary's. A tampered release also ships a SHA256SUMS that matches its tampered file,
    as anyone able to replace the release's files could."""
    arch = {"x86_64": "x86_64", "amd64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}[platform.machine()]
    asset = f"omafin-{version}-linux-{arch}.tar.gz"
    out = os.path.join(folder, f"v{version}")
    os.makedirs(out, exist_ok=True)
    path = os.path.join(out, asset)
    with tarfile.open(path, "w:gz") as tar:
        tar.add(binary, arcname="omafin")
    pin = (f"{hashlib.sha256(open(path, 'rb').read()).hexdigest()}  {asset}\n"
           f"{sha256(binary)}  {asset.removesuffix('.tar.gz')}\n")
    if tamper:
        with open(path, "ab") as f:
            f.write(b"x")
    with open(os.path.join(out, "SHA256SUMS"), "w") as f:
        f.write(f"{hashlib.sha256(open(path, 'rb').read()).hexdigest()}  {asset}\n")
    return pin


def sha256(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()


# What scripts/fetch-backend.sh --check may answer: the line and the status
# that goes with it. Anything else is a failure to find out.
ANSWERS = {"pinned": 0, "built-here": 10, "absent": 1}


def check(plugin, full=False):
    """scripts/fetch-backend.sh --check: is the pinned backend installed? The
    answer's name (or the bare status when the script could not tell); the
    line and the status must agree."""
    done = subprocess.run([os.path.join(plugin, "scripts", "fetch-backend.sh"), "--check"],
                          capture_output=True, text=True, timeout=30)
    said = re.fullmatch(r"omafin-backend: (pinned|built-here|absent)( \S+)?\n", done.stdout)
    if said:
        assert ANSWERS[said.group(1)] == done.returncode, (done.stdout, done.returncode)
        return said.group(1)
    assert not done.stdout and done.returncode not in ANSWERS.values(), (done.stdout, done.returncode)
    return (done.returncode, done.stderr) if full else done.returncode


def run_checked(plugin, *args):
    """scripts/fetch-backend.sh --run ARGS: the way the plugin starts the backend."""
    return subprocess.run([os.path.join(plugin, "scripts", "fetch-backend.sh"), "--run", *args],
                          capture_output=True, text=True, timeout=30)


def serve(folder):
    port = free_port()
    handler = lambda *a, **k: http.server.SimpleHTTPRequestHandler(*a, directory=folder, **k)  # noqa: E731
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, f"http://127.0.0.1:{port}"


class Hostile(http.server.BaseHTTPRequestHandler):
    """A release server that never plays fair: /big/ sends more than it should,
    with or without saying how much; /slow/ never finishes."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/gzip")
        try:
            if self.path.startswith("/big-declared/"):
                self.send_header("Content-Length", str(8 * 1024 * 1024))
                self.end_headers()
                for _ in range(8 * 1024):
                    self.wfile.write(b"\0" * 1024)
            elif self.path.startswith("/big-undeclared/"):
                self.end_headers()
                while True:
                    self.wfile.write(b"\0" * 65536)
            else:
                self.end_headers()
                while True:
                    self.wfile.write(b"\0")
                    self.wfile.flush()
                    time.sleep(0.2)
        except OSError:
            pass


def run_fetch(plugin, releases, **limits):
    """scripts/fetch-backend.sh on its own, the way install.sh runs it."""
    env = dict(os.environ, OMAFIN_RELEASES_URL=releases, TMPDIR=os.path.join(plugin, "tmp"),
               **{k: str(v) for k, v in limits.items()})
    os.makedirs(env["TMPDIR"], exist_ok=True)
    started = time.monotonic()
    done = subprocess.run([os.path.join(plugin, "scripts", "fetch-backend.sh")], env=env,
                          capture_output=True, text=True, timeout=120)
    return done.returncode, done.stderr, time.monotonic() - started, os.listdir(env["TMPDIR"])


def plugin_copy(root, pin):
    """The plugin as `omarchy plugin add` leaves it: code and the committed
    checksums, no bin/, no target/."""
    plugin = os.path.join(root, "plugin")
    os.makedirs(plugin)
    for name in ("ui", "scripts"):
        shutil.copytree(os.path.join(REPO, name), os.path.join(plugin, name))
    shutil.copy(os.path.join(REPO, "manifest.json"), plugin)
    with open(os.path.join(plugin, "backend.sha256"), "w") as f:
        f.write("# test pins\n" + pin)
    return plugin


def start(binary_unused, root, plugin, releases, version, **extra):
    h = Harness("/nonexistent", root, root)
    h.stop()
    env = dict(h.env)
    env.pop("OMAFIN_BIN")
    # The stand-in release holds a debug build, far larger than a real one.
    env.update(OMAFIN_UI=os.path.join(plugin, "ui"), OMAFIN_VERSION=version, OMAFIN_RELEASES_URL=releases,
               OMAFIN_FETCH_MAX_BYTES=str(1 << 30), **extra)
    h.env = env
    h.proc = subprocess.Popen(["qs", "-p", h.shell], env=env, stdout=h.log, stderr=subprocess.STDOUT)
    return h


def main():
    binary = os.path.abspath(sys.argv[1])
    version = json.load(open(os.path.join(REPO, "manifest.json")))["version"]
    work = tempfile.mkdtemp(prefix="omafin-fetch-")
    servers = []
    harnesses = []
    try:
        # The checksums committed for this version: both archives and both
        # binaries. Without them no installed plugin could start.
        pins = open(os.path.join(REPO, "backend.sha256")).read()
        for arch in ("x86_64", "aarch64"):
            for suffix in ("", ".tar.gz"):
                name = f"omafin-{version}-linux-{arch}{suffix}"
                assert re.search(rf"^[0-9a-f]{{64}}  {re.escape(name)}$", pins, re.M), f"backend.sha256 does not pin {name}"
        print("ok: backend.sha256 pins this version's archives and binaries")

        # A genuine release: downloaded, checked, run.
        good = os.path.join(work, "good")
        pin = make_release(binary, version, good)
        server, url = serve(good)
        servers.append(server)
        root = os.path.join(work, "a")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        assert check(plugin) == "absent", "nothing is installed yet"
        h = start(binary, root, plugin, url, version)
        harnesses.append(h)
        wait_for("the backend is downloaded and running", lambda: h.ipc("ready") == "yes", 60)
        assert check(plugin) == "pinned" and sha256(os.path.join(plugin, "bin", "omafin")) == sha256(binary)
        out = subprocess.run([os.path.join(plugin, "bin", "omafin"), "version"], capture_output=True, text=True).stdout
        assert out.startswith(f"omafin {version} "), out
        wait_for("the sign-in page", lambda: h.value("!!hooks.setup.item"), 30)
        h.stop()
        print("ok: a fresh install downloads, verifies and runs its backend")

        # A tampered release, its SHA256SUMS rewritten to match: refused,
        # because only the checksum committed in the plugin counts.
        bad = os.path.join(work, "bad")
        good_pin, good_url = pin, url
        pin = make_release(binary, version, bad, tamper=True)
        server, url = serve(bad)
        servers.append(server)
        root = os.path.join(work, "b")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        h = start(binary, root, plugin, url, version)
        harnesses.append(h)
        wait_for("the download is refused", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 60)
        assert "checksum" in h.ipc("js", "service.backendMessage"), h.ipc("js", "service.backendMessage")
        assert not os.path.exists(os.path.join(plugin, "bin", "omafin"))
        h.shot("fetch-refused")
        print("ok: a tampered download is refused and nothing is installed")

        # No committed checksum for this version: nothing is downloaded at all.
        root = os.path.join(work, "c")
        os.makedirs(root)
        plugin = plugin_copy(root, "")
        h = start(binary, root, plugin, url, version)
        harnesses.append(h)
        wait_for("the unpinned download is refused", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 60)
        assert "no checksum" in h.ipc("js", "service.backendMessage"), h.ipc("js", "service.backendMessage")
        assert not os.path.exists(os.path.join(plugin, "bin", "omafin"))
        print("ok: a version without a committed checksum is not downloaded")
        pin, url = good_pin, good_url

        # The archive matches but the binary's checksum is not the pinned one:
        # refused before the binary is ever run.
        root = os.path.join(work, "c2")
        os.makedirs(root)
        archive_line, binary_line = pin.splitlines()
        plugin = plugin_copy(root, archive_line + "\n" + "0" * 64 + binary_line[64:] + "\n")
        code, err, _, _ = run_fetch(plugin, url, OMAFIN_FETCH_MAX_BYTES=1 << 30)
        assert code == 5 and "inside" in err, (code, err)
        assert not os.path.exists(os.path.join(plugin, "bin", "omafin"))
        # And with only the archive pinned, as before binaries were: nothing is downloaded.
        plugin2 = plugin_copy(os.path.join(root, "x"), archive_line + "\n")
        code, err, _, _ = run_fetch(plugin2, url, OMAFIN_FETCH_MAX_BYTES=1 << 30)
        assert code == 5 and "no checksum" in err, (code, err)
        print("ok: a backend that is not the pinned binary is refused unrun")

        # A backend already in bin/ that is not the pinned build. It would
        # answer `version` correctly, which is all the plugin used to ask; now
        # it is never run, and the pinned build takes its place.
        root = os.path.join(work, "g")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        ran = os.path.join(root, "ran")
        os.makedirs(os.path.join(plugin, "bin"))
        planted = os.path.join(plugin, "bin", "omafin")
        with open(planted, "w") as f:
            f.write(f"#!/bin/sh\necho x >> {ran}\necho 'omafin {version} (planted)'\n")
        os.chmod(planted, 0o755)
        assert check(plugin) == "absent" and not os.path.exists(ran)
        done = run_checked(plugin, "version")
        assert done.returncode == 97 and not done.stdout and not os.path.exists(ran), (done.returncode, done.stdout)
        h = start(binary, root, plugin, url, version)
        harnesses.append(h)
        wait_for("the pinned backend replaces it", lambda: h.ipc("ready") == "yes", 60)
        assert not os.path.exists(ran), "the planted backend was run"
        assert sha256(planted) == sha256(binary)
        h.stop()
        print("ok: a backend that is not the pinned build is replaced without being run")

        # The pinned build already in bin/: used as it is, nothing downloaded
        # (the release address answers nothing).
        root = os.path.join(work, "h")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        os.makedirs(os.path.join(plugin, "bin"))
        shutil.copy(binary, os.path.join(plugin, "bin", "omafin"))
        assert check(plugin) == "pinned"
        done = run_checked(plugin, "version")
        assert done.returncode == 0 and done.stdout.startswith(f"omafin {version} "), (done.returncode, done.stdout, done.stderr)
        h = start(binary, root, plugin, f"http://127.0.0.1:{free_port()}", version)
        harnesses.append(h)
        wait_for("the installed backend runs", lambda: h.ipc("ready") == "yes", 60)
        assert h.ipc("js", "service.backendState") == "ready"
        h.stop()
        print("ok: an installed backend that matches its checksum is used without a download")

        # The backend stops while the shell runs, and meanwhile the file in
        # bin/ has become something else: it is checked again before it is
        # started again, so the stand-in is replaced, not run.
        root = os.path.join(work, "h2")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        os.makedirs(os.path.join(plugin, "bin"))
        shutil.copy(binary, os.path.join(plugin, "bin", "omafin"))
        h = start(binary, root, plugin, url, version)
        harnesses.append(h)
        wait_for("the installed backend runs", lambda: h.ipc("ready") == "yes", 60)
        ran = os.path.join(root, "ran")
        planted = os.path.join(plugin, "bin", "omafin")
        os.rename(planted, planted + ".gone")
        with open(planted, "w") as f:
            f.write(f"#!/bin/sh\necho x >> {ran}\nexec sleep 600\n")
        os.chmod(planted, 0o755)
        subprocess.run(["pkill", "-f", "^" + re.escape(planted) + " serve$"], check=True)
        wait_for("the backend is checked, replaced and started again",
                 lambda: sha256(planted) == sha256(binary) and h.ipc("ready") == "yes", 60)
        assert not os.path.exists(ran), "the swapped-in backend was run"
        h.stop()
        print("ok: a backend swapped in while the shell runs is not started after a crash")

        # A build made on this computer, the way `make install` leaves it:
        # the binary and a note of its checksum. It is the person's own: run,
        # and never replaced by a download (the release address answers nothing).
        root = os.path.join(work, "i")
        os.makedirs(root)
        plugin = plugin_copy(root, "")
        os.makedirs(os.path.join(plugin, "bin"))
        own = os.path.join(plugin, "bin", "omafin")
        shutil.copy(binary, own)
        with open(os.path.join(plugin, "bin", ".built-here"), "w") as f:
            f.write(sha256(own) + "\n")
        assert check(plugin) == "built-here"
        h = start(binary, root, plugin, f"http://127.0.0.1:{free_port()}", version)
        harnesses.append(h)
        wait_for("the local build runs", lambda: h.ipc("ready") == "yes", 60)
        assert h.ipc("js", "String(service.devCheckout)") == "true"
        h.stop()
        # The note no longer matches the file: it is not that build any more,
        # so it is not run. A folder named target/ makes no difference.
        os.makedirs(os.path.join(plugin, "target"))
        ran = os.path.join(root, "ran")
        os.remove(own)  # a new file, as a replaced one would be
        with open(own, "w") as f:
            f.write(f"#!/bin/sh\necho x >> {ran}\necho 'omafin {version} (planted)'\n")
        os.chmod(own, 0o755)
        assert check(plugin) == 5, "no pins in this copy, and not the local build"
        assert run_checked(plugin, "version").returncode == 97 and not os.path.exists(ran)
        os.makedirs(root + "-again")
        h = start(binary, root + "-again", plugin, f"http://127.0.0.1:{free_port()}", version)
        harnesses.append(h)
        wait_for("it is refused", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 60)
        assert not os.path.exists(ran), "a backend that is neither pinned nor built here was run"
        h.stop()
        print("ok: a build made here runs; a changed file beside its note, or a target/ folder, does not")

        # A check that cannot find out must not sound like a yes. Each of
        # these used to end the script with whatever status the failing step
        # had; an unreadable backend.sha256 made that 2, which the plugin read
        # as "a build made here" and ran the file. Now the answer is a line
        # and a status that agree, or neither, and --run runs nothing.
        if os.geteuid() != 0:
            root = os.path.join(work, "k")
            os.makedirs(root)
            plugin = plugin_copy(root, pin)
            ran = os.path.join(root, "ran")
            os.makedirs(os.path.join(plugin, "bin"))
            planted = os.path.join(plugin, "bin", "omafin")
            with open(planted, "w") as f:
                f.write(f"#!/bin/sh\necho x >> {ran}\necho 'omafin {version} (planted)'\n")
            os.chmod(planted, 0o755)
            note = os.path.join(plugin, "bin", ".built-here")
            pins_file = os.path.join(plugin, "backend.sha256")

            def cannot_tell(what):
                code = check(plugin)
                assert not isinstance(code, str), f"{what}: the check answered {code}"
                done = run_checked(plugin, "version")
                assert done.returncode not in (0, 10) and not done.stdout, (what, done.returncode, done.stdout)
                assert not os.path.exists(ran), f"{what}: the unchecked backend was run"

            os.chmod(pins_file, 0)
            cannot_tell("backend.sha256 cannot be read")
            os.chmod(pins_file, 0o644)
            with open(note, "w") as f:
                f.write(sha256(planted) + "\n")
            os.chmod(note, 0)
            assert check(plugin) == "absent", "a note that cannot be read is no note"
            assert run_checked(plugin, "version").returncode == 97 and not os.path.exists(ran)
            os.chmod(note, 0o644)
            os.chmod(planted, 0o311)  # runs, but cannot be read to be compared
            assert check(plugin) == "absent"
            assert run_checked(plugin, "version").returncode == 97 and not os.path.exists(ran)
            os.chmod(planted, 0o755)
            os.chmod(os.path.join(plugin, "manifest.json"), 0)
            done = subprocess.run([os.path.join(plugin, "scripts", "fetch-backend.sh"), "--run", "version"],
                                  capture_output=True, text=True, timeout=30)
            assert done.returncode not in (0, 10) and not os.path.exists(ran), done.returncode
            os.chmod(os.path.join(plugin, "manifest.json"), 0o644)
            # A build made here whose checksum cannot be taken is not one:
            # the note is right, and the tool that would confirm it is broken.
            for body in ("exit 2", "exit 0", "echo not-a-checksum"):
                broken = os.path.join(root, "broken")
                shutil.rmtree(broken, ignore_errors=True)
                os.makedirs(broken)
                with open(os.path.join(broken, "sha256sum"), "w") as f:
                    f.write(f"#!/bin/sh\n{body}\n")
                os.chmod(os.path.join(broken, "sha256sum"), 0o755)
                env = dict(os.environ, PATH=broken + os.pathsep + os.environ["PATH"])
                for mode in ("--check", "--run"):
                    done = subprocess.run([os.path.join(plugin, "scripts", "fetch-backend.sh"), mode, *(["version"] if mode == "--run" else [])],
                                          env=env, capture_output=True, text=True, timeout=30)
                    yes = re.search(r"pinned|built-here", done.stdout)
                    assert done.returncode not in (0, 10) and not yes, ("noted build", body, mode, done.returncode, done.stdout)
                assert not os.path.exists(ran), "a broken sha256sum let a build that could not be compared run"
            assert check(plugin) == "built-here", "with its tools working, the noted build is one"
            os.remove(note)  # from here on the file is nobody's build
            # A tool the check relies on that fails or says nothing: here
            # sha256sum and awk, each standing in for any step going wrong.
            for tool, body in (("sha256sum", "exit 2"), ("sha256sum", "exit 0"), ("awk", "exit 2"), ("cat", "exit 2")):
                broken = os.path.join(root, "broken")
                shutil.rmtree(broken, ignore_errors=True)
                os.makedirs(broken)
                with open(os.path.join(broken, tool), "w") as f:
                    f.write(f"#!/bin/sh\n{body}\n")
                os.chmod(os.path.join(broken, tool), 0o755)
                env = dict(os.environ, PATH=broken + os.pathsep + os.environ["PATH"])
                for mode in ("--check", "--run"):
                    done = subprocess.run([os.path.join(plugin, "scripts", "fetch-backend.sh"), mode, *(["version"] if mode == "--run" else [])],
                                          env=env, capture_output=True, text=True, timeout=30)
                    yes = re.search(r"pinned|built-here", done.stdout)
                    assert done.returncode not in (0, 10) and not yes, (tool, body, mode, done.returncode, done.stdout)
                assert not os.path.exists(ran), f"a broken {tool} let the unchecked backend run"
            # The same through the plugin: with backend.sha256 unreadable the
            # window reports a failure; it neither runs the file nor downloads.
            os.chmod(pins_file, 0)
            h = start(binary, root, plugin, url, version)
            harnesses.append(h)
            wait_for("the failed check is reported", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 60)
            assert "cannot be read" in h.ipc("js", "service.backendMessage"), h.ipc("js", "service.backendMessage")
            time.sleep(1)
            assert not os.path.exists(ran) and open(planted).read().startswith("#!/bin/sh"), "the unchecked backend was run or replaced"
            h.stop()
            os.chmod(pins_file, 0o644)
            # A check script that exits with a yes status but does not say so
            # (or says so with the wrong status) is not believed either.
            for body in ("exit 0", "exit 10", "echo 'omafin-backend: built-here'; exit 0", "echo 'omafin-backend: pinned 0.0.0'; exit 0"):
                sub = os.path.join(root, "x" + str(abs(hash(body))))
                os.makedirs(sub)
                copy = plugin_copy(sub, pin)
                os.makedirs(os.path.join(copy, "bin"))
                shutil.copy(planted, os.path.join(copy, "bin", "omafin"))
                with open(os.path.join(copy, "scripts", "fetch-backend.sh"), "w") as f:
                    # Believed, the plugin would go on to --run: that leaves a mark.
                    f.write(f"#!/usr/bin/env bash\n[[ $1 == --run ]] && echo x >> {ran}\n[[ $1 == --check ]] || exit 97\n{body}\n")
                h = start(binary, sub, copy, url, version)
                harnesses.append(h)
                wait_for("the answer is not believed", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 60)
                time.sleep(0.5)
                assert not os.path.exists(ran), f"'{body}' was taken for a verified backend"
                h.stop()
            print("ok: a check that fails to find out is never taken for a verified backend")

        # A fetch that reports success but leaves something else in bin/:
        # reported once, not downloaded again and again.
        root = os.path.join(work, "j")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        script = os.path.join(plugin, "scripts", "fetch-backend.sh")
        count = os.path.join(root, "fetches")
        with open(script, "w") as f:
            f.write(f"#!/usr/bin/env bash\n[[ $1 == --check ]] && {{ echo 'omafin-backend: absent'; exit 1; }}\necho x >> {count}\nexit 0\n")
        h = start(binary, root, plugin, url, version)
        harnesses.append(h)
        wait_for("the mismatch is reported", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 60)
        assert "does not match" in h.ipc("js", "service.backendMessage")
        time.sleep(2)
        assert open(count).read().count("x") == 1, "the download was repeated"
        h.stop()
        print("ok: a download that does not produce the pinned backend is reported, once")

        # A release that sends more than a backend could be, whether or not it
        # admits the length: dropped at the limit, before any checksum.
        hostile = http.server.ThreadingHTTPServer(("127.0.0.1", free_port()), Hostile)
        hostile.daemon_threads = True
        threading.Thread(target=hostile.serve_forever, daemon=True).start()
        servers.append(hostile)
        hostile_url = f"http://127.0.0.1:{hostile.server_address[1]}"
        root = os.path.join(work, "d")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        for kind in ("big-declared", "big-undeclared"):
            code, err, took, left = run_fetch(plugin, f"{hostile_url}/{kind}", OMAFIN_FETCH_MAX_BYTES=1 << 20)
            assert code == 4 and "larger than 1 MiB" in err, (kind, code, err)
            assert took < 30 and not left, (kind, took, left)
            assert not os.path.exists(os.path.join(plugin, "bin", "omafin"))
        print("ok: an oversized download is stopped at the size limit")

        # A release that never finishes: dropped at the deadline.
        code, err, took, left = run_fetch(plugin, f"{hostile_url}/slow", OMAFIN_FETCH_MAX_SECONDS=3)
        assert code == 4 and "longer than 3 seconds" in err, (code, err)
        assert took < 20 and not left, (took, left)
        print("ok: a download that never ends is stopped at the deadline")

        # The same through the plugin: the window reports the failure.
        root = os.path.join(work, "e")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        h = start(binary, root, plugin, f"{hostile_url}/slow", version, OMAFIN_FETCH_MAX_SECONDS="3")
        harnesses.append(h)
        wait_for("the endless download fails", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 30)
        assert "longer than 3 seconds" in h.ipc("js", "service.backendMessage"), h.ipc("js", "service.backendMessage")
        h.stop()

        # A fetch script that ignores its own deadline: the plugin's watchdog
        # stops it, and the download it had running goes with it.
        root = os.path.join(work, "f")
        os.makedirs(root)
        plugin = plugin_copy(root, pin)
        script = os.path.join(plugin, "scripts", "fetch-backend.sh")
        marker = os.path.join(root, "fetch.pid")
        with open(script, "w") as f:
            f.write(f"#!/usr/bin/env bash\n[[ $1 == --check ]] && {{ echo 'omafin-backend: absent'; exit 1; }}\necho $$ > {marker}\nexec sleep 600\n")
        h = start(binary, root, plugin, f"{hostile_url}/slow", version, OMAFIN_FETCH_MAX_SECONDS="1")
        harnesses.append(h)
        wait_for("the watchdog gives up", lambda: h.ipc("js", "service ? service.backendState : ''") == "failed", 40)
        assert "longer than 1 seconds" in h.ipc("js", "service.backendMessage"), h.ipc("js", "service.backendMessage")
        pid = int(open(marker).read())
        wait_for("the stuck script is stopped", lambda: not os.path.exists(f"/proc/{pid}"), 10)
        h.stop()
        print("ok: the plugin's watchdog stops a fetch that overruns")
        print("all fetch checks passed")
    finally:
        for h in harnesses:
            h.stop()
        for s in servers:
            s.shutdown()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
