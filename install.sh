#!/usr/bin/env bash
# Install or update Omafin, the Jellyfin client for the Omarchy shell.
#
# README.md gives the lines to run: they download this file from one exact
# commit, compare it with its checksum, and only then run it with that commit in
# OMAFIN_COMMIT. From a checkout: ./install.sh
#
# It installs the commit (the newest release's when none is named) with the
# backend built for it, links the plugin into Omarchy, enables it and restarts
# the shell. Running it again updates.
#
# The backend is the prebuilt one, accepted only if it matches the checksums
# the commit itself carries in backend.sha256; this script compares them, it
# does not leave that to the commit's own code. The commit and its backend are
# both fetched and checked before anything installed is touched, so an update
# that cannot finish (no release, no checksums, a failed download) leaves the
# installed plugin exactly as it was.
#
# Nothing is compiled unless you ask with --build, or run this in a checkout
# whose backend you built there (with --build or make install); and only
# --build ever installs packages.
#
# Options: --no-restart  leave the shell running (restart it yourself later)
#          --build       compile the backend here; installs a C compiler and Rust
#                        if they are missing, which asks for your password
#          --prebuilt    download the backend even in a checkout you build in
# Environment: OMAFIN_DIR  where the code lives (default ~/.local/share/omafin-plugin)
#              OMAFIN_COMMIT install this commit (full 40-character SHA) instead of the newest release
set -euo pipefail

repo="https://github.com/dpetrariu/omafin.git"
dir="${OMAFIN_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/omafin-plugin}"
restart=true
commit="${OMAFIN_COMMIT:-}"
release=""
mode=auto

for arg in "$@"; do
  case "$arg" in
    --no-restart) restart=false ;;
    --build) mode=build ;;
    --prebuilt) mode=prebuilt ;;
    -h|--help) sed -n '2,28p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null || true; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

command -v omarchy >/dev/null || fail "Omafin is an Omarchy shell plugin; Omarchy 4 is required."
command -v omarchy-shell >/dev/null || fail "This Omarchy has no shell plugins yet; update Omarchy (omarchy update) and run this again."

# Run from inside a checkout: use it instead of cloning. Not when a commit was
# named: then that commit is installed, wherever this file happens to lie.
here=""
in_checkout=false
if [[ -z "$commit" && -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -f "$here/manifest.json" ]] && grep -q '"id": "dpetrariu.omafin"' "$here/manifest.json"; then
    dir="$here"
    in_checkout=true
  fi
fi
# The folder itself, by its full path: not a link to it, and not a path that
# depends on where this was started from.
dir="$(realpath -m -- "$dir")"

# A C compiler (SQLite is built in), make, and Rust. They are installed, with
# sudo, only for --build ("install"); a build nobody asked for in this run
# uses what is there or stops.
ensure_build_tools() {  # ensure_build_tools install|present
  local may_install="$1" missing=()
  command -v make >/dev/null || missing+=(make)
  command -v cc >/dev/null || missing+=(base-devel)
  if (( ${#missing[@]} )); then
    [[ "$may_install" == install ]] || fail "Building the backend needs ${missing[*]}. Run this again with --build to install it, or with --prebuilt to use the released backend."
    say "Installing build tools: ${missing[*]} (asks for your password)"
    sudo pacman -S --needed --noconfirm "${missing[@]}"
  fi
  if command -v cargo >/dev/null; then
    cargo=(cargo)
  elif command -v mise >/dev/null && { [[ "$may_install" == install ]] || MISE_EXEC_AUTO_INSTALL=false mise exec rust@latest -- cargo --version >/dev/null 2>&1; }; then
    if [[ "$may_install" == install ]]; then
      say "Installing Rust with mise"
      mise install rust@latest >/dev/null 2>&1
    fi
    cargo=(mise exec rust@latest -- cargo)
  else
    [[ "$may_install" == install ]] || fail "Building the backend needs Rust. Run this again with --build to install it, or with --prebuilt to use the released backend."
    say "Installing Rust (asks for your password)"
    sudo pacman -S --needed --noconfirm rust
    cargo=(cargo)
  fi
}

build_backend() {  # build_backend install|present [FOLDER]
  built=true
  ensure_build_tools "$1"
  say "Building the backend (a few minutes)"
  # cargo's folder is target/ in the folder built in, as the Makefile expects.
  env -u CARGO_TARGET_DIR -u CARGO_BUILD_TARGET_DIR make -C "${2:-$dir}" --no-print-directory install CARGO="${cargo[*]}" >/dev/null 9<&-
}

command -v git >/dev/null || fail "git is required (sudo pacman -S git)."
# git works in the folders named here, whatever repository the environment
# this was started from points it at (GIT_DIR and its like).
unset $(git rev-parse --local-env-vars)

# One install at a time in a folder: a second run would undo, or remove, what
# the first is in the middle of. The lock is held on the folder above (no file
# is made for it) and goes when this script ends. The build does not get it:
# a compiler cache that stays running would hold it long after.
mkdir -p "$(dirname "$dir")"
exec 9<"$(dirname "$dir")"
command -v flock >/dev/null || fail "flock is required (sudo pacman -S util-linux)."
flock -n 9 || fail "Could not take the install lock on $(dirname "$dir"): another install there is probably still running; wait for it to end."

# The newest release tag (vX.Y.Z) and the commit it points to, from the remote.
newest_release() {
  git ls-remote --tags "$repo" 'refs/tags/v*' | awk '
    { ref = $2; sub("refs/tags/", "", ref); peeled = sub(/\^\{\}$/, "", ref)
      if (ref !~ /^v[0-9]+\.[0-9]+\.[0-9]+$/) next
      if (peeled || !(ref in sha)) sha[ref] = $1 }
    END { for (ref in sha) print ref, sha[ref] }' | sort -V | tail -n 1
}

# The checksum of FILE, read whole; nothing if it cannot be.
checksum() {
  local out
  [[ -f "$1" ]] || return 1
  out="$(sha256sum < "$1" 2>/dev/null)" || return 1
  out="${out%% *}"
  [[ "$out" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$out"
}

# An install or update never changes an installed plugin in place. The whole
# new plugin (the commit's files and, in bin/, its backend) is put together in
# a folder of this run beside $dir and checked there; then the two folders
# exchange names in one step, and the old one is removed. Until that step
# nothing of the installed plugin has been touched, so there is nothing to put
# back, whatever stops this script: leaving it only clears its own folders.
stage=""        # a folder of this run for downloads
new=""          # the plugin being put together; after the exchange, the old one
changing=false  # an install or update of $dir has begun
replacing=false # ...of a plugin that is installed
swapped=false   # ...and the new plugin has $dir's name
linked=false    # ...and Omarchy knows it
built=false
undo() {
  local status=$?
  # Whatever arrives now waits: clearing up is not left half done.
  trap '' HUP INT TERM
  [[ -z "$stage" ]] || rm -rf "$stage" || true
  [[ -z "$new" ]] || rm -rf "$new" || true
  if $swapped && ! $linked && ((status > 128)); then
    echo "Stopped. The new version is in place at $dir; to finish adding it to Omarchy, run $dir/scripts/link-plugin.sh." >&2 || true
  elif $changing && ! $swapped; then
    if ! $replacing; then
      echo "Nothing was installed$($built && echo "; build tools that were installed stay" || true)." >&2 || true
    elif $built; then
      echo "The plugin is as it was before; build tools that were installed stay." >&2 || true
    else
      echo "Nothing was changed: the plugin is as it was before." >&2 || true
    fi
  fi
  exit "$status"
}
trap undo EXIT
# A signal is acted on once the command that is running has ended (bash holds
# a trapped signal until then), so nothing this script started is still at
# work when undo clears up. The first one heard closes the door behind it.
hear_signals() {
  trap 'trap "" HUP INT TERM; exit 129' HUP
  trap 'trap "" HUP INT TERM; exit 130' INT
  trap 'trap "" HUP INT TERM; exit 143' TERM
}
hear_signals

# Whether FOLDER holds exactly the files of the commit it has checked out and
# nothing else, bin/ and target/ aside. Asked of git in a way the person's own
# settings do not bend: every file that is not the commit's is listed, those
# an ignore rule of theirs covers included, and no file is passed over because
# git was told not to look at it. git's own word for a checkout is not enough:
# it can leave a file unwritten, or one it should have removed, and exit 0.
unchanged() {
  local out
  out="$(git -C "$1" ls-files -v 2>/dev/null)" || return 1
  ! grep -q '^[a-zS]' <<<"$out" || return 1
  out="$(git -C "$1" -c core.excludesFile=/dev/null status --porcelain --untracked-files=all --ignored 2>/dev/null)" || return 1
  out="$(grep -v -e '^!! bin/' -e '^!! target/' <<<"$out" || true)"
  [[ -z "$out" ]]
}

# Whether FOLDER is a copy an installer left and nobody worked in, which is
# the only kind of folder that is ever replaced (it is removed whole, .git,
# bin/ and target/ with it). Besides its files being the commit's: every
# commit it names (HEAD, and a branch or tag if there is one) is one the
# installer fetched on its own, which git records in .git/shallow; a commit
# made here, on top of one of those or in its place, is not among them. And
# no other working tree hangs off it.
installed_copy() {
  local tips tip fetched
  [[ -d "$1/.git" && ! -L "$1/.git" && ! -e "$1/.git/worktrees" ]] || return 1
  fetched="$(cat "$1/.git/shallow" 2>/dev/null)" && [[ -n "$fetched" ]] || return 1
  tips="$(git -C "$1" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null && git -C "$1" for-each-ref --format='%(objectname)' 2>/dev/null)" || return 1
  while read -r tip; do
    [[ -n "$tip" ]] || continue
    tip="$(git -C "$1" rev-parse --verify --quiet "$tip^{commit}" 2>/dev/null)" || return 1
    grep -qxF -e "$tip" <<<"$fetched" || return 1
  done <<<"$tips"
  unchanged "$1"
}

# An install runs one exact commit, checked out detached: the newest release's,
# or OMAFIN_COMMIT's. Never whatever main holds at the moment, which can move
# after a release was reviewed.
if ! $in_checkout; then
  if [[ -z "$commit" ]]; then
    read -r release commit < <(newest_release) || true
    [[ -n "$commit" ]] || fail "No Omafin release found in $repo."
  fi
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail "OMAFIN_COMMIT must be a full 40-character commit SHA."
  beside="$(dirname "$dir")"
  # A run that was killed can have left its folder behind. Nothing says for
  # certain that a folder of that name is one, so none is removed here: it is
  # only pointed out.
  for left in "$beside"/.omafin-install.*; do
    if [[ -e "$left" || -L "$left" ]]; then
      echo "Note: $left looks like the leftover of an install that was stopped; it is not used and can be removed." >&2
    fi
  done
  if [[ -d "$dir/.git" ]]; then
    # Only an installed copy of Omafin is replaced: some other repository that
    # OMAFIN_DIR happens to name, or a checkout somebody works in, is left alone.
    git -C "$dir" show HEAD:manifest.json 2>/dev/null | grep -q '^ *"id": *"dpetrariu\.omafin",\{0,1\} *$' \
      || fail "$dir is a git repository but not a Omafin checkout; move it away or set OMAFIN_DIR."
    installed_copy "$dir" \
      || fail "$dir is not as this installer leaves a folder: it may hold files or commits of your own (see: git -C $dir status --ignored), or come from a much older installer. An update replaces the folder as a whole, so this one is left alone. To update, move the folder away (your settings and library are not in it) and run this again."
    say "Updating $dir to ${release:-$commit}"
    replacing=true
  elif [[ -e "$dir" || -L "$dir" ]]; then
    fail "$dir exists but is not a Omafin checkout; move it away or set OMAFIN_DIR."
  else
    say "Downloading Omafin ${release:-$commit}"
  fi
  changing=true
  new="$(mktemp -d "$beside/.omafin-install.XXXXXXXX")"
  chmod "$(printf '%o' $((0777 & ~$(umask))))" "$new"   # as mkdir would have made it
  git init --quiet "$new"
  # The files as the commit has them, byte for byte, whatever line endings
  # the person's git is set to write.
  git -C "$new" config core.autocrlf false
  git -C "$new" remote add origin "$repo"
  # The URL is written out (it is $repo) so the code's source is visible to a
  # reader, and to the marketplace's check, on the line that fetches it.
  git -c gc.auto=0 -c maintenance.auto=false -C "$new" fetch --quiet --depth 1 https://github.com/dpetrariu/omafin.git "$commit" \
    || fail "Could not fetch $commit from $repo."
  [[ "$(git -C "$new" rev-parse --verify --quiet "$commit^{commit}" || true)" == "$commit" ]] \
    || fail "$repo did not send commit $commit."
  git -C "$new" checkout --quiet --detach "$commit"
  [[ "$(git -C "$new" rev-parse --verify --quiet HEAD || true)" == "$commit" ]] && unchanged "$new" \
    || fail "Not every file of commit $commit could be written."

  if [[ "$mode" != build ]]; then
    # The backend the commit pins for its own version, downloaded by the
    # commit's own script into the new folder and compared here with the pin.
    case "$(uname -m)" in
      x86_64|amd64) arch=x86_64 ;;
      aarch64|arm64) arch=aarch64 ;;
      *) fail "No prebuilt backend for $(uname -m). To compile it on this computer instead, run this again with --build." ;;
    esac
    version="$(git -C "$new" show "$commit:manifest.json" | sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' | head -1)"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Commit $commit has no valid version in manifest.json."
    pins="$(git -C "$new" show "$commit:backend.sha256" 2>/dev/null || true)"
    pin="$(awk -v name="omafin-$version-linux-$arch" '$1 !~ /^#/ && $2 == name { print $1; exit }' <<<"$pins")"
    archive_pin="$(awk -v name="omafin-$version-linux-$arch.tar.gz" '$1 !~ /^#/ && $2 == name { print $1; exit }' <<<"$pins")"
    [[ "$pin" =~ ^[0-9a-f]{64}$ && "$archive_pin" =~ ^[0-9a-f]{64}$ ]] \
      || fail "Commit $commit has no checksum for the omafin $version backend, so there is no prebuilt backend to install for it. To compile it on this computer instead, run this again with --build."

    say "Installing the backend"
    mkdir "$new/bin"
    # A backend already installed is offered to the script as a copy; it keeps
    # it if it is the pinned one (compared, not run) and downloads otherwise.
    if [[ -f "$dir/bin/omafin" && ! -L "$dir/bin/omafin" ]]; then
      cp -p "$dir/bin/omafin" "$new/bin/omafin" || rm -f "$new/bin/omafin"
    fi
    bash "$new/scripts/fetch-backend.sh" >/dev/null \
      || fail "No prebuilt backend could be installed (see above). To compile it on this computer instead, run this again with --build."
    [[ -f "$new/bin/omafin" && ! -L "$new/bin/omafin" && "$(checksum "$new/bin/omafin" || true)" == "$pin" ]] \
      || fail "The downloaded backend does not match the checksum commit $commit carries for it."
    expect="0 omafin-backend: pinned $version"
  else
    # Built in the new folder, from the files just checked out and from
    # nothing an earlier build left: there is no target/ here yet, so the
    # backend is this commit's and no other's. What the build leaves in
    # target/ is not needed again and goes.
    build_backend install "$new"
    pin="$(checksum "$new/bin/omafin")" || fail "The build did not leave a backend."
    [[ ! -L "$new/bin/omafin" && "$(head -c 64 "$new/bin/.built-here" 2>/dev/null || true)" == "$pin" ]] \
      || fail "The build did not leave a backend and its note."
    rm -rf "$new/target"
    expect="10 omafin-backend: built-here"
  fi
  # The new plugin as a whole: its files are still the commit's, and its own
  # start-up check accepts the backend in it.
  unchanged "$new" || fail "The files of commit $commit did not stay as they were checked out."
  status=0
  answer="$(bash "$new/scripts/fetch-backend.sh" --check 2>/dev/null)" || status=$?
  [[ "$status $answer" == "$expect" ]] || fail "The new plugin's own check does not accept its backend ($status ${answer:-no answer})."

  # What was written is on the disk before it takes the installed plugin's place.
  sync -f "$new" 2>/dev/null || sync
  # The exchange. Signals are ignored for its length (a moment), so that it
  # is known afterwards whether it happened.
  trap '' HUP INT TERM
  if $replacing; then
    # Looked at once more, now: nothing of the person's own goes with the old folder.
    installed_copy "$dir" || fail "$dir was changed while this ran (see: git -C $dir status); it is left as it is."
    # One step, or nothing: there is no moment at which $dir is missing or
    # half of each.
    mv --exchange -T "$new" "$dir" \
      || fail "The new and the old folder could not exchange names (that needs coreutils 9.5 and a filesystem that can do it in one step). To update anyway, move $dir away and run this again."
  else
    [[ ! -e "$dir" && ! -L "$dir" ]] || fail "$dir appeared while this ran; it is left as it is."
    mv -T "$new" "$dir"
    new=""
  fi
  swapped=true
  cd "$dir"   # not left standing in the old folder, which goes now
  hear_signals
  # The old plugin, which nothing uses any more.
  if [[ -n "$new" ]]; then
    rm -rf "$new" || echo "The old plugin could not be removed; it is at $new." >&2
    new=""
  fi
else
  # Run from a checkout: the code stays as it is. A backend built there (make
  # install notes its checksum beside it, and it still matches) is built
  # again, with the tools already on this computer. Everything else gets the
  # release built for its version, checked against backend.sha256. If that
  # fails the install stops here.
  if [[ "$mode" == auto ]]; then
    # A build made here only when the check says so twice, line and status.
    status=0
    answer="$(bash "$dir/scripts/fetch-backend.sh" --check 2>/dev/null)" || status=$?
    mode=$([[ "$status" == 10 && "$answer" == "omafin-backend: built-here" ]] && echo rebuild || echo prebuilt)
  fi
  case "$mode" in
    prebuilt)
      say "Installing the backend"
      "$dir/scripts/fetch-backend.sh" || fail "No prebuilt backend could be installed (see above). To compile it on this computer instead, run this again with --build."
      ;;
    rebuild) build_backend present ;;
    build) build_backend install ;;
  esac
fi

# What follows starts programs that stay (the shell): the lock is not theirs.
exec 9<&-
say "Linking the plugin into Omarchy"
"$dir/scripts/link-plugin.sh" \
  || fail "The code and backend in $dir are installed, but adding the plugin to Omarchy failed (see above). Once that is sorted out, run $dir/scripts/link-plugin.sh."

linked=true

if $restart; then
  say "Restarting the Omarchy shell"
  omarchy restart shell >/dev/null 2>&1 || true
fi

cat <<EOF

Omafin is installed. Click the film icon in the bar, then enter your Jellyfin
address and sign in (Quick Connect or your user name and password).
$($restart || echo "Restart the shell first: omarchy restart shell")
To update, run the install lines of the newest README. Remove with:
  $dir/scripts/uninstall.sh
EOF
