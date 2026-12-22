#!/bin/bash
# Lets DockZ install a published release by itself: signs its DMG with the
# update key in this Mac's Keychain and adds the signature to the release.
#   scripts/sign-release.sh 0.4.0
# Run it after the Release workflow has finished. Until then DockZ only links
# to the release page. The key never leaves this Mac, so an update needs
# more than access to GitHub (docs/deployment-guide.md, "Signing updates").
set -euo pipefail
trap 'echo "error: ${BASH_SOURCE[0]}:$LINENO: \`$BASH_COMMAND\` failed" >&2' ERR
cd "$(dirname "$0")/.."

VERSION="${1:?usage: scripts/sign-release.sh <version>}"
VERSION="${VERSION#v}"
REPO="nextage-soft/dockz"
FILE="DockZ-${VERSION}.dmg"

FOLDER="$(mktemp -d)"
trap 'rm -rf "$FOLDER"' EXIT
gh release download "v$VERSION" --repo "$REPO" --dir "$FOLDER" --pattern "$FILE" --pattern "$FILE.sha256"
(cd "$FOLDER" && shasum -a 256 -c "$FILE.sha256")

# What is signed must be what the Release workflow built from the commit this
# checkout knows as that tag, not whatever sits on the release page now.
COMMIT="$(git rev-parse "v$VERSION^{commit}")"
REMOTE="$(gh api "repos/$REPO/commits/v$VERSION" --jq .sha)"
[[ "$COMMIT" == "$REMOTE" ]] || { echo "error: v$VERSION is $COMMIT here but $REMOTE on GitHub" >&2; exit 1; }
RUN="$(gh run list --repo "$REPO" --workflow release.yml --event push --commit "$COMMIT" --status success \
    --limit 1 --json databaseId --jq '.[0].databaseId')"
[[ -n "$RUN" ]] || { echo "error: no finished Release run for $COMMIT" >&2; exit 1; }
gh run download "$RUN" --repo "$REPO" --name DockZ-dmg --dir "$FOLDER/built"
cmp "$FOLDER/$FILE" "$FOLDER/built/$FILE" || { echo "error: the release is not what run $RUN built" >&2; exit 1; }

swift build
.build/debug/DockzApp update-key sign "$FOLDER/$FILE" "$VERSION" > "$FOLDER/$FILE.sig"
gh release upload "v$VERSION" "$FOLDER/$FILE.sig" --repo "$REPO" --clobber
echo "DockZ $VERSION can now be installed from inside DockZ."
