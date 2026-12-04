#!/usr/bin/env bash
# Cut a release.
#
#   scripts/release.sh 0.2.0
#   scripts/release.sh --pin 0.2.0   # everything after the build, if a run was interrupted
#
# A release is three commits and two tags:
#
#   1. "Release vX.Y.Z" bumps the version. It is tagged build-vX.Y.Z, and
#      pushing that tag makes the Release workflow build the backends from it
#      and attach them to a draft release.
#   2. "Pin the vX.Y.Z backends" commits the checksums of those archives, and
#      of the binary inside each, to backend.sha256. This commit is tagged
#      vX.Y.Z: the release tag holds the checksums of its own backends, so an
#      install of the tag can verify them.
#   3. "Document installing vX.Y.Z" writes the install lines into README.md:
#      they name commit 2 by its full SHA and install.sh by its checksum.
#
# Nothing but the build tag is pushed until all of that exists. Then vX.Y.Z is
# pushed, the draft release is published, and main is pushed last: main never
# names a version whose backends are not pinned and downloadable, because
# `omarchy plugin add` installs from main and scripts/fetch-backend.sh refuses
# a version without checksums.
#
# If a run stops part-way, run it again with --pin: every step is skipped when
# it is already done. A build that failed cannot be repeated under the same
# version (releases are never replaced): `git reset --hard origin/main`, fix
# it, and release the next version.
set -euo pipefail
pin_only=false
if [[ "${1:-}" == --pin ]]; then
  pin_only=true
  shift
fi
version="${1:?usage: scripts/release.sh [--pin] X.Y.Z}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Versions look like 0.2.0" >&2; exit 2; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."
name=omafin
title=Omafin
slug="dpetrariu/$name"
[[ -z "$(git status --porcelain)" ]] || { echo "Commit or stash your changes first" >&2; exit 1; }
[[ "$(git rev-parse --abbrev-ref HEAD)" == main ]] || { echo "Release from main" >&2; exit 1; }
command -v gh >/dev/null && gh auth status >/dev/null 2>&1 || { echo "The release needs a signed-in GitHub CLI (gh auth login)" >&2; exit 1; }
git fetch --quiet --tags origin

if ! $pin_only; then
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "main is not in step with origin/main" >&2; exit 1; }
  for tag in "v$version" "build-v$version"; do
    git rev-parse -q --verify "refs/tags/$tag" >/dev/null && { echo "$tag already exists" >&2; exit 1; }
  done

  sed -i "0,/^version = \".*\"/s//version = \"$version\"/" Cargo.toml
  sed -i "s/^\(  \"version\": \)\"[^\"]*\"/\1\"$version\"/" manifest.json
  cargo=${CARGO:-cargo}
  $cargo update --quiet --workspace --offline 2>/dev/null || $cargo update --quiet --workspace
  grep -q "^version = \"$version\"" Cargo.toml || { echo "Could not set the version in Cargo.toml" >&2; exit 1; }
  grep -q "\"version\": \"$version\"" manifest.json || { echo "Could not set the version in manifest.json" >&2; exit 1; }

  git commit --quiet -am "Release v$version"
  git tag "build-v$version"
fi

later() { echo "$1. When that is sorted out, finish with: scripts/release.sh --pin $version" >&2; exit 1; }

build_sha="$(git rev-parse "build-v$version^{commit}")"
if [[ -z "$(git ls-remote --tags origin "refs/tags/build-v$version")" ]]; then
  git push --quiet origin "build-v$version" || later "Could not push build-v$version"
  echo "Pushed build-v$version; waiting for the Release workflow to build it."
fi
git merge-base --is-ancestor "$build_sha" HEAD || { echo "main does not contain build-v$version" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# ---- 2. the checksums, and the release tag on the commit that holds them
if ! git rev-parse -q --verify "refs/tags/v$version" >/dev/null; then
  [[ "$(git rev-parse HEAD)" == "$build_sha" ]] || { echo "main has moved past build-v$version without a v$version tag; sort that out by hand" >&2; exit 1; }
  run=""
  for _ in $(seq 1 60); do
    run="$(gh run list -R "$slug" --workflow release.yml --commit "$build_sha" --limit 1 --json databaseId --jq '.[0].databaseId // empty')"
    [[ -n "$run" ]] && break
    sleep 5
  done
  [[ -n "$run" ]] || later "No Release workflow run for build-v$version yet; see the Actions tab"
  gh run watch -R "$slug" "$run" --exit-status >/dev/null || { echo "The Release workflow failed; see: gh run view -R $slug $run" >&2; exit 1; }

  # Check what was built before pinning it: every archive is there, matches
  # the SHA256SUMS the workflow wrote, and holds exactly one file, the backend.
  gh release download -R "$slug" "v$version" -D "$tmp/release" >/dev/null || later "Could not download the draft release v$version"
  for arch in x86_64 aarch64; do
    grep -q "  $name-$version-linux-$arch.tar.gz\$" "$tmp/release/SHA256SUMS" || { echo "The release has no $arch backend" >&2; exit 1; }
  done
  (cd "$tmp/release" && sha256sum --check --quiet --strict SHA256SUMS) || { echo "The built archives do not match their SHA256SUMS" >&2; exit 1; }

  {
    echo "# The prebuilt backends of v$version, as the Release workflow built them from build-v$version (${build_sha:0:7})."
    echo "# For each machine: the release archive, and the binary inside it. scripts/fetch-backend.sh"
    echo "# installs a download only if both match, and uses an installed backend only if it matches"
    echo "# the binary's line. scripts/release.sh writes this file after each release."
    for arch in aarch64 x86_64; do
      asset="$name-$version-linux-$arch.tar.gz"
      [[ "$(tar -tzf "$tmp/release/$asset")" == "$name" ]] || { echo "$asset holds more than the backend" >&2; exit 1; }
      mkdir "$tmp/$arch"
      tar -xzf "$tmp/release/$asset" -C "$tmp/$arch" --no-same-owner "$name"
      grep "  $asset\$" "$tmp/release/SHA256SUMS"
      printf '%s  %s\n' "$(sha256sum < "$tmp/$arch/$name" | cut -d' ' -f1)" "$name-$version-linux-$arch"
    done
  } > "$tmp/backend.sha256"
  [[ "$(grep -c "^[0-9a-f]\{64\}  $name-$version-linux-" "$tmp/backend.sha256")" == 4 ]] || { echo "Could not work out the four checksums" >&2; exit 1; }
  cp "$tmp/backend.sha256" backend.sha256
  git add backend.sha256
  git commit --quiet -m "Pin the v$version backends"
  git tag -a "v$version" -m "$title $version"
fi
pin_sha="$(git rev-parse "v$version^{commit}")"
git merge-base --is-ancestor "$pin_sha" HEAD || { echo "main does not contain v$version" >&2; exit 1; }

# ---- 3. the install lines, which name that commit
if ! grep -q "$pin_sha" README.md; then
  [[ "$(git rev-parse HEAD)" == "$pin_sha" ]] || { echo "main has moved past v$version but README.md does not name it; sort that out by hand" >&2; exit 1; }
  scripts/install-lines.sh "$version" "$pin_sha"
  git add README.md
  git commit --quiet -m "Document installing v$version"
fi

# ---- out: the tag, then the release, then main
git push --quiet origin "v$version" || later "Could not push v$version"
[[ "$(git ls-remote --tags origin "refs/tags/v$version^{}" | cut -f1)" == "$pin_sha" ]] || { echo "origin's v$version is not $pin_sha; someone else made that tag" >&2; exit 1; }
if [[ "$(gh release view -R "$slug" "v$version" --json isDraft --jq .isDraft)" == true ]]; then
  gh release edit -R "$slug" "v$version" --target "$pin_sha" --draft=false --latest >/dev/null || later "Could not publish the release v$version"
fi
for arch in x86_64 aarch64; do
  curl -fsIL -o /dev/null "https://github.com/$slug/releases/download/v$version/$name-$version-linux-$arch.tar.gz" || later "The published release does not serve its $arch backend yet"
done
git push --quiet origin main || later "Could not push main"
echo "Released v$version: v$version (${pin_sha:0:7}) holds its backends' checksums, README.md installs that commit, and main is pushed."
