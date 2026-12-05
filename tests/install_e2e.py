#!/usr/bin/env python3
"""install.sh end to end, the way the README's lines run it: fed to bash, with a
commit to install. GitHub is a local repository (git's insteadOf), the release
a local stand-in, Omarchy two stubs, and sudo a stub that records being called,
because an install that was not asked to build must never reach for it.

Also checks the install lines in README.md against the commit they name.

usage: install_e2e.py path/to/omafin
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fetch_e2e import make_release, serve, sha256  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
NAME = "omafin"
ENV = "OMAFIN"
GITHUB = f"https://github.com/dpetrariu/{NAME}.git"


def git(cwd, *args):
    done = subprocess.run(["git", "-C", cwd, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                           "-c", "commit.gpgsign=false", *args], capture_output=True, text=True)
    assert done.returncode == 0, (args, done.stderr)
    return done.stdout.strip()


def readme_lines():
    """The install lines must run exactly what they name: install.sh as the
    named commit has it, and a commit that pins the backends of its version."""
    text = open(os.path.join(REPO, "README.md")).read()
    block = re.search(r"<!-- install:begin -->\n(.*?)<!-- install:end -->", text, re.S)
    assert block, "README.md has no install markers"
    assert "/main/install.sh" not in text and "| bash" not in text, "README.md runs an installer it has not pinned"
    if not block.group(1).strip():
        print("note: README.md has no install lines yet; scripts/release.sh writes them")
        return
    url = re.search(rf"raw\.githubusercontent\.com/dpetrariu/{NAME}/([0-9a-f]{{40}})/install\.sh", block.group(1))
    digest = re.search(rf'echo "([0-9a-f]{{64}})  {NAME}-install\.sh" \| sha256sum --check', block.group(1))
    commits = set(re.findall(r"\b[0-9a-f]{40}\b", block.group(1)))
    assert url and digest, "the install lines do not pin install.sh by commit and checksum"
    commit = url.group(1)
    assert commits == {commit}, f"the install lines name more than one commit: {commits}"
    assert f"{ENV}_COMMIT={commit} bash {NAME}-install.sh" in block.group(1)
    assert f"git checkout --detach {commit}" in block.group(1)
    have = subprocess.run(["git", "-C", REPO, "cat-file", "-e", f"{commit}^{{commit}}"], capture_output=True)
    if have.returncode != 0:
        print(f"note: commit {commit[:7]} is not in this checkout (a shallow clone?); its install.sh was not compared")
        return
    script = subprocess.run(["git", "-C", REPO, "show", f"{commit}:install.sh"], capture_output=True).stdout
    assert hashlib.sha256(script).hexdigest() == digest.group(1), "README.md's checksum is not install.sh at the commit it names"
    version = json.loads(git(REPO, "show", f"{commit}:manifest.json"))["version"]
    pins = git(REPO, "show", f"{commit}:backend.sha256")
    for arch in ("x86_64", "aarch64"):
        for suffix in ("", ".tar.gz"):
            assert re.search(rf"^[0-9a-f]{{64}}  {NAME}-{re.escape(version)}-linux-{arch}{re.escape(suffix)}$", pins, re.M), \
                f"commit {commit[:7]} does not pin {NAME}-{version}-linux-{arch}{suffix}"
    assert f"install {NAME.capitalize()} {version}." in block.group(1)
    print(f"ok: README.md installs {version} from {commit[:7]}, which pins its own backends")


def main():
    binary = os.path.abspath(sys.argv[1])
    readme_lines()
    version = json.load(open(os.path.join(REPO, "manifest.json")))["version"]
    work = tempfile.mkdtemp(prefix=f"{NAME}-install-")
    servers = []
    try:
        release = os.path.join(work, "release")
        pin = make_release(binary, version, release)
        server, url = serve(release)
        servers.append(server)

        # "GitHub": this working tree as a repository with two commits. The
        # first has no checksums for its version, like a release tag used to;
        # the second pins the stand-in release and is tagged.
        origin = os.path.join(work, "origin")
        os.makedirs(origin)
        files = subprocess.run(["git", "-C", REPO, "ls-files", "-co", "--exclude-standard", "-z"],
                               capture_output=True, text=True).stdout.split("\0")
        for name in filter(None, files):
            if os.path.isfile(os.path.join(REPO, name)):
                os.makedirs(os.path.dirname(os.path.join(origin, name)) or origin, exist_ok=True)
                shutil.copy2(os.path.join(REPO, name), os.path.join(origin, name))
        git(origin, "init", "--quiet", "-b", "main")
        git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
        with open(os.path.join(origin, "backend.sha256"), "w") as f:
            f.write("# nothing pinned\n")
        git(origin, "commit", "--quiet", "--allow-empty", "-m", "before")  # as on GitHub, no release is the first commit
        git(origin, "add", "-A")
        git(origin, "commit", "--quiet", "-m", "unpinned")
        unpinned = git(origin, "rev-parse", "HEAD")
        with open(os.path.join(origin, "backend.sha256"), "w") as f:
            f.write("# test pins\n" + pin)
        git(origin, "commit", "--quiet", "-am", "pinned")
        pinned = git(origin, "rev-parse", "HEAD")
        git(origin, "tag", f"v{version}")

        fakebin = os.path.join(work, "fakebin")
        os.makedirs(fakebin)
        calls = os.path.join(work, "calls")
        for tool in ("omarchy", "omarchy-shell", "sudo"):
            with open(os.path.join(fakebin, tool), "w") as f:
                f.write(f'#!/bin/sh\necho "{tool} $*" >> {calls}\n')
            os.chmod(os.path.join(fakebin, tool), 0o755)
        gitconfig = os.path.join(work, "gitconfig")
        with open(gitconfig, "w") as f:
            f.write(f'[url "file://{origin}"]\n\tinsteadOf = {GITHUB}\n[protocol "file"]\n\tallow = always\n'
                    "[advice]\n\tdetachedHead = false\n")

        def install(home, *args, script=None, **env):
            base = {k: v for k, v in os.environ.items() if not k.startswith((ENV + "_", "XDG_", "GIT_"))}
            base.update(HOME=home, PATH=env.pop("PATH", fakebin + os.pathsep + os.environ["PATH"]), GIT_CONFIG_GLOBAL=gitconfig,
                        GIT_CONFIG_NOSYSTEM="1", XDG_DATA_HOME=os.path.join(home, "data"),
                        XDG_CONFIG_HOME=os.path.join(home, "config"), TMPDIR=os.path.join(home, "tmp"),
                        **{f"{ENV}_RELEASES_URL": url, f"{ENV}_FETCH_MAX_BYTES": str(1 << 30)}, **env)
            os.makedirs(base["TMPDIR"], exist_ok=True)
            open(calls, "w").close()
            if script:  # run as a file, the way the README's lines do
                done = subprocess.run(["bash", script, *args], env=base, cwd=os.path.dirname(script),
                                      capture_output=True, text=True, timeout=300)
            else:
                with open(os.path.join(REPO, "install.sh")) as stdin:
                    done = subprocess.run(["bash", "-s", "--", *args], stdin=stdin, env=base, cwd=home,
                                          capture_output=True, text=True, timeout=300)
            return done, open(calls).read()

        # The README's way: a commit is named, and it pins its backend.
        home = os.path.join(work, "home-a")
        os.makedirs(home)
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": pinned})
        assert done.returncode == 0, (done.stdout, done.stderr)
        code = os.path.join(home, "data", f"{NAME}-plugin")
        assert git(code, "rev-parse", "HEAD") == pinned
        assert sha256(os.path.join(code, "bin", NAME)) == sha256(binary)
        assert os.path.realpath(os.path.join(home, "config", "omarchy", "plugins", f"dpetrariu.{NAME}")) == os.path.realpath(code)
        assert os.path.isfile(os.path.join(home, "data", "applications", f"{NAME}.desktop"))
        assert "sudo" not in called and f"omarchy plugin enable dpetrariu.{NAME}" in called, called
        assert not os.path.isdir(os.path.join(code, "target")), "the install compiled something"
        print("ok: the named commit is installed with its pinned backend, nothing built, no sudo")

        # Run again without a commit: the newest release tag, which pins its
        # own backend; the backend already there is kept, not downloaded again.
        mtime = os.stat(os.path.join(code, "bin", NAME)).st_mtime_ns
        done, called = install(home, "--no-restart")
        assert done.returncode == 0, (done.stdout, done.stderr)
        assert git(code, "rev-parse", "HEAD") == pinned and "sudo" not in called
        assert os.stat(os.path.join(code, "bin", NAME)).st_mtime_ns == mtime
        print("ok: an update to the newest release tag keeps the verified backend")

        # A commit that does not pin its backend: the install stops. It used
        # to fall back to compiling, installing packages with sudo on the way.
        home = os.path.join(work, "home-b")
        os.makedirs(home)
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": unpinned})
        code = os.path.join(home, "data", f"{NAME}-plugin")
        assert done.returncode != 0, done.stdout
        assert "Building" not in done.stdout and "Installing build tools" not in done.stdout, done.stdout
        assert "--build" in done.stderr and "no checksum" in done.stderr, done.stderr
        assert "sudo" not in called and "omarchy plugin enable" not in called, called
        assert not os.path.exists(os.path.join(code, "bin", NAME)) and not os.path.isdir(os.path.join(code, "target"))
        assert not os.path.lexists(os.path.join(home, "config", "omarchy", "plugins", f"dpetrariu.{NAME}"))
        print("ok: without a pinned backend the install stops: no build, no sudo, nothing linked")

        # The README's lines save the installer into the current folder. If
        # that happens to be a checkout of the plugin, the named commit is
        # still what gets installed, into the usual place, not that checkout.
        home = os.path.join(work, "home-d")
        checkout = os.path.join(home, "somewhere")
        os.makedirs(home)
        shutil.copytree(origin, checkout)
        os.makedirs(os.path.join(checkout, "bin"))
        with open(os.path.join(checkout, "bin", ".built-here"), "w") as f:
            f.write("0" * 64 + "\n")
        done, called = install(home, "--no-restart", script=os.path.join(checkout, "install.sh"), **{f"{ENV}_COMMIT": pinned})
        assert done.returncode == 0, (done.stdout, done.stderr)
        code = os.path.join(home, "data", f"{NAME}-plugin")
        assert git(code, "rev-parse", "HEAD") == pinned and sha256(os.path.join(code, "bin", NAME)) == sha256(binary)
        assert "Building" not in done.stdout and not os.path.exists(os.path.join(checkout, "bin", NAME))
        print("ok: with a commit named, a checkout the installer lies in is left alone")

        # An update that cannot finish leaves the installed plugin exactly as
        # it was. The folder is linked into the shell, so a checkout moved to
        # a commit whose backend then fails to arrive would be run as it is
        # on the next restart: older code, or code without its backend.
        home = os.path.join(work, "home-a")
        code = os.path.join(home, "data", f"{NAME}-plugin")
        before = (git(code, "rev-parse", "HEAD"), sha256(os.path.join(code, "bin", NAME)))
        tree = git(code, "status", "--porcelain")
        # ...a commit without checksums for its backend:
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": unpinned})
        assert done.returncode != 0 and "no checksum" in done.stderr, (done.stdout, done.stderr)
        assert (git(code, "rev-parse", "HEAD"), sha256(os.path.join(code, "bin", NAME))) == before, "a refused update moved the checkout"
        # ...a commit that does not exist:
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": "0" * 40})
        assert done.returncode != 0, done.stdout
        assert (git(code, "rev-parse", "HEAD"), sha256(os.path.join(code, "bin", NAME))) == before
        # ...a release whose download fails (a newer commit pinning a backend
        # the release does not serve), with the installed backend not the one
        # it wants:
        with open(os.path.join(origin, "backend.sha256"), "w") as f:
            f.write("# pins nothing the release has\n" + "".join(
                "1" * 64 + line[64:] + "\n" for line in pin.splitlines()))
        git(origin, "commit", "--quiet", "-am", "pins a backend that is not there")
        missing = git(origin, "rev-parse", "HEAD")
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": missing})
        assert done.returncode != 0 and "Nothing was changed" in done.stderr, (done.stdout, done.stderr)
        assert (git(code, "rev-parse", "HEAD"), sha256(os.path.join(code, "bin", NAME))) == before, "a failed download moved the checkout"
        assert git(code, "status", "--porcelain") == tree and "sudo" not in called
        assert not [n for n in os.listdir(os.path.join(code, "bin")) if n.startswith(".new")]
        git(origin, "reset", "--quiet", "--hard", pinned)
        print("ok: an update that cannot finish leaves the installed commit and backend as they were")

        # Updates with --build. The commit is built in a folder of the run,
        # so a build that fails, whatever it wrote, leaves the installed
        # plugin alone: commit, backend and its note (or the lack of one).
        real_mv = shutil.which("mv")
        started = os.path.join(work, "build-started")
        good_make = ('#!/bin/sh\n[ "$1" = -C ] || exit 2\ntouch %s\n%%s\nmkdir -p "$2/bin"\nprintf "#!/bin/sh\\necho built here\\n" > "$2/bin/%s"\n'
                     'chmod 755 "$2/bin/%s"\nsha256sum < "$2/bin/%s" | cut -d" " -f1 > "$2/bin/.built-here"\n%%s\n' % (started, NAME, NAME, NAME))

        def tools(name, make, mv_fails=None):  # a PATH with this make, and an mv that fails for one target
            where = os.path.join(work, name)
            os.makedirs(where)
            with open(os.path.join(where, "make"), "w") as f:
                f.write(make)
            with open(os.path.join(where, "cargo"), "w") as f:
                f.write("#!/bin/sh\nexit 0\n")
            if mv_fails:
                with open(os.path.join(where, "mv"), "w") as f:
                    f.write('#!/bin/sh\ncase "$1" in %s) exit 1 ;; esac\nexec %s "$@"\n' % (mv_fails, real_mv))
            for tool in os.listdir(where):
                os.chmod(os.path.join(where, tool), 0o755)
            return where + os.pathsep + fakebin + os.pathsep + os.environ["PATH"]

        note = os.path.join(code, "bin", ".built-here")
        tmp = os.path.join(home, "tmp")

        def leftovers():
            return [n for n in os.listdir(os.path.dirname(code)) if n.startswith(f".{NAME}-install.")]

        def as_it_was(noted):
            return (not leftovers() and (git(code, "rev-parse", "HEAD"), sha256(os.path.join(code, "bin", NAME))) == before
                    and (open(note).read() if os.path.exists(note) else None) == noted
                    and sorted(os.listdir(os.path.join(code, "bin"))) == sorted([NAME] + ([".built-here"] if noted else []))
                    and os.access(os.path.join(code, "bin", NAME), os.X_OK) and not os.listdir(tmp)
                    and git(code, "status", "--porcelain") == tree)

        os.makedirs(os.path.join(code, "target"), exist_ok=True)  # cargo's folder, as after any build
        tree = git(code, "status", "--porcelain")
        for noted in (None, sha256(os.path.join(code, "bin", NAME)) + "\n"):
            if noted:
                with open(note, "w") as f:
                    f.write(noted)
            failures = {
                "the build fails": tools(f"fails-{bool(noted)}", good_make % ("", "exit 1")),
                "the build leaves no backend": tools(f"empty-{bool(noted)}", "#!/bin/sh\nexit 0\n"),
                "the folders cannot exchange names": tools(f"no-exchange-{bool(noted)}", good_make % ("", ""), mv_fails="--exchange"),
            }
            for what, path in failures.items():
                done, called = install(home, "--no-restart", "--build", PATH=path, **{f"{ENV}_COMMIT": unpinned})
                assert done.returncode != 0, (what, done.stdout)
                assert as_it_was(noted), (what, noted, done.stderr, os.listdir(os.path.join(code, "bin")), os.listdir(tmp))
                assert "as it was before" in done.stderr and "sudo" not in called, (what, done.stderr, called)
        print("ok: an update with --build that fails, in the build or in the exchange, leaves commit, backend and note as they were")

        # The installer stopped (SIGTERM) while the build runs: it waits for
        # the build to end before it clears up, so nothing of it is still
        # running afterwards; and stopped a second time while it clears up, it
        # still finishes.
        os.remove(started) if os.path.exists(started) else None
        path = tools("slow-build", good_make % ("sleep 3", ""))
        base = {k: v for k, v in os.environ.items() if not k.startswith((ENV + "_", "XDG_", "GIT_"))}
        base.update(HOME=home, PATH=path, GIT_CONFIG_GLOBAL=gitconfig, GIT_CONFIG_NOSYSTEM="1", XDG_DATA_HOME=os.path.join(home, "data"),
                    XDG_CONFIG_HOME=os.path.join(home, "config"), TMPDIR=tmp, **{f"{ENV}_COMMIT": unpinned})
        with open(os.path.join(REPO, "install.sh")) as stdin:
            running = subprocess.Popen(["bash", "-s", "--", "--no-restart", "--build"], stdin=stdin, env=base, cwd=home,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        deadline = time.time() + 60
        while not os.path.exists(started) and time.time() < deadline:
            time.sleep(0.1)
        assert os.path.exists(started), "the build did not start"
        # A second install of the same folder meanwhile is turned away at once.
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": pinned})
        assert done.returncode != 0 and "install lock" in done.stderr, (done.stdout, done.stderr)
        running.terminate()
        time.sleep(0.5)
        running.terminate()
        out, err = running.communicate(timeout=60)
        assert running.returncode == 143 and "as it was before" in err, (running.returncode, out, err)
        time.sleep(4)  # anything still running would have written by now
        assert as_it_was(noted), (os.listdir(os.path.join(code, "bin")), os.listdir(tmp))
        print("ok: an installer stopped during the build clears up after the build has ended, and changes nothing")

        # The installer replaces the folder as a whole, so one with anything
        # of the person's own in it is refused before anything is fetched or
        # built, however git was told to look at it: a file changed, a file
        # added (also one git is set not to list, or to ignore), a change git
        # was told to pass over, a commit of their own.
        def refused(what):
            done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": unpinned})
            assert done.returncode != 0 and "left alone" in done.stderr and "Installing the backend" not in done.stdout, (what, done.stdout, done.stderr)
            assert git(code, "rev-parse", "HEAD") == before[0] and not leftovers(), what

        def edit(name, text="mine\n"):
            with open(os.path.join(code, name), "a") as f:
                f.write(text)

        edit("manifest.json", "\n")
        refused("a changed file")
        git(code, "update-index", "--skip-worktree", "manifest.json")
        refused("a changed file git was told to pass over")
        git(code, "update-index", "--no-skip-worktree", "manifest.json")
        git(code, "checkout", "--quiet", "--", "manifest.json")
        edit("notes.txt")
        refused("an added file")
        git(code, "config", "status.showUntrackedFiles", "no")
        refused("an added file git is set not to list")
        git(code, "config", "--unset", "status.showUntrackedFiles")
        os.remove(os.path.join(code, "notes.txt"))
        edit(".env")
        with open(os.path.join(code, ".git", "info", "exclude"), "a") as f:
            f.write(".env\n")
        refused("an added file an ignore rule of the person's covers")
        assert open(os.path.join(code, ".env")).read() == "mine\n"
        os.remove(os.path.join(code, ".env"))
        git(code, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "--quiet", "--allow-empty", "-m", "mine")
        refused_at = git(code, "rev-parse", "HEAD")
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": unpinned})
        assert done.returncode != 0 and "left alone" in done.stderr and git(code, "rev-parse", "HEAD") == refused_at, done.stderr
        git(code, "checkout", "--quiet", "--detach", before[0])
        # ...also one that takes the installed commit's place (amended).
        edit("manifest.json", "\n")
        git(code, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "--quiet", "-a", "--amend", "-m", "mine")
        refused_at = git(code, "rev-parse", "HEAD")
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": unpinned})
        assert done.returncode != 0 and "left alone" in done.stderr and git(code, "rev-parse", "HEAD") == refused_at, done.stderr
        git(code, "checkout", "--quiet", "--detach", before[0])
        assert as_it_was(noted)
        print("ok: a folder with anything of the person's own in it is not replaced")

        # A folder that looks like the leftover of a killed install is
        # pointed out, never removed: its name alone does not make it one.
        stray = os.path.join(os.path.dirname(code), f".{NAME}-install.killed00")
        os.makedirs(os.path.join(stray, "bin"))
        with open(os.path.join(stray, "bin", "keep"), "w") as f:
            f.write("whose?")

        # And one that works: the commit, the backend built from it and its
        # note arrive together, and the plugin's own check accepts the build.
        done, called = install(home, "--no-restart", "--build", PATH=tools("builds", good_make % ("", "")), **{f"{ENV}_COMMIT": unpinned})
        assert done.returncode == 0, (done.stdout, done.stderr)
        assert git(code, "rev-parse", "HEAD") == unpinned and open(os.path.join(code, "bin", NAME)).read() == "#!/bin/sh\necho built here\n"
        assert open(note).read() == sha256(os.path.join(code, "bin", NAME)) + "\n"
        assert open(os.path.join(stray, "bin", "keep")).read() == "whose?" and "can be removed" in done.stderr, done.stderr
        shutil.rmtree(stray)
        assert sorted(os.listdir(os.path.join(code, "bin"))) == [".built-here", NAME] and not os.listdir(tmp) and not leftovers()
        assert not os.path.exists(os.path.join(code, "target")) and git(code, "status", "--porcelain") == ""
        check = subprocess.run(["bash", os.path.join(code, "scripts", "fetch-backend.sh"), "--check"], capture_output=True, text=True)
        assert (check.returncode, check.stdout.strip()) == (10, f"{NAME}-backend: built-here"), (check.returncode, check.stdout, check.stderr)
        # Back to the release: its backend, and no note.
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": pinned})
        assert done.returncode == 0 and git(code, "rev-parse", "HEAD") == pinned, (done.stdout, done.stderr)
        assert sha256(os.path.join(code, "bin", NAME)) == before[1] and sorted(os.listdir(os.path.join(code, "bin"))) == [NAME]
        print("ok: an update with --build installs the commit, its backend and its note together")

        # A checkout with a build of its own (make install's note beside the
        # backend), and no tools to build with: running ./install.sh there
        # asks for no password and installs no package. It used to take the
        # note as a request to build, and reach for sudo. Only --build does.
        home = os.path.join(work, "home-e")
        checkout = os.path.join(home, "dev")
        os.makedirs(home)
        shutil.copytree(origin, checkout)
        os.makedirs(os.path.join(checkout, "bin"))
        shutil.copy(binary, os.path.join(checkout, "bin", NAME))
        with open(os.path.join(checkout, "bin", ".built-here"), "w") as f:
            f.write(sha256(binary) + "\n")
        bare = os.path.join(work, "bare-path")
        os.makedirs(bare)
        for tool in ("bash", "sh", "env", "git", "sed", "awk", "grep", "cut", "head", "tail", "sort", "cat", "dirname", "basename",
                     "sha256sum", "uname", "mktemp", "rm", "mkdir", "cp", "mv", "ln", "install", "tar", "readlink", "sleep",
                     "seq", "stat", "rmdir", "flock", "realpath", "sync", "cmp", "timeout", "curl", "printf", "pwd", "tr", "ls", "chmod", "test"):
            found = shutil.which(tool)
            if found:
                os.symlink(found, os.path.join(bare, tool))
        done, called = install(home, "--no-restart", script=os.path.join(checkout, "install.sh"), PATH=fakebin + os.pathsep + bare)
        assert "sudo" not in called, f"a build nobody asked for reached for sudo: {called}"
        assert done.returncode != 0 and "--build" in done.stderr, (done.returncode, done.stdout, done.stderr)
        assert "Installing build tools" not in done.stdout and "Installing Rust" not in done.stdout, done.stdout
        assert sha256(os.path.join(checkout, "bin", NAME)) == sha256(binary), "the checkout's own build was replaced"
        # A note that does not match the backend is no note: the release is installed.
        with open(os.path.join(checkout, "bin", ".built-here"), "w") as f:
            f.write("0" * 64 + "\n")
        done, called = install(home, "--no-restart", script=os.path.join(checkout, "install.sh"), PATH=fakebin + os.pathsep + bare)
        assert done.returncode == 0 and "sudo" not in called and "Building" not in done.stdout, (done.stdout, done.stderr, called)
        assert not os.path.exists(os.path.join(checkout, "bin", ".built-here"))
        print("ok: a build marker alone never installs packages; only --build does")

        # Anything but a full commit SHA is refused before anything is fetched.
        home = os.path.join(work, "home-c")
        os.makedirs(home)
        done, called = install(home, "--no-restart", **{f"{ENV}_COMMIT": "main"})
        assert done.returncode != 0 and "full 40-character" in done.stderr, done.stderr
        assert not os.path.exists(os.path.join(home, "data", f"{NAME}-plugin"))
        print("ok: a branch name in place of a commit is refused")
        print("all install checks passed")
    finally:
        for s in servers:
            s.shutdown()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
