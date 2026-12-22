#!/usr/bin/env bash
# Print the body of the "## [X.Y.Z] - date" section of CHANGELOG.md, for the release notes.
# Exit 1 when the version has no such section or the section is empty. The release workflow runs this
# before anything is signed and again when it writes the notes.
#
#   scripts/changelog-section.sh 0.7.1 [CHANGELOG.md]
set -euo pipefail

version=${1:?usage: scripts/changelog-section.sh <version> [file]}
file=${2:-CHANGELOG.md}

body=$(awk -v v="$version" '
  /^## \[/ { on = (index($0, "## [" v "] - ") == 1); next }
  /^\[[^]]+\]: / { on = 0 }
  on
' "$file" | sed -e '/./,$!d')
[[ -n "${body//[[:space:]]/}" ]] || { echo "::error::no '## [$version] - date' section in $file" >&2; exit 1; }
printf '%s\n' "$body"
