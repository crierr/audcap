#!/bin/zsh
# Tests of get.sh with a local HTTP server in GitHub's place, in a scratch directory. Needs the zip from release.sh.
# Usage: test/get.sh [dir with the zip and its .sha256]   (default: dist)
root=${0:A:h}/..; dist=${1:-$root/dist}; dist=${dist:A}; zip=audcap-macos-arm64.zip
[[ -f $dist/$zip && -f $dist/$zip.sha256 ]] || { echo "no zip in $dist: run release.sh first"; exit 2 }
D=$(mktemp -d); fails=0; mkdir $D/{www,tmp,stub}
python3 -u -m http.server 0 --bind 127.0.0.1 --directory $D/www >$D/server.log 2>&1 &
server=$!
trap 'kill $server; rm -rf $D' EXIT
for i in {1..100}; do port=$(sed -n 's/.*port \([0-9]*\).*/\1/p' $D/server.log); [[ -n $port ]] && break; sleep 0.05; done
[[ -n $port ]] || { echo "the server did not start"; exit 2 }
ok() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1  [$2]"; cat $D/out; fails=$((fails+1)); fi }
serve() { rm -f $D/www/$zip*(N); cp $dist/$zip $dist/$zip.sha256 $D/www }
get() { TMPDIR=$D/tmp AUDCAP_TEST_URL=http://127.0.0.1:$port sh $root/get.sh $@ >$D/out 2>&1; rc=$? } # as the README does, but from the file
refused() { # name, message: failed with it, and left the old binary and nothing else
  ok "$1" "(( rc == 1 )) && grep -q '$2' $D/out && [[ \$(cat $D/bin/audcap) == old && \$(ls -A $D/bin) == audcap && -z \$(ls -A $D/tmp) ]]"
}
stub() { printf '#!/bin/sh\necho %s\n' $2 > $D/stub/$1; chmod +x $D/stub/$1 }

serve; get "$D/new dir/bin"
ok "installs, makes the directory" "(( rc == 0 )) && [[ \$('$D/new dir/bin/audcap' --version) == audcap\ * && \$(ls -A '$D/new dir/bin') == audcap && -z \$(ls -A $D/tmp) ]]"
ok "says it is not on PATH" "grep -q 'is not on your PATH' $D/out"
ok "no quarantine flag" "! xattr '$D/new dir/bin/audcap' | grep -q quarantine"
mkdir $D/bin; echo old > $D/bin/audcap
PATH=$D/bin:$PATH get $D/bin
ok "replaces an old one, silent about PATH" "(( rc == 0 )) && $D/bin/audcap --version >/dev/null && ! grep -q PATH $D/out"
HOME=$D/home get
ok "default directory" "[[ -x $D/home/.local/bin/audcap && \$(ls -A $D/home) == .local ]]"

rm $D/bin/audcap; echo old > $D/bin/audcap
echo x >> $D/www/$zip; get $D/bin; refused "bad checksum" "checksum of the download is wrong"
serve; : > $D/www/$zip.sha256; get $D/bin; refused "empty checksum" "checksum of the download is wrong"
rm $D/www/$zip.sha256; get $D/bin; refused "missing checksum" "could not download"
serve; rm $D/www/$zip; get $D/bin; refused "missing zip" "could not download"
serve; stub sysctl 0; PATH=$D/stub:$PATH get $D/bin; refused "Intel" "needs a Mac with Apple silicon"
rm $D/stub/sysctl; stub sw_vers 14.7.1; PATH=$D/stub:$PATH get $D/bin; refused "macOS 14" "needs macOS 15 or later, this is 14.7.1"
chmod 555 $D/bin; get $D/bin; refused "directory not writable" "cannot write to"; chmod 755 $D/bin
head -c $(( $(wc -c < $root/get.sh) - 12 )) $root/get.sh | TMPDIR=$D/tmp sh -s -- $D/bin >$D/out 2>&1
ok "script cut off before its last line does nothing" "[[ ! -s $D/out && \$(cat $D/bin/audcap) == old && \$(ls -A $D/bin) == audcap && -z \$(ls -A $D/tmp) ]]"

echo; (( fails == 0 )) && echo "all passed" || { echo "$fails failed"; exit 1 }
