#!/usr/bin/env bash
# Write the install lines in README.md for one release: the block between the
# install:begin and install:end markers. scripts/release.sh runs this.
#
#   scripts/install-lines.sh VERSION COMMIT
#
# The lines download install.sh from COMMIT, which must be a full SHA, check it
# against the checksum of install.sh as that commit has it, and run it with
# OMAFIN_COMMIT set, so what is run and what is installed are both fixed by
# the README a person read.
set -euo pipefail
version="${1:?usage: scripts/install-lines.sh VERSION COMMIT}"
commit="${2:?usage: scripts/install-lines.sh VERSION COMMIT}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "COMMIT must be a full 40-character SHA" >&2; exit 2; }
[[ "$(git rev-parse "$commit^{commit}")" == "$commit" ]] || { echo "No such commit: $commit" >&2; exit 2; }
sum="$(git show "$commit:install.sh" | sha256sum | cut -d' ' -f1)"
grep -q '^<!-- install:begin -->$' README.md && grep -q '^<!-- install:end -->$' README.md || { echo "README.md has no install markers" >&2; exit 1; }

block="$(mktemp)"
trap 'rm -f "$block"' EXIT
cat > "$block" <<BLOCK
<!-- install:begin -->
These lines install Omafin $version. They download the installer from one exact commit, check it against its checksum, and run it only if it matches:

\`\`\`bash
curl -fsSL -o omafin-install.sh https://raw.githubusercontent.com/dpetrariu/omafin/$commit/install.sh
echo "$sum  omafin-install.sh" | sha256sum --check \\
  && OMAFIN_COMMIT=$commit bash omafin-install.sh
\`\`\`

Prefer to look first? Clone that same commit and run the installer from the checkout, which then installs from that folder:

\`\`\`bash
git clone https://github.com/dpetrariu/omafin.git
cd omafin
git checkout --detach $commit
./install.sh
\`\`\`
<!-- install:end -->
BLOCK
awk -v block="$block" '
  /^<!-- install:begin -->$/ { while ((getline line < block) > 0) print line; skip = 1; next }
  /^<!-- install:end -->$/ { skip = 0; next }
  !skip' README.md > README.md.new
mv README.md.new README.md
