#!/bin/bash
# Publishes a new app version: ./release.sh [version]   (default: next patch number)
# Builds for Apple silicon and Intel, signs with the key in .signing, tags, pushes and makes a GitHub release
# with Hush.zip. Installed copies pick it up within six hours (Hush › Check for Updates… for now).
# Page-only changes (page/) don't need this: pushing to main is enough.
set -euo pipefail
cd "$(dirname "$0")"

[ -z "$(git status --porcelain)" ] || { echo "Commit or stash your changes first."; exit 1; }
[ "$(git branch --show-current)" = main ] || { echo "Release from main."; exit 1; }

CUR="$(cat VERSION)"
if [ -n "${1:-}" ]; then NEW="$1"; else
    IFS=. read -r a b c <<< "$CUR"; NEW="$a.$b.$((c + 1))"
fi
git rev-parse "v$NEW" >/dev/null 2>&1 && { echo "v$NEW already exists."; exit 1; }

echo "$NEW" > VERSION
git diff --quiet VERSION || git commit -qm "Release v$NEW" VERSION
UNIVERSAL=1 ./build.sh
rm -f build/Hush.zip
ditto -c -k --keepParent build/Hush.app build/Hush.zip

LAST="$(git describe --tags --abbrev=0 HEAD 2>/dev/null || true)"
NOTES="$(git log --format='- %s' ${LAST:+$LAST..}HEAD | grep -v '^- Release v' || true)"
git tag "v$NEW"
git push -q origin main "v$NEW"
gh release create "v$NEW" build/Hush.zip --title "Hush $NEW" --notes "${NOTES:-Hush $NEW}"
echo "Released v$NEW"
