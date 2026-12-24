#!/bin/zsh
# What is left of a recording when the recorder is killed, against a real build: makes no sound, records only silence
# (system audio, muted). Usage: test/crash.sh [audcap binary]   (default: .build/release/audcap)
# It kills only the recorders it started. About 2 minutes.
root=${0:A:h}/..; A=${1:-$root/.build/release/audcap}; A=${A:A}
[[ $($A status) == "not recording" ]] || { echo "a recording is running, not touching it"; exit 2 }
D=$(mktemp -d); cd $D; fails=0; R=; mkdir home; export HOME=$D/home # not the user's config
trap '[[ -n $R ]] && kill -KILL $R 2>/dev/null; hdiutil detach -quiet -force $D/vol 2>/dev/null; rm -rf $D' EXIT
swiftc -O -target arm64-apple-macos15 $root/test/writer/main.swift $root/Sources/audcap/Writer.swift -o writer || exit 2
ok() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1  [$2]"; fails=$((fails+1)); fi }
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time' }
length_of() { afinfo $1 2>/dev/null | sed -n 's/estimated duration: \([0-9.]*\).*/\1/p' }
decoded() { rm -f d.wav; afconvert -f WAVE -d LEI16 $1 d.wav 2>/dev/null && length_of d.wav } # seconds that really decode
boxes() { perl -e 'open F,"<",$ARGV[0]; while (read(F,$h,8)==8) { ($n,$t)=unpack("Na4",$h); $k=8; if ($n==1) { read F,$h,8; $n=unpack("Q>",$h); $k=16 } push @t,$t; last if $n<8; seek F,$n-$k,1 } print "@t"' $1 } # top level of the file
rec() { # name: start a silent recording and wait for it
  $A rec -o $1.m4a --no-mic --mute sys --transcribe off </dev/null >$1.out 2>$1.log &
  R=$!
  for i in {1..400}; do grep -q 'recording to' $1.log && break; sleep 0.02; done
  t0=$(now)
}
left() { # file, seconds recorded, most that may be missing: it plays, and to where
  local l=$(length_of $1) d=$(decoded $1)
  ok "$1: ${d:-nothing} s of $(printf %.2f $2) s play" "(( ${d:-0} > $2 - $3 && ${d:-0} < $2 + 1 && ${l:-0} - ${d:-0} < 0.1 && ${d:-0} - ${l:-0} < 0.1 ))"
}

echo "--- killed while recording"
for s in 1.5 4 9.3 20; do
  rec at$s; sleep $s; t=$(now); kill -KILL $R; wait $R 2>/dev/null; R=
  left at$s.m4a $((t-t0)) 3
  ok "status after it" "$A status --json | grep -qx '{.recording.: false}' && ! $A stop 2>/dev/null"
done

echo "--- killed during stop"
for ms in 0 5 10 20 30 40 60 90; do
  rec stop$ms; sleep 3; t=$(now); kill -TERM $R; perl -e "select undef,undef,undef,$ms/1000"; kill -KILL $R 2>/dev/null; wait $R 2>/dev/null; R=
  left stop$ms.m4a $((t-t0)) 3
done

echo "--- normal stop"
rec whole; sleep 5
ok "transcribe refuses a running recording" "! $A transcribe whole.m4a --lang en-US 2>err && grep -q 'still being recorded' err"
t=$(now); p=$($A stop); t2=$(now); left $D/whole.m4a $((t-t0)) 0.1; wait $R; rc=$?; R=
ok "exit 0, path printed, stopped in $(printf %.2f $((t2-t))) s" "(( rc == 0 && t2-t < 2 )) && [[ $p == *whole.m4a && $(cat whole.out) == $p ]]"
ok "an ordinary mono AAC .m4a, nothing beside it" "afinfo whole.m4a | grep -q '1 ch, .* aac' && [[ '$(boxes whole.m4a)' == 'ftyp mdat moov' && '$(echo whole*)' == 'whole.log whole.m4a whole.out' ]]"

echo "--- 4 hours, generated"
./writer long.m4a 14400 >long.out; ok "$(tail -1 long.out)" "grep -q '^closed in [01][.]' long.out && [[ '$(boxes long.m4a)' == 'ftyp mdat moov' ]]"
ok "all of it decodes" "[[ $(decoded long.m4a) == 14400.000000 ]]"
for ms in 0 3 8 15 30; do
  ./writer end$ms.m4a 3600 >end.out & R=$!
  while ! grep -q finishing end.out; do sleep 0.001; done; perl -e "select undef,undef,undef,$ms/1000"; kill -KILL $R 2>/dev/null; wait $R 2>/dev/null; R=
  left end$ms.m4a 3600 3; rm end$ms.m4a
done

echo "--- disk full"
hdiutil create -quiet -size 12m -fs APFS -volname audcap-test full.dmg && mkdir vol && hdiutil attach -quiet -nobrowse -mountpoint $D/vol full.dmg
./writer vol/full.m4a 14400 >full.out
s=$(decoded vol/full.m4a); ok "says so, ${s:-nothing} s play" "grep -q '^error: ' full.out && (( ${s:-0} > 600 ))"

echo; (( fails == 0 )) && echo "all passed" || { echo "$fails failed"; exit 1 }
