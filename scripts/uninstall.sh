#!/usr/bin/env bash
# Remove Omafin from Omarchy. Your library and watch history stay on the Jellyfin server.
#
#   scripts/uninstall.sh          keep settings and the picture cache
#   scripts/uninstall.sh --purge  also delete those, and the saved session
set -euo pipefail

purge=false
[[ "${1:-}" == "--purge" ]] && purge=true

project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config="${XDG_CONFIG_HOME:-$HOME/.config}"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
cache="${XDG_CACHE_HOME:-$HOME/.cache}"

if command -v omarchy >/dev/null; then
  omarchy plugin disable dpetrariu.omafin >/dev/null 2>&1 || true
  omarchy plugin disable omafin >/dev/null 2>&1 || true
fi
# Only remove a plugin entry if it is a link (what install.sh makes), never a real folder.
# "omafin" is the id this plugin had before "dpetrariu.omafin".
for link in "$config/omarchy/plugins/dpetrariu.omafin" "$config/omarchy/plugins/omafin"; do
  if [[ -L "$link" ]]; then
    rm "$link"
  fi
done
# The launcher entry and the icon, unless they are files of the person's own.
"$project_dir/scripts/install-launcher.sh" --remove >/dev/null
command -v omarchy-shell >/dev/null && omarchy-shell shell rescanPlugins >/dev/null 2>&1 || true

if $purge; then
  for folder in "$config/omafin" "$data/omafin" "$cache/omafin"; do
    # Never the code itself, wherever it was cloned.
    [[ "$(readlink -f "$folder")" == "$project_dir" ]] && continue
    rm -rf "$folder"
  done
  echo "Removed Omafin, its settings and cache."
  # The saved session: said to be gone only if the keyring could be reached.
  if command -v secret-tool >/dev/null && secret-tool clear service omafin account access_token 2>/dev/null; then
    echo "The saved session was removed from your keyring."
  else
    echo "The saved session may still be in your keyring (secret-tool is missing or the keyring is locked); remove it in your keyring manager."
  fi
else
  echo "Removed Omafin from Omarchy. Settings are kept in $config/omafin; run with --purge to delete them."
fi
echo "The code is still in $project_dir; delete that folder too if you like."
echo "Restart the shell to finish: omarchy restart shell"
