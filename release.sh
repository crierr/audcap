#!/bin/sh
# Build and check the release zip and its SHA-256 in dist/. Publishes nothing: it prints the commands for that.
# Usage: ./release.sh v0.1.0   (the tag, equal to `version` in Sources/audcap/main.swift)
set -eu
cd "$(dirname "$0")"
die() { echo "release.sh: $*" >&2; exit 1; }
tag=${1:-}
[ -n "$tag" ] || die "usage: ./release.sh <tag>"
[ -z "$(git status --porcelain)" ] || die "uncommitted changes: the zip must match a commit"

swift build -c release --arch arm64
rm -rf dist
mkdir dist
bin=dist/audcap
cp "$(swift build -c release --arch arm64 --show-bin-path)/audcap" "$bin"
# The symbol table and an rpath name folders of the build machine. Stripping breaks the signature, so sign after it.
strip -S -x "$bin"
otool -l "$bin" | sed -n 's/^ *path \(\/.*\) (offset .*/\1/p' | grep -v '^/usr/lib/' | while read -r p; do
  install_name_tool -delete_rpath "$p" "$bin"
done
codesign --force --sign - --identifier audcap "$bin"

codesign --verify --strict "$bin" || die "bad signature"
[ "$(lipo -archs "$bin")" = arm64 ] || die "not arm64 only: $(lipo -archs "$bin")"
min=$(vtool -show-build "$bin" | awk '$1 == "minos" { print $2 }')
[ "$min" = 15.0 ] || die "minimum macOS is $min, not 15.0"
otool -L "$bin" | grep -q '/Speech.framework/.*weak)' || die "Speech is not linked weakly: it would not start on macOS 15"
[ "$("$bin" --version)" = "audcap ${tag#v}" ] && [ "$tag" != "${tag#v}" ] || die "tag $tag, but the binary says: $("$bin" --version)"
# `strings -` reads the whole file; without the dash it skips the symbol table.
strings - "$bin" > dist/strings
! grep -F -e /Users/ -e /Applications/ -e "$PWD" dist/strings || die "the binary holds a path of this Mac"
! grep -Fwi -e "$(id -un)" -e "$(id -F)" -e "$(hostname -s)" dist/strings || die "the binary names this Mac or its user"
rm dist/strings

zip=audcap-macos-arm64.zip
cp LICENSE dist/
(cd dist && zip -qX "$zip" audcap LICENSE && shasum -a 256 "$zip" > "$zip.sha256" && rm audcap LICENSE)
ls -l dist
cat "dist/$zip.sha256"
cat <<EOF

Ready, nothing published. To publish this commit (it must be on GitHub's main):

  git tag $tag $(git rev-parse HEAD)
  git push origin $tag
  gh release create $tag dist/$zip dist/$zip.sha256 --verify-tag --title "audcap ${tag#v}" --notes-file <notes.md>
EOF
