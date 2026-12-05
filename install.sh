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
if [[ -z "$commit" && -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -f "$here/manifest.json" ]] && grep -q '"id": "dpetrariu.omafin"' "$here/manifest.json"; then
    dir="$here"
  fi
fi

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
    installed_tools=true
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

build_backend() {  # build_backend install|present
  ensure_build_tools "$1"
  say "Building the backend (a few minutes the first time)"
  make -C "$dir" --no-print-directory install CARGO="${cargo[*]}" >/dev/null
}

command -v git >/dev/null || fail "git is required (sudo pacman -S git)."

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

# Until the new commit and its backend are both in place, leaving this script
# puts back what was there: the commit that was checked out, or no folder at
# all if this run made it. A build is made in the new commit's code, so the
# backend that was there (and the note that says it was built here) is kept
# aside first and comes back with the commit: the two are never left from
# different versions.
kept=""
stage=""
into=""
# Each of the two files as it was: put back by one rename, or removed if there
# was none.
restore_backend() {
  local file
  for file in omafin .built-here; do
    if [[ -f "$kept/$file" ]]; then
      cp -p "$kept/$file" "$dir/bin/.$file.back" && mv -fT "$dir/bin/.$file.back" "$dir/bin/$file" || return 1
    else
      rm -f "$dir/bin/$file" || return 1
    fi
  done
}
created=false
moved=false
previous=""
settled=true
installed_tools=false
undo() {
  local status=$?
  [[ -z "$stage" ]] || rm -rf "$stage"
  [[ -z "$into" ]] || rm -rf "$into"
  if ! $settled && ! $created && [[ -n "$kept" ]] && ! restore_backend; then
    rm -rf "$kept"
    echo "Could not put the backend in $dir/bin back as it was; run the installer again." >&2
    exit "$status"
  fi
  [[ -z "$kept" ]] || rm -rf "$kept"
  if ! $settled; then
    if $created; then
      rm -rf "$dir"
    elif $moved; then
      if [[ -z "$previous" ]] || ! git -C "$dir" checkout --quiet --detach "$previous" 2>/dev/null; then
        echo "Could not put $dir back to ${previous:-what it was}; run the installer again." >&2
        exit "$status"
      fi
    fi
    if $installed_tools; then
      echo "The plugin is as it was before; the build tools that were installed stay." >&2
    else
      echo "Nothing was changed: the plugin is as it was before." >&2
    fi
  fi
  exit "$status"
}
trap undo EXIT

# An install runs one exact commit, checked out detached: the newest release's,
# or OMAFIN_COMMIT's. Never whatever main holds at the moment, which can move
# after a release was reviewed.
if [[ "$dir" != "$here" ]]; then
  if [[ -z "$commit" ]]; then
    read -r release commit < <(newest_release) || true
    [[ -n "$commit" ]] || fail "No Omafin release found in $repo."
  fi
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail "OMAFIN_COMMIT must be a full 40-character commit SHA."
  if [[ -d "$dir/.git" ]]; then
    # Only a checkout of Omafin is moved to another commit: some other
    # repository that OMAFIN_DIR happens to name is left alone.
    git -C "$dir" show HEAD:manifest.json 2>/dev/null | grep -q '^ *"id": *"dpetrariu\.omafin",\{0,1\} *$' \
      || fail "$dir is a git repository but not an Omafin checkout; move it away or set OMAFIN_DIR."
    say "Updating $dir to ${release:-$commit}"
    previous="$(git -C "$dir" rev-parse --verify --quiet 'HEAD^{commit}' || true)"
    settled=false
  elif [[ -e "$dir" || -L "$dir" ]]; then
    fail "$dir exists but is not an Omafin checkout; move it away or set OMAFIN_DIR."
  else
    say "Downloading Omafin ${release:-$commit} into $dir"
    created=true
    settled=false
    git init --quiet "$dir"
    git -C "$dir" remote add origin "$repo"
  fi
  # The URL is written out (it is $repo) so the code's source is visible to a
  # reader, and to the marketplace's check, on the line that fetches it.
  git -c gc.auto=0 -c maintenance.auto=false -C "$dir" fetch --quiet --depth 1 https://github.com/dpetrariu/omafin.git "$commit" \
    || fail "Could not fetch $commit from $repo."
  [[ "$(git -C "$dir" rev-parse --verify --quiet "$commit^{commit}" || true)" == "$commit" ]] \
    || fail "$repo did not send commit $commit."

  if [[ "$mode" != build ]]; then
    # The backend, before the working tree changes. What the commit pins for
    # its own version is read from the commit, the backend is downloaded into
    # a folder of this run by the commit's own script, and the result is
    # compared here with the pin.
    case "$(uname -m)" in
      x86_64|amd64) arch=x86_64 ;;
      aarch64|arm64) arch=aarch64 ;;
      *) fail "No prebuilt backend for $(uname -m). To compile it on this computer instead, run this again with --build." ;;
    esac
    version="$(git -C "$dir" show "$commit:manifest.json" | sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' | head -1)"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Commit $commit has no valid version in manifest.json."
    pins="$(git -C "$dir" show "$commit:backend.sha256" 2>/dev/null || true)"
    pin="$(awk -v name="omafin-$version-linux-$arch" '$1 !~ /^#/ && $2 == name { print $1; exit }' <<<"$pins")"
    archive_pin="$(awk -v name="omafin-$version-linux-$arch.tar.gz" '$1 !~ /^#/ && $2 == name { print $1; exit }' <<<"$pins")"
    [[ "$pin" =~ ^[0-9a-f]{64}$ && "$archive_pin" =~ ^[0-9a-f]{64}$ ]] \
      || fail "Commit $commit has no checksum for the omafin $version backend, so there is no prebuilt backend to install for it. To compile it on this computer instead, run this again with --build."

    say "Installing the backend"
    stage="$(mktemp -d)"
    git -C "$dir" archive "$commit" manifest.json backend.sha256 scripts/fetch-backend.sh | tar -x -C "$stage"
    # A backend already installed is offered to the script, which keeps it if
    # it is the pinned one (it is compared, not run) and downloads otherwise.
    if [[ -f "$dir/bin/omafin" && ! -L "$dir/bin/omafin" ]]; then
      mkdir "$stage/bin"
      cp "$dir/bin/omafin" "$stage/bin/omafin"
    fi
    bash "$stage/scripts/fetch-backend.sh" >/dev/null \
      || fail "No prebuilt backend could be installed (see above). To compile it on this computer instead, run this again with --build."
    [[ -f "$stage/bin/omafin" && ! -L "$stage/bin/omafin" && "$(checksum "$stage/bin/omafin" || true)" == "$pin" ]] \
      || fail "The downloaded backend does not match the checksum commit $commit carries for it."
  fi

  moved=true
  git -C "$dir" checkout --quiet --detach "$commit"

  if [[ "$mode" != build ]]; then
    # Through a folder made here, then one rename over the old backend.
    mkdir -p "$dir/bin"
    if [[ "$(checksum "$dir/bin/omafin" || true)" != "$pin" || -L "$dir/bin/omafin" ]]; then
      into="$(mktemp -d "$dir/bin/.new.XXXXXXXX")"
      install -m 755 "$stage/bin/omafin" "$into/omafin"
      # Compared where it will be renamed from: after the rename nothing is
      # left that can fail, so the commit and its backend change together.
      [[ "$(checksum "$into/omafin" || true)" == "$pin" ]] || fail "The backend could not be copied into $dir/bin unchanged."
      mv -fT "$into/omafin" "$dir/bin/omafin"
    fi
    settled=true
    rm -f "$dir/bin/.built-here"
  else
    kept="$(mktemp -d)"
    for file in omafin .built-here; do
      if [[ -f "$dir/bin/$file" && ! -L "$dir/bin/$file" ]]; then
        cp -p "$dir/bin/$file" "$kept/$file" || fail "Could not set the installed backend aside before building."
      fi
    done
    build_backend install
    settled=true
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

say "Linking the plugin into Omarchy"
"$dir/scripts/link-plugin.sh" \
  || fail "The code and backend in $dir are installed, but adding the plugin to Omarchy failed (see above). Once that is sorted out, run $dir/scripts/link-plugin.sh."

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
