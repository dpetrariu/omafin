# Omafin — working agreements

Omafin is a Jellyfin client built as an Omarchy shell plugin, following the structure and interface principles of [Omamail](https://github.com/huacnlee/omamail) and Omamich, and the layout and flow of [Fladder](https://github.com/DonutWare/Fladder). Read `README.md` for what it does and `docs/ARCHITECTURE.md` for how the pieces fit before changing anything.

## Shape of the code

- `src/` — Rust backend, `omafin serve`, JSON-RPC 2.0 over stdin/stdout (one JSON object per line). `methods.rs` is the only method table; `library.rs` library calls and card shaping; `playback.rs` PlaybackInfo, reports and mpv; `media.rs` the token-guarded 127.0.0.1 media proxy; `downloads.rs` the download queue, resume, metadata and trash; `jellyfin/` the HTTP client and the device profile.
- `ui/` — QML loaded by the Omarchy shell (Quickshell). `Service.qml` lives as long as the shell and owns the backend and shared state; `Panel.qml` is what the shell loads for the window: it holds `App.qml` and has only `open`, `close` and `navigate`, because the shell lets any program call a function of that item by name (so nothing that marks, plays or changes anything may ever be a function there); `App.qml` is the window and owns navigation, key context, the player and every action; `views/` draw and report; `components/` are reusable; `lib/*.js` and `keys/Keymap.js` hold testable logic.
- `tests/` — `mock_jellyfin.py` (in-memory Jellyfin, `--seed` for a small library, `--media` for a real test video, `--big` for 300 films; `/_downloads` throttles a download, drops it partway or changes the file), `backend_e2e.py`, `downloads_e2e.py`, `ui_e2e.py` (the real window off-screen), `fetch_e2e.py`, `ui_logic.js`, `fakebin/mpv` (a stand-in mpv), and `tests/ui/shell.qml`, a stand-in shell for the UI tests.

## Rules that protect people's libraries

- **Never send a write to a real Jellyfin server while developing or testing.** Writes include watched and favourite marks, `UserData`, and every `/Sessions/Playing*` report — a report moves someone's resume point and can mark a film watched. Read-only `GET`s, searches and `POST /Items/{id}/PlaybackInfo` (it only negotiates) against a real server are fine for checking API shapes; fetching a transcode's playlist starts work on the server, so keep that to the mock too. Every change is tested against `tests/mock_jellyfin.py`.
- **Never play anything from a window or backend connected to a real server** in a test: the window reports playback as soon as it starts. Drive a real-server window only with `omarchy-shell shell call dpetrariu.omafin navigate <id>`, which refuses play, marks and anything else that changes state.
- **Do not screenshot or drive the person's desktop while they are using it.** Prefer `tests/ui_e2e.py`, which renders off-screen.
- The session token never reaches QML, a URL QML sees, a playlist, or mpv's command line: the proxy adds the header and strips `ApiKey` from what the server hands back (`playback::strip_token`, `media::clean_playlist`). Keep the tests that assert this.
- Test processes get their own `OMAFIN_HOME` (config, data, cache, downloads in `$OMAFIN_HOME/videos`, and no keyring) and their own `XDG_DATA_HOME` (the desktop trash). Never run `omafin serve` against the real config in a test, and never let a test remove a download without a sandboxed `XDG_DATA_HOME`.
- Downloads never write to, replace or remove a file they did not make, and nothing is read without a limit. A download's name is reserved on disk when it is queued (a film's folder with `create_dir`, an episode's `.part` exclusively), under the same lock that adds the entry. The `.part` is known by its inode, noted in the entry: it is opened without following links and written, truncated or removed only if it is that file (`open_part`, `remove_part`); one left by an earlier version, or on a drive renumbered since a restart, is adopted and resumed. A finished file moves into place with a rename that cannot replace (`rename_noreplace` and its fallbacks). The transfer stops when the body outgrows the announced size, when free space falls under `SPACE_FLOOR`, and after three start-overs; pictures and subtitles have a size, a time and a total budget. Every response body goes through `jellyfin::read_body`. `tests/downloads_e2e.py` has a case for each; keep them when touching this code.
- Downloads never delete a person's files: removing one moves it to the desktop trash (refusing rather than copying across drives), cancelling removes only the `.part` file Omafin wrote, and a missing file counts as gone only when `try_exists() == Ok(false)` (an unmounted drive is not "deleted"). Jellyfin sends no ETag and ignores If-Range, so a resume checks size and Last-Modified itself; keep the tests in `downloads_e2e.py` that cover dropped connections, restarts and changed files.
- Keys that change the library never auto-repeat (`changes: true` in `Keymap.js`). Marks offer Undo; undoing "watched" restores the resume position.

## Development loop

```bash
make test                       # everything: Rust, backend end-to-end, UI end-to-end, release download, UI logic
make install                    # rebuild bin/omafin (the plugin runs this binary)
./install.sh --build            # first time (and to update): build, link into Omarchy, enable, restart the shell
omarchy restart shell           # the shell caches QML; restart after UI edits
OMAFIN_UI_SHOTS=/tmp/shots python3 tests/ui_e2e.py target/debug/omafin   # keep screenshots
```

Rust comes from mise: prefix cargo with `mise exec rust@latest cmake@latest --` (or pass `CARGO=` to make). The tests need `ffmpeg` to make their one-minute test video.

- **Look at the screenshots** the UI test leaves in `$OMAFIN_UI_SHOTS`; passing assertions do not prove a view looks right. The off-screen platform does not draw video frames, so the player shows black there; check real playback by hand.
- After a UI run, read the harness log (`/tmp/omafin-ui-*/qs.log`) and fix anything mentioning `omafin` — `ui_e2e.py` fails on TypeError, ReferenceError, "Unable to assign", "Cannot assign" and binding loops.
- Icons in round buttons are centred by a measured table in `ui/lib/Icons.js`; after adding an icon (or if the desktop font changes) run `python3 tools/icon_optics.py` to measure it.
- `qmllint -I /usr/lib/qt6/qml <file>` catches syntax errors before a slow UI run; unresolved `qs.*` imports are expected noise.
- The test hook `js` wraps its argument in `return (…)`: chain statements with commas, not semicolons.

## QML pitfalls met here

- `data` is every Item's default property: a view property named `data` swallows its children. HomeView's is `home`.
- A child binding `theme: theme` binds to itself; App's Theme has id `appTheme`.
- A `signal xChanged` clashes with property `x`'s change signal; two functions with one name do too.
- Name clashes with `QtQuick.Controls`: import it as `QQC`; our popup is `PopupMenu`, our modal is `Sheet`. Inline components avoid `Label`.
- A binding that can yield `undefined` for a bool leaves the property at its default: compare with `=== true`.
- An imperative assignment breaks a binding for good (BrowsePage's row cursor once stuck on row 0 that way); use an explicit "moved" flag instead of a binding you later assign.
- Read a binding into a local before acting on it: `seekTo(segment.end)` changes `segment` before the next line runs.
- Callbacks from `service.call` can arrive after a view is destroyed: every one starts with `if (!root) return`. Deferred work uses a child `Timer`, not `Qt.callLater(fn)`.
- Objects from a `.pragma library` file live in another JS context; compare them in Node tests as JSON.

## Design principles

- All colours and sizes come from the Omarchy theme through `components/Theme.qml`; secondary text mixes foreground toward background. Never convey state by colour alone (watched is a check, the cursor is a thick ring, the active tab has a bar).
- One key table (`keys/Keymap.js`) drives shortcuts, the status-bar hints and the `?` sheet. Text-entry contexts bind no bare letters.
- One grid for every list, one row of actions on every page, the same menu on every card (Fladder's three strongest ideas).
- Actions that open another surface end in `...`. Labels say their real scope ("Resume S1 · E3", "Remove from Continue watching").
- Untrusted text (server data) renders as `Text.PlainText`. Ids are validated before reaching a URL.

## Releases and the backend binary

- The plugin runs `bin/omafin` only if it can account for it, and finds out **without running it**. `backend.sha256` holds two committed checksums per build: the release archive's and the binary's inside it. On start, and again before the backend is restarted after it stopped, `Service.qml` runs `scripts/fetch-backend.sh --check`, which compares `bin/omafin` with the binary's checksum and answers twice, with a line and a status that must agree: `omafin-backend: pinned <version>` and `0` (the pinned build), `omafin-backend: built-here` and `10` (a build made on this computer), `omafin-backend: absent` and `1` (missing or anything else: never executed; `scripts/fetch-backend.sh` downloads `omafin-<version>-linux-<arch>.tar.gz` from the `v<version>` release in its place). Anything else is a failure to find out and is treated as one: the script leaves only through `finish`, and a step that fails on the way (an unreadable file, a tool that stops) ends it with `70`, never with a status that reads as a yes. **The answer does not start the backend.** `Service.qml` and `Backend.qml` always start it through `scripts/fetch-backend.sh --run`, which makes the same comparison and `exec`s `bin/omafin` only when it holds (`97` otherwise), so a misread answer cannot run an unchecked file. The download is bounded first: at most 64 MiB (`OMAFIN_FETCH_MAX_BYTES`, enforced with curl's `--max-filesize` and a `ulimit -f` that also covers the `gh` fallback) and 300 seconds in total (`OMAFIN_FETCH_MAX_SECONDS`), and `Service.qml` stops a fetch still running 15 seconds past that. Then the archive must match its committed checksum and the binary in it the binary's (never the release's own `SHA256SUMS`, which whoever could replace the archive could replace too). The script never runs the backend. A version with no lines there is not downloaded.
- A build made here is recognised by `bin/.built-here`, which `make install` writes with the checksum of what it built; a backend that still matches it is asked for its version and never overwritten by the plugin (a `target/` folder means nothing any more). `OMAFIN_BIN` names a backend to run as it is, but only under the tests' shell (`tests/ui/shell.qml` hands it to the service as `developmentExecutable`); the installed plugin reads no environment variable that changes which backend runs. After changing Rust code, **`make install`**, not a bare `cargo build` plus copy, or the plugin will replace your binary with the release.
- `install.sh` installs packages (with `sudo`) only for `--build`. Without it, it installs the pinned prebuilt backend or stops; in a checkout whose backend was built there (the note still matches the binary) it rebuilds with the tools already present, or stops and says to pass `--build`. An update is all or nothing: the commit is fetched, its own `backend.sha256` read from it, and the backend downloaded into a temporary folder and compared with that pin by `install.sh` itself, all before the working tree moves; anything that fails later puts the previous commit back (or removes the folder a first install made). `tests/install_e2e.py` covers updates that fail before the code moves (an unpinned commit, a missing commit, a missing download); a failure after the checkout is rolled back by the same trap but has no test of its own. `OMAFIN_DIR` naming some other git repository is refused: only a checkout whose `manifest.json` carries this plugin's id is ever moved. The README's install lines fetch `install.sh` from an exact commit, check its SHA-256 and pass that commit as `OMAFIN_COMMIT`; `scripts/install-lines.sh` writes them and `tests/install_e2e.py` checks they match the commit they name.
- Launcher files in the person's data folder (`omafin.desktop` and the icon), written by the installer and on every shell start, go through `scripts/install-launcher.sh`, which replaces or removes a file only if Omafin wrote it and it is unchanged, judged on the file itself after it was taken out of its place with one rename (so an edit saved between the look and the write is never lost; a file that turns out not to be ours goes straight back), puts the new file only into a free name, and stages through folders it made itself (`mktemp -d`), never through a fixed name: its checksum is in `~/.local/share/omafin/launcher.sha256`, or it equals a version listed in `setup/shipped.sha256`. **When `setup/omafin.desktop` or `setup/omafin-app.svg` changes, add the new checksum to `setup/shipped.sha256`** (`tests/launcher_e2e.py` fails otherwise) and never remove a line.
- Cut a release with `scripts/release.sh X.Y.Z` from a clean, pushed `main`. It commits the version bump and pushes it as the tag `build-vX.Y.Z` only; `.github/workflows/release.yml` builds from that tag and attaches the archives to a **draft** release `vX.Y.Z`. The script then checks the archives, commits their checksums and the binaries' to `backend.sha256`, tags **that** commit `vX.Y.Z` (so the release tag holds the checksums of its own backends), writes the install lines naming that commit into `README.md` in a third commit, pushes the tag, publishes the draft, and pushes `main` last. `main` never names a version whose backend is not pinned (`scripts/release.sh --pin X.Y.Z` finishes an interrupted run). The workflow refuses a tag that disagrees with `Cargo.toml` or `manifest.json`, runs the unit tests, builds on `ubuntu-22.04` and `ubuntu-22.04-arm` (old glibc so the binaries run on any current Arch, and without a build cache); it never replaces a release that already exists, draft or published, so a fix ships as a new version. `ci.yml` runs on every push. Workflow actions are pinned to commit SHAs.

## How a feature is added

1. Backend method in `src/` with input validation, registered in `methods.rs`; unit tests for pure logic.
2. Mock support in `tests/mock_jellyfin.py` that mirrors Jellyfin's real behaviour (check the real shape with a read-only call first).
3. A check in `backend_e2e.py`, including refusals of bad input.
4. The UI, then a scenario in `ui_e2e.py` that drives it through `testHooks` and asserts on the mock's `/_state`.
5. `make test`, read the screenshots and the harness log, update `README.md`, commit with a message that says what changed and why.

For a wider change, get a fresh-eyes review from a separate agent focused on token leaks, unintended writes to the server and QML runtime errors.
