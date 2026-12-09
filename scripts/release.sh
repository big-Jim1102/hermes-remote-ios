#!/usr/bin/env bash
# Build an unsigned release IPA, update the SideStore source, and publish a GitHub release.
#   scripts/release.sh 1.0.1 "What changed"
# SideStore signs the IPA on the phone with your own Apple ID, so nothing here is signed.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:?usage: scripts/release.sh <version> [notes]}"
NOTES="${2:-Release $VERSION}"
REPO="big-Jim1102/hermes-remote-ios"
TAG="v$VERSION"

. "$HOME/.local/share/swiftly/env.sh"

# Version + build number into Info.plist (build = commit count, always increasing).
BUILD=$(( $(git rev-list --count HEAD 2>/dev/null || echo 0) + 1 ))
python3 - "$VERSION" "$BUILD" <<'EOF'
import plistlib, sys
p = "Info.plist"
d = plistlib.load(open(p, "rb"))
d["CFBundleShortVersionString"], d["CFBundleVersion"] = sys.argv[1], sys.argv[2]
plistlib.dump(d, open(p, "wb"))
EOF

xtool dev build --ipa -c release 2>&1 | grep -v safeExec | tail -3
IPA=$(ls -t xtool/*.ipa | head -1)
mkdir -p dist
cp "$IPA" "dist/HermesRemote.ipa"
SIZE=$(stat -c %s dist/HermesRemote.ipa)
SHA=$(sha256sum dist/HermesRemote.ipa | cut -d' ' -f1)

# Refuse to publish anything that smells like a secret.
if unzip -p dist/HermesRemote.ipa | grep -aqE 'API_SERVER_KEY|CF_ACCESS_CLIENT_SECRET|\.access"'; then
  echo "Secret-looking string found inside the IPA — aborting." >&2; exit 1
fi

python3 - "$VERSION" "$BUILD" "$SIZE" "$REPO" "$TAG" "$NOTES" <<'EOF'
import json, sys, datetime
version, build, size, repo, tag, notes = sys.argv[1:]
src = json.load(open("source.json"))
app = src["apps"][0]
entry = {
    "version": version,
    "buildVersion": build,
    "date": datetime.date.today().isoformat(),
    "localizedDescription": notes,
    "downloadURL": f"https://github.com/{repo}/releases/download/{tag}/HermesRemote.ipa",
    "size": int(size),
    "minOSVersion": "17.0",
}
app["versions"] = [entry] + [v for v in app.get("versions", []) if v["version"] != version]
json.dump(src, open("source.json", "w"), indent=2)
open("source.json", "a").write("\n")
EOF

git add -A
git commit -qm "Release $TAG" || true
git tag -f "$TAG"
git push -q origin HEAD
git push -qf origin "$TAG"
gh release delete "$TAG" -R "$REPO" -y 2>/dev/null || true
gh release create "$TAG" dist/HermesRemote.ipa -R "$REPO" -t "Hermes Remote $VERSION" \
  -n "$NOTES

SHA-256: \`$SHA\`
Install: add the SideStore source \`https://raw.githubusercontent.com/$REPO/main/source.json\`, or open this IPA in SideStore."
echo "Released $TAG  size=$SIZE  sha256=$SHA"
