#!/bin/sh
# Install the latest audcap release, or update to it. Usage:
#   curl -fsSL https://raw.githubusercontent.com/crierr/audcap/main/get.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/crierr/audcap/main/get.sh | sh -s -- <dir>   (default: ~/.local/bin)
set -eu

die() { echo "audcap: $*" >&2; exit 1; }

main() { # called on the last line, so a script cut off in the download does nothing
  dest=${1:-$HOME/.local/bin}
  zip=audcap-macos-arm64.zip
  url=https://github.com/crierr/audcap/releases/latest/download
  proto='=https'
  if [ -n "${AUDCAP_TEST_URL:-}" ]; then url=$AUDCAP_TEST_URL proto='=http,https'; fi # for test/get.sh only

  [ "$(uname -s)" = Darwin ] || die "audcap runs only on macOS"
  # not uname -m, which says x86_64 in a shell under Rosetta
  [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ] || die "audcap needs a Mac with Apple silicon, this one is Intel"
  macos=$(sw_vers -productVersion)
  [ "${macos%%.*}" -ge 15 ] || die "audcap needs macOS 15 or later, this is $macos"

  tmp=$(mktemp -d)
  new=
  trap 'rm -rf "$tmp"; [ -z "$new" ] || rm -f "$new"' EXIT
  trap 'exit 1' HUP INT TERM
  for f in "$zip" "$zip.sha256"; do
    curl -fsSL --proto "$proto" -o "$tmp/$f" "$url/$f" || die "could not download $url/$f, nothing was installed"
  done
  want=$(awk '{ print $1; exit }' "$tmp/$zip.sha256")
  got=$(shasum -a 256 "$tmp/$zip" | awk '{ print $1 }')
  [ -n "$got" ] && [ "$got" = "$want" ] || die "the checksum of the download is wrong, nothing was installed (expected $want, got $got)"
  unzip -q "$tmp/$zip" audcap -d "$tmp" || die "could not unpack the download, nothing was installed"
  version=$("$tmp/audcap" --version) || die "the downloaded audcap does not run on this Mac, nothing was installed"

  mkdir -p "$dest" && dest=$(cd "$dest" && pwd) || die "cannot use the directory $dest"
  [ ! -d "$dest/audcap" ] || die "$dest/audcap is a directory"
  # Copy beside the target, then rename: the old binary stays whole until the new one is, also for a running recorder.
  new=$dest/.audcap.$$
  cp "$tmp/audcap" "$new" && mv -f "$new" "$dest/audcap" || die "cannot write to $dest, choose a directory you own: ... | sh -s -- <dir>"
  echo "installed $version to $dest/audcap"
  case ":$PATH:" in
    *":$dest:"*) ;;
    *) echo "$dest is not on your PATH. Add it in your shell's profile (zsh: ~/.zshrc):"; echo "  export PATH=\"$dest:\$PATH\"" ;;
  esac
}

main "$@"
