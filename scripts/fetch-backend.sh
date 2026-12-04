#!/usr/bin/env bash
# Make bin/omafin the prebuilt backend that matches this plugin's version.
#
#   scripts/fetch-backend.sh [VERSION]          install it, downloading if needed
#   scripts/fetch-backend.sh --check [VERSION]  only say whether it is installed
#
# backend.sha256, committed in this repository, names two checksums for each
# build: the release archive's and the binary's inside it. Neither comes from
# the release itself: whoever could replace a release's files could replace its
# SHA256SUMS too, but not this repository's history.
#
# A backend already in bin/ is compared with the binary's checksum, without
# running it. Only one that matches is used; anything else (an older version, a
# file from somewhere else) is replaced by a fresh download and never executed.
#
# The one other backend the plugin accepts is a build made on this computer:
# `make install` (and so `install.sh --build`) notes the checksum of what it
# built in bin/.built-here, and a backend that still matches that note is the
# person's own build. Installing the prebuilt backend removes the note.
#
# --check only reports, and runs nothing: 0 the pinned backend is installed,
# 2 a build made here is, 1 neither.
#
# The download is bounded before anything is checked: it may not grow past
# OMAFIN_FETCH_MAX_BYTES (64 MiB; a release archive is about 5 MB) and the
# whole of it, retries and the GitHub CLI fallback included, may not take longer
# than OMAFIN_FETCH_MAX_SECONDS (300). A response that is too large or never
# ends is dropped there, not left to fill the temporary folder. The archive
# must then match its checksum and the binary in it the binary's. This script
# never runs the backend.
# Exit codes: 3 unsupported machine, 4 download failed (too large and too slow
# included), 5 checksum mismatch or no checksum, 6 no valid version.
set -euo pipefail

check_only=false
if [[ "${1:-}" == --check ]]; then
  check_only=true
  shift
fi

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version="${1:-$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$dir/manifest.json" | head -1)}"
repo="${OMAFIN_GITHUB:-dpetrariu/omafin}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "No valid version in manifest.json" >&2; exit 6; }

sum() { sha256sum < "$1" | cut -d' ' -f1; }

# A build made here: bin/omafin is still what `make install` put there.
built="$dir/bin/.built-here"
if $check_only && [[ -f "$dir/bin/omafin" && -f "$built" ]]; then
  noted="$(head -c 64 "$built")"
  [[ "$noted" =~ ^[0-9a-f]{64}$ && "$(sum "$dir/bin/omafin")" == "$noted" ]] && exit 2
fi

case "$(uname -m)" in
  x86_64|amd64) arch=x86_64 ;;
  aarch64|arm64) arch=aarch64 ;;
  *) echo "No prebuilt backend for $(uname -m); build it with ./install.sh --build" >&2; exit 3 ;;
esac

binary="omafin-$version-linux-$arch"
asset="$binary.tar.gz"
[[ -f "$dir/backend.sha256" ]] || { echo "backend.sha256 is missing from $dir; build the backend with ./install.sh --build" >&2; exit 5; }
pinned() {
  awk -v name="$1" '$1 !~ /^#/ && $2 == name { print $1 }' "$dir/backend.sha256" 2>/dev/null | head -1
}
expected="$(pinned "$asset")"
expected_binary="$(pinned "$binary")"
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || ! "$expected_binary" =~ ^[0-9a-f]{64}$ ]]; then
  echo "backend.sha256 has no checksum for $asset; build it with ./install.sh --build" >&2
  exit 5
fi

# Is this file the pinned binary? Read, never run.
is_pinned() {
  [[ -f "$1" ]] && [[ "$(sum "$1")" == "$expected_binary" ]]
}
if is_pinned "$dir/bin/omafin"; then
  $check_only || rm -f "$built"
  $check_only || echo "The omafin $version backend ($arch) is already installed"
  exit 0
fi
$check_only && exit 1

# OMAFIN_RELEASES_URL points at a mirror (or a test server) laid out like
# GitHub's: <url>/v<version>/<asset>.
base="${OMAFIN_RELEASES_URL:-https://github.com/$repo/releases/download}/v$version"
max_bytes="${OMAFIN_FETCH_MAX_BYTES:-67108864}"
max_seconds="${OMAFIN_FETCH_MAX_SECONDS:-300}"
[[ "$max_bytes" =~ ^[1-9][0-9]*$ && "$max_seconds" =~ ^[1-9][0-9]*$ ]] || { echo "OMAFIN_FETCH_MAX_BYTES and OMAFIN_FETCH_MAX_SECONDS must be whole numbers" >&2; exit 4; }

tmp="$(mktemp -d)"
child=""
trap 'rm -rf "$tmp"' EXIT
# The plugin's watchdog stops this script with SIGTERM: take the download down too.
trap '[[ -n "$child" ]] && kill "$child" 2>/dev/null; exit 4' TERM INT

# Run one download step inside what is left of the deadline and under a hard
# file-size limit, which holds whatever the tool is and whatever the server
# says about the length. Returns 124 when the time ran out.
bounded() {
  local left=$((max_seconds - SECONDS)) status=0
  ((left > 0)) || return 124
  (
    # Ignored, so a tool that reaches the limit gets a write error and exits
    # instead of being killed with a core dump.
    trap '' XFSZ
    ulimit -f $(((max_bytes + 1023) / 1024 + 1))
    exec timeout --kill-after=5 "$left" "$@"
  ) >/dev/null 2>&1 &
  child=$!
  wait "$child" || status=$?
  child=""
  ((status == 137)) && status=124
  return "$status"
}

too_large() {
  [[ -f "$tmp/$asset" ]] && (($(stat -c %s "$tmp/$asset") > max_bytes))
}

give_up() {
  echo "$1" >&2
  exit 4
}

status=0
bounded curl -fsL --retry 2 --connect-timeout 20 --max-filesize "$max_bytes" -o "$tmp/$asset" "$base/$asset" || status=$?
# 63: curl met its size limit. Past the hard limit the write fails instead, and
# the file left behind is larger than allowed.
if ((status == 63)) || too_large; then
  give_up "The download of $asset is larger than $((max_bytes / 1048576)) MiB; refusing it"
elif ((status == 124)); then
  give_up "The download of $asset took longer than $max_seconds seconds; giving up"
elif ((status != 0)); then
  rm -f "$tmp/$asset"
  # A private repository needs a signed-in GitHub CLI.
  status=4
  if [[ -z "${OMAFIN_RELEASES_URL:-}" ]] && command -v gh >/dev/null && bounded gh auth status; then
    status=0
    bounded gh release download "v$version" -R "$repo" -p "$asset" -D "$tmp" --clobber || status=$?
  fi
  if too_large; then
    give_up "The download of $asset is larger than $((max_bytes / 1048576)) MiB; refusing it"
  elif ((status == 124)) || ((SECONDS >= max_seconds)); then
    give_up "The download of $asset took longer than $max_seconds seconds; giving up"
  elif ((status != 0)) || [[ ! -f "$tmp/$asset" ]]; then
    give_up "Could not download $asset from $base"
  fi
fi

if ! printf '%s  %s\n' "$expected" "$asset" | (cd "$tmp" && sha256sum --check --quiet --strict - >/dev/null 2>&1); then
  echo "The download of $asset does not match the checksum in backend.sha256" >&2
  exit 5
fi

mkdir "$tmp/unpacked"
tar -xzf "$tmp/$asset" -C "$tmp/unpacked" --no-same-owner --no-same-permissions omafin
if [[ -L "$tmp/unpacked/omafin" ]] || ! is_pinned "$tmp/unpacked/omafin"; then
  echo "The backend inside $asset does not match the checksum in backend.sha256" >&2
  exit 5
fi
mkdir -p "$dir/bin"
install -m 755 "$tmp/unpacked/omafin" "$dir/bin/.omafin.new"
mv -f "$dir/bin/.omafin.new" "$dir/bin/omafin"
rm -f "$built"
echo "Installed the omafin $version backend ($arch)"
