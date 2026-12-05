#!/usr/bin/env bash
# Make bin/omafin the prebuilt backend that matches this plugin's version,
# say whether it is, or run it once it is known to be.
#
#   scripts/fetch-backend.sh [VERSION]          install it, downloading if needed
#   scripts/fetch-backend.sh --check [VERSION]  only say whether it is installed
#   scripts/fetch-backend.sh --run ARGS...      check it, then run it with ARGS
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
# --check runs nothing. It answers twice, and both answers must agree: a line
# on standard output and the exit status.
#     omafin-backend: pinned VERSION   0   the pinned backend is installed
#     omafin-backend: built-here       10  a build made here is
#     omafin-backend: absent           1   neither; nothing here may be run
# Anything else is a failure to find out, never a yes: every checksum has to be
# read whole and compared before one of the first two is said, and a step that
# fails on the way (a file that cannot be read, a tool that stops) ends the
# script with 70 or the status listed below and no such line.
#
# --run is how the plugin starts the backend: the same comparison, and only
# when it says pinned or built-here is bin/omafin run, in this process, with
# the arguments given. Otherwise nothing is run and the status is 97.
#
# The download is bounded before anything is checked: it may not grow past
# OMAFIN_FETCH_MAX_BYTES (64 MiB; a release archive is about 5 MB) and the
# whole of it, retries and the GitHub CLI fallback included, may not take longer
# than OMAFIN_FETCH_MAX_SECONDS (300). A response that is too large or never
# ends is dropped there, not left to fill the temporary folder. The archive
# must then match its checksum and the binary in it the binary's. Installing
# never runs the backend.
# Exit codes: 3 unsupported machine, 4 download failed (too large and too slow
# included), 5 checksum mismatch or no checksum, 6 no valid version, 70 a step
# failed unexpectedly, 97 --run found nothing it may run.
set -euo pipefail

# The script ends only through finish. Any other way out (a command that fails
# under set -e, whatever status it had) becomes 70, so that no accident can
# look like one of the answers above.
deliberate=""
tmp=""
stage=""
child=""
finish() {
  deliberate=1
  exit "$1"
}
cleanup() {
  [[ -z "$tmp" ]] || rm -rf "$tmp"
  [[ -z "$stage" ]] || rm -rf "$stage"
  [[ -n "$deliberate" ]] || exit 70
}
trap cleanup EXIT
# The plugin's watchdog stops this script with SIGTERM: take the download down too.
trap '[[ -n "$child" ]] && kill "$child" 2>/dev/null; finish 4' TERM INT

mode=install
case "${1:-}" in
  --check) mode=check; shift ;;
  --run) mode=run; shift ;;
esac

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bin="$dir/bin/omafin"
built="$dir/bin/.built-here"
pins_file="$dir/backend.sha256"
repo="${OMAFIN_GITHUB:-dpetrariu/omafin}"

if [[ "$mode" == run ]]; then
  version=""
else
  version="${1:-}"
fi
if [[ -z "$version" ]]; then
  manifest="$(cat "$dir/manifest.json")" || { echo "manifest.json cannot be read in $dir" >&2; finish 6; }
  version="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' <<<"$manifest" | head -1)"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "No valid version in manifest.json" >&2; finish 6; }

# The checksum of FILE, read whole. Fails, printing nothing, if the file cannot
# be read to its end.
sum() {
  local out
  out="$(sha256sum < "$1" 2>/dev/null)" || return 1
  out="${out%% *}"
  [[ "$out" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$out"
}

# What is compared, and for --run what is then run. --run opens bin/omafin
# once and uses that one open file for both, so the file that is run is the
# file that was compared, whatever happens to the name in between.
subject="$bin"
if [[ "$mode" == run ]] && exec 3<"$bin"; then
  subject=/proc/self/fd/3
fi 2>/dev/null

# An ordinary file, not a link (the open file of --run is past that question).
plain() {
  [[ -f "$1" ]] && { [[ "$1" == /proc/self/fd/3 ]] || [[ ! -L "$1" ]]; }
}

# A build made here: bin/omafin is still what `make install` put there.
built_here() {
  local noted have
  plain "$subject" && [[ -f "$built" && ! -L "$built" ]] || return 1
  noted="$(head -c 64 "$built" 2>/dev/null)" || return 1
  [[ "$noted" =~ ^[0-9a-f]{64}$ ]] || return 1
  have="$(sum "$subject")" || return 1
  [[ "$have" == "$noted" ]]
}

# The checksum backend.sha256 gives NAME, or nothing.
pins=""
pinned() {
  awk -v name="$1" '$1 !~ /^#/ && $2 == name { print $1; exit }' <<<"$pins"
}

# Is FILE the pinned binary? Read, never run.
expected_binary=""
is_pinned() {
  local have
  [[ "$expected_binary" =~ ^[0-9a-f]{64}$ ]] || return 1
  plain "$1" || return 1
  have="$(sum "$1")" || return 1
  [[ "$have" == "$expected_binary" ]]
}

# Run the backend that was just found to be one the plugin accepts.
run_backend() {
  deliberate=1
  exec -a "$bin" "$subject" "$@"
}

if [[ "$mode" != install ]] && built_here; then
  [[ "$mode" == run ]] && run_backend "$@"
  echo "omafin-backend: built-here"
  finish 10
fi

# What may not be run for a reason found below: said, with the reason's status
# for --check and 97 for --run.
refuse() {  # refuse STATUS MESSAGE
  echo "$2" >&2
  [[ "$mode" == run ]] && finish 97
  finish "$1"
}

case "$(uname -m)" in
  x86_64|amd64) arch=x86_64 ;;
  aarch64|arm64) arch=aarch64 ;;
  *) refuse 3 "No prebuilt backend for $(uname -m); build it with ./install.sh --build" ;;
esac

binary="omafin-$version-linux-$arch"
asset="$binary.tar.gz"
[[ -f "$pins_file" ]] || refuse 5 "backend.sha256 is missing from $dir; build the backend with ./install.sh --build"
pins="$(cat "$pins_file" 2>/dev/null)" || refuse 5 "backend.sha256 cannot be read in $dir"
expected="$(pinned "$asset")"
expected_binary="$(pinned "$binary")"
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || ! "$expected_binary" =~ ^[0-9a-f]{64}$ ]]; then
  refuse 5 "backend.sha256 has no checksum for $asset; build it with ./install.sh --build"
fi

if is_pinned "$subject"; then
  [[ "$mode" == run ]] && run_backend "$@"
  if [[ "$mode" == check ]]; then
    echo "omafin-backend: pinned $version"
  else
    rm -f "$built"
    echo "The omafin $version backend ($arch) is already installed"
  fi
  finish 0
fi
if [[ "$mode" == run ]]; then
  echo "bin/omafin is not the backend pinned for $version, nor a build made here; not running it" >&2
  finish 97
fi
if [[ "$mode" == check ]]; then
  echo "omafin-backend: absent"
  finish 1
fi

# OMAFIN_RELEASES_URL points at a mirror (or a test server) laid out like
# GitHub's: <url>/v<version>/<asset>.
base="${OMAFIN_RELEASES_URL:-https://github.com/$repo/releases/download}/v$version"
max_bytes="${OMAFIN_FETCH_MAX_BYTES:-67108864}"
max_seconds="${OMAFIN_FETCH_MAX_SECONDS:-300}"
[[ "$max_bytes" =~ ^[1-9][0-9]*$ && "$max_seconds" =~ ^[1-9][0-9]*$ ]] || { echo "OMAFIN_FETCH_MAX_BYTES and OMAFIN_FETCH_MAX_SECONDS must be whole numbers" >&2; finish 4; }

tmp="$(mktemp -d)"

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
  local size
  [[ -f "$tmp/$asset" ]] || return 1
  size="$(stat -c %s "$tmp/$asset")" || return 0
  ((size > max_bytes))
}

give_up() {
  echo "$1" >&2
  finish 4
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

have="$(sum "$tmp/$asset")" || have=""
if [[ -L "$tmp/$asset" || "$have" != "$expected" ]]; then
  echo "The download of $asset does not match the checksum in backend.sha256" >&2
  finish 5
fi

mkdir "$tmp/unpacked"
tar -xzf "$tmp/$asset" -C "$tmp/unpacked" --no-same-owner --no-same-permissions omafin \
  || { echo "The download of $asset could not be unpacked" >&2; finish 5; }
if ! is_pinned "$tmp/unpacked/omafin"; then
  echo "The backend inside $asset does not match the checksum in backend.sha256" >&2
  finish 5
fi

# Into place through a folder made here and now, which nothing else can have
# put a file or a link into, then one rename over the old backend.
mkdir -p "$dir/bin"
stage="$(mktemp -d "$dir/bin/.new.XXXXXXXX")"
install -m 755 "$tmp/unpacked/omafin" "$stage/omafin"
if ! is_pinned "$stage/omafin"; then
  echo "The backend could not be copied into $dir/bin unchanged" >&2
  finish 5
fi
mv -fT "$stage/omafin" "$bin"
rm -f "$built"
echo "Installed the omafin $version backend ($arch)"
finish 0
