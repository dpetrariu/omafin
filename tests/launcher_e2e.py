#!/usr/bin/env python3
"""scripts/install-launcher.sh puts Omafin's desktop entry and icon into the
person's data folder, and must never replace or remove a file that is not
Omafin's own, unchanged. Everything happens in a temporary XDG_DATA_HOME.

usage: launcher_e2e.py
"""
import hashlib
import os
import shutil
import subprocess
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SCRIPT = os.path.join(REPO, "scripts", "install-launcher.sh")
NAME = "omafin"
# Source in the repository -> where it goes under XDG_DATA_HOME.
FILES = {
    f"setup/{NAME}.desktop": f"applications/{NAME}.desktop",
    f"setup/{NAME}-app.svg": f"icons/hicolor/scalable/apps/{NAME}.svg",
}
PLACEHOLDER = b"OMAFIN_DIR"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def read(path):
    with open(path, "rb") as f:
        return f.read()


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def shipped():
    lines = [l.split("  ", 1) for l in open(os.path.join(REPO, "setup", "shipped.sha256")).read().splitlines()
             if l and not l.startswith("#")]
    return {(name, digest) for digest, name in lines}


def rendered(source):
    return read(os.path.join(REPO, source)).replace(PLACEHOLDER, REPO.encode())


def run(data, *args):
    env = dict(os.environ, XDG_DATA_HOME=data)
    done = subprocess.run([SCRIPT, *args], env=env, capture_output=True, text=True, timeout=60)
    assert done.returncode == 0, (done.returncode, done.stderr)
    return done.stdout.strip(), done.stderr


def main():
    # Every file as it is now is on the list of shipped versions, or a later
    # version could not tell an untouched copy of this one from an edited file.
    listed = shipped()
    for source in FILES:
        assert (source, sha(read(os.path.join(REPO, source)))) in listed, \
            f"{source} changed: add its checksum to setup/shipped.sha256"
    print("ok: the current launcher files are listed in setup/shipped.sha256")

    work = tempfile.mkdtemp(prefix=f"{NAME}-launcher-")
    try:
        # A first run writes everything; a second changes nothing.
        data = os.path.join(work, "a")
        out, err = run(data)
        assert out == "installed" and not err, (out, err)
        for source, target in FILES.items():
            assert read(os.path.join(data, target)) == rendered(source), target
        before = {t: os.stat(os.path.join(data, t)).st_mtime_ns for t in FILES.values()}
        out, err = run(data)
        assert out == "" and not err, (out, err)
        assert before == {t: os.stat(os.path.join(data, t)).st_mtime_ns for t in FILES.values()}
        print("ok: a fresh data folder gets the entries and the icon, once")

        # Files the person edited, or put there themselves, are kept on every
        # later run, and named.
        for target in FILES.values():
            with open(os.path.join(data, target), "ab") as f:
                f.write(b"\n# mine\n")
        edited = {t: read(os.path.join(data, t)) for t in FILES.values()}
        for _ in range(2):
            out, err = run(data)
            assert out == "", out
            for target in FILES.values():
                assert read(os.path.join(data, target)) == edited[target], f"{target} was replaced"
                assert os.path.join(data, target) in err, err
        print("ok: edited files are kept")

        # Somebody's own files under those names, never written by Omafin:
        # kept on install and on removal. A link is somebody's own too.
        data = os.path.join(work, "b")
        own = {t: f"my own {t}\n".encode() for t in FILES.values()}
        targets = list(FILES.values())
        for target in targets[:-1]:
            write(os.path.join(data, target), own[target])
        elsewhere = os.path.join(work, "elsewhere.svg")
        write(elsewhere, own[targets[-1]])
        os.makedirs(os.path.dirname(os.path.join(data, targets[-1])))
        os.symlink(elsewhere, os.path.join(data, targets[-1]))
        for args in ((), ("--remove",)):
            out, err = run(data, *args)
            assert out == "", (args, out)
            for target in targets:
                assert read(os.path.join(data, target)) == own[target], f"{target} was touched by {args}"
            assert os.path.islink(os.path.join(data, targets[-1]))
        print("ok: files that were never Omafin's are kept, by install and by removal")

        # What an earlier version installed, before checksums were noted:
        # recognised by content and brought up to date.
        data = os.path.join(work, "c")
        git = subprocess.run(["git", "-C", REPO, "rev-parse", "--is-inside-work-tree"], capture_output=True).returncode == 0
        olds = 0
        for source, target in FILES.items():
            write(os.path.join(data, target), rendered(source))
            if not git:
                continue
            revs = subprocess.run(["git", "-C", REPO, "log", "--format=%H", "--", source],
                                  capture_output=True, text=True).stdout.split()
            for rev in revs:
                old = subprocess.run(["git", "-C", REPO, "show", f"{rev}:{source}"], capture_output=True).stdout
                if old and old != read(os.path.join(REPO, source)):
                    assert (source, sha(old)) in listed, f"{source} at {rev[:7]} is missing from setup/shipped.sha256"
                    write(os.path.join(data, target), old.replace(PLACEHOLDER, REPO.encode()))
                    olds += 1
                    break
        history = git and int(subprocess.run(["git", "-C", REPO, "rev-list", "--count", "HEAD"],
                                             capture_output=True, text=True).stdout or 0) > 1
        assert olds > 0 or not history, "no earlier version of a launcher file was tried"
        out, err = run(data)
        assert not err, err
        for source, target in FILES.items():
            assert read(os.path.join(data, target)) == rendered(source), f"{target} was not updated"
        print(f"ok: files from an earlier version are recognised and updated ({olds} older versions tried)")

        # A file Omafin wrote that is on no list (as a later version's
        # would be to this one) is known by the checksum noted when it was
        # written, and by nothing else.
        data = os.path.join(work, "d")
        run(data)
        record = os.path.join(data, NAME, "launcher.sha256")
        first = os.path.join(data, targets[0])
        future = b"[Desktop Entry]\nName=A later version\n"
        write(first, future)
        out, err = run(data)
        assert read(first) == future and first in err, "a file with no note was taken for Omafin's"
        lines = [l for l in open(record).read().splitlines() if not l.endswith("  " + first)]
        with open(record, "w") as f:
            f.write("\n".join(lines + [f"{sha(future)}  {first}"]) + "\n")
        out, err = run(data)
        assert out == "installed" and read(first) == rendered(list(FILES)[0]), "the noted file was not updated"
        # A damaged record makes nothing ours.
        write(first, future)
        with open(record, "w") as f:
            f.write(f"  {first}\ngarbage\n\n")
        out, err = run(data)
        assert read(first) == future and first in err
        print("ok: the note of what was written, and only it, makes an unlisted file Omafin's")

        # A file that cannot be read is not known to be ours: kept.
        if os.geteuid() != 0:
            data = os.path.join(work, "e")
            first = os.path.join(data, targets[0])
            write(first, b"private\n")
            os.chmod(first, 0)
            for args in ((), ("--remove",)):
                out, err = run(data, *args)
                assert os.path.exists(first) and os.stat(first).st_size == 8 and first in err, (args, out, err)
            os.chmod(first, 0o600)
            assert read(first) == b"private\n"
            print("ok: an unreadable file is kept")

        # Names a staging file could be given are no way in: links lying
        # under them (the names earlier versions staged through) are neither
        # followed nor replaced with something that is.
        data = os.path.join(work, "g")
        victim = os.path.join(work, "victim")
        write(victim, b"not yours\n")
        traps = [os.path.join(data, NAME, "launcher.sha256.new")]
        for target in targets:
            folder, base = os.path.split(os.path.join(data, target))
            traps.append(os.path.join(folder, f".{base}.new"))
        for trap in traps:
            os.makedirs(os.path.dirname(trap), exist_ok=True)
            os.symlink(victim, trap)
        out, err = run(data)
        assert out == "installed" and not err, (out, err)
        run(data, "--remove")
        run(data)
        assert read(victim) == b"not yours\n", "a staging name was written through a link"
        assert all(os.path.islink(t) for t in traps)
        # The record itself as a link to somebody's list: not believed, not written through.
        os.remove(record := os.path.join(data, NAME, "launcher.sha256"))
        first = os.path.join(data, targets[0])
        write(first, b"mine\n")
        write(victim, f"{sha(b'mine' + bytes([10]))}  {first}\n".encode())
        listed_elsewhere = read(victim)
        os.symlink(victim, record)
        out, err = run(data)
        assert read(first) == b"mine\n" and first in err, "a record behind a link was believed"
        assert read(victim) == listed_elsewhere, "the record was written through a link"
        leftovers = [n for folder in {os.path.dirname(os.path.join(data, t)) for t in targets} | {os.path.join(data, NAME)}
                     for n in os.listdir(folder) if n.startswith(f".{NAME}-") and not n.endswith(".new")]
        assert not leftovers, leftovers
        print("ok: staging names and the record are never followed through a link")

        # Somebody saves their own entry at the very moment the script is
        # replacing an old one of Omafin's. Their file must survive every
        # time: the script judges the file it took out of place, not the one
        # it looked at a moment earlier. An old Omafin entry is put back
        # and overwritten by "the person" as fast as possible while the script
        # runs in a loop.
        data = os.path.join(work, "h")
        run(data)
        first = os.path.join(data, targets[0])
        record = os.path.join(data, NAME, "launcher.sha256")
        old = b"[Desktop Entry]\nName=An older Omafin\n"
        keep = [l for l in open(record).read().splitlines() if not l.endswith("  " + first)]
        lost = []
        stop = threading.Event()

        def person():
            n = 0
            scratch = os.path.join(work, "h-scratch")
            while not stop.is_set():
                n += 1
                # The record says the old entry is Omafin's...
                with open(record + ".test", "w") as f:
                    f.write("\n".join(keep + [f"{sha(old)}  {first}"]) + "\n")
                os.replace(record + ".test", record)
                write(scratch, old)
                os.replace(scratch, first)
                time.sleep(0.002)
                # ...and then the person saves their own over it.
                mine = f"mine {n}\n".encode()
                write(scratch, mine)
                os.replace(scratch, first)
                time.sleep(0.01)
                # Theirs must still be there (it may be out of place for an instant).
                for _ in range(200):
                    try:
                        if read(first) == mine:
                            break
                    except FileNotFoundError:
                        pass
                    time.sleep(0.005)
                else:
                    lost.append(n)

        thread = threading.Thread(target=person)
        thread.start()
        try:
            until = time.monotonic() + 3
            while time.monotonic() < until:
                run(data)
        finally:
            stop.set()
            thread.join()
        assert not lost, f"the person's entry was replaced {len(lost)} times"
        print("ok: an entry saved while the script runs is never replaced")

        # Removal takes what is Omafin's and leaves the rest.
        data = os.path.join(work, "c")
        with open(os.path.join(data, targets[0]), "ab") as f:
            f.write(b"\n# mine\n")
        out, err = run(data, "--remove")
        assert out == "removed", out
        assert os.path.exists(os.path.join(data, targets[0])) and targets[0] in err
        for target in targets[1:]:
            assert not os.path.exists(os.path.join(data, target)), f"{target} was left behind"
        # Installing again does not take the kept file over.
        out, err = run(data)
        assert read(os.path.join(data, targets[0])).endswith(b"# mine\n")
        print("ok: removal takes only Omafin's own files")
        print("all launcher checks passed")
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
