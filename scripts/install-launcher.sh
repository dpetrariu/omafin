#!/usr/bin/env bash
# Put Omafin in the app launcher and the dock: its desktop entry and its icon,
# in the person's own data folder. Safe to run on every start: it writes only
# what is missing or out of date, and prints "installed" when it changed
# something.
#
# The installer runs it, and so does the plugin each time the shell starts, so a
# plugin added with `omarchy plugin add` gets its launcher entry too.
set -euo pipefail
project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
data="${XDG_DATA_HOME:-$HOME/.local/share}"
apps="$data/applications"
icons="$data/icons/hicolor/scalable/apps"

changed=false
put() {  # put SOURCE TARGET
  cmp -s "$1" "$2" && return 0
  mkdir -p "$(dirname "$2")"
  install -m 644 "$1" "$2"
  changed=true
}
put "$project_dir/setup/omafin.desktop" "$apps/omafin.desktop"
# The launcher finds the icon by name in the user icon theme. It is the app
# icon (the glyph on a tile), not the bar's outline glyph.
put "$project_dir/setup/omafin-app.svg" "$icons/omafin.svg"

if $changed; then
  gtk-update-icon-cache -q -t "${icons%/scalable/apps}" 2>/dev/null || true
  update-desktop-database "$apps" 2>/dev/null || true
  echo installed
fi
