#!/bin/zsh
# Transcription tests against a real build: makes no sound, records only silence (both sources muted), needs macOS 26
# and the en-US model. Usage: test/transcribe.sh [audcap binary]   (default: .build/release/audcap)
A=${1:-${0:A:h}/../.build/release/audcap}; A=${A:A}
[[ $($A status) == "not recording" ]] || { echo "a recording is running, not touching it"; exit 2 }
D=$(mktemp -d); cd $D; fails=0
trap 'rm -rf $D' EXIT
ok() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1  [$2]"; fails=$((fails+1)); fi }
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time' }
json() { $A status --json | perl -MJSON::PP -e '$j=decode_json(<STDIN>); $j=$j->{$_} for @ARGV; print $j' $@ }
length_of() { afinfo $1 2>/dev/null | sed -n 's/estimated duration: \([0-9.]*\).*/\1/p' }

rec() { # name, args...: start a silent recording and wait for it
  name=$1; shift
  $A rec -o $name.m4a --mute mic --mute sys $@ </dev/null >$name.out 2>$name.log &
  R=$!
  for i in {1..200}; do [[ $(json recording) == 1 ]] && break; sleep 0.05; done
  t0=$(now)
}
state() { for i in {1..200}; do [[ $(json transcript state) == $1 ]] && return 0; sleep 0.05; done; return 1 } # wait for it
stop() { # and check that the recording is whole
  t1=$(now); $A stop >/dev/null; t2=$(now); wait $R; rc=$?
  ok "$name: exit 0, stopped in $(printf %.2f $((t2-t1))) s" "(( rc == 0 && t2-t1 < 6 ))"
  ok "$name: $(length_of $name.m4a) s recorded, nothing dropped" "(( \$(length_of $name.m4a) > t1-t0-0.1 )) && ! grep -q dropped $name.log"
}

echo "--- helper alone: two tracks, second session appended"
say -v Samantha -o a.wav --data-format=LEF32@48000 --file-format=WAVE "Good morning everyone, today we will talk about the schedule."
say -v Samantha -o b.wav --data-format=LEF32@48000 --file-format=WAVE "Then I will write down how we can delete the old logs."
perl -e 'sub pcm { open my $f,"<",$_[0]; local $/; my $s=<$f>; substr($s, index($s,"data")+8) } $z="\0"x4; ($a,$b)=map { pcm($_) } "a.wav","b.wav";
  $o=pack("q",48000*3600); $o.=$z.$_ for unpack("(a4)*",$a); $o.=$_.$z for unpack("(a4)*",$b); $o.=$z x 48000; print $o' > two.pcm
$A _transcribe en-US fast 48000 mic,sys two.txt new < two.pcm > two.out
ok "sys line at 1 h" "grep -q '^01:00:0[01] sys: Good morning' two.txt"
ok "mic line after it" "grep -q '^01:00:0[2-5] mic: Then I' two.txt"
ok "header, end, ready" "head -1 two.txt | grep -q '^# en-US, mic and sys, from 01:00:00' && tail -1 two.txt | grep -q '^# end 01:00:0' && grep -qx ready two.out"
$A _transcribe en-US fast 48000 mic,sys two.txt new < two.pcm > two.out
ok "never overwrites" "grep -q '^error .*already exists' two.out && [[ \$(grep -c '^# end' two.txt) == 1 ]]"
$A _transcribe en-US fast 48000 sys two.txt append < two.pcm > two.out
ok "appends" "[[ \$(grep -c '^# end' two.txt) == 2 ]] && ! tail -3 two.txt | grep -q ' mic:'"

echo "--- helper alone: the speakers' sound in the mic"
# args: echo gain, start of the room speaker in s, sys muted (1) or not, silence before a.wav (1 s) and between (1 s), echo gain after that. sys: a.wav twice; mic: that, 60 ms late with reflections and distortion; and b.wav
echo_pcm() { perl -e 'sub pcm { open my $f,"<",$_[0]; local $/; my $s=<$f>; unpack("f<*", substr($s, index($s,"data")+8)) } ($g,$at,$mute,$lead,$gap,$g2)=@ARGV; $r=48000; $lead||=1; $gap||=1;
  @a=pcm("a.wav"); @x=((0)x($r*$lead),@a,(0)x($r*$gap),@a,(0)x$r); $moved=$r*($lead+$gap)+@a-$r/2; @b=pcm("b.wav"); srand 1; print pack("q",0);
  for $i (0..$#x) { $g=$g2 if $g2 && $i==$moved; $m=1e-4*(rand()-0.5); for ([2880,1],[3300,-0.5],[4100,0.3],[6700,-0.2],[9500,0.1]) { $m+=$g*$_->[1]*$x[$i-$_->[0]] if $i>=$_->[0] }
    $m+=20*$m**3; $j=$i-$at*$r; $m+=0.3*$b[$j] if $at>=0 && $j>=0 && $j<@b; print pack("f<2",$m,$mute?0:$x[$i]) }' $@ > echo.pcm
  rm -f echo.txt; $A _transcribe en-US fast 48000 mic,sys echo.txt new < echo.pcm > /dev/null; }
echo_pcm 0.1 -1 0
ok "echo alone: nothing under mic, sys whole" "! grep -q ' mic:' echo.txt && [[ \$(grep -c 'sys: .*[Gg]ood morning' echo.txt) -ge 1 ]]"
echo_pcm 0.1 5 0
ok "talking over it: under mic, without the echo" "grep ' mic:' echo.txt | grep -q 'delete the old logs' && ! grep ' mic:' echo.txt | grep -qi 'schedule'"
echo_pcm 0 1 0
ok "headphones: all words under mic" "grep ' mic:' echo.txt | grep -qi 'I will write down how we can delete the old logs'"
echo_pcm 0.1 -1 1
ok "sys muted, speakers on: stays under mic, nothing under sys" "grep -q ' mic:' echo.txt && ! grep -q ' sys:' echo.txt"
echo_pcm 0.1 -1 0 40
ok "40 s of silence first: learned all the same" "! grep ' mic:' echo.txt | grep -qi 'schedule'"
echo_pcm 0.1 20 0 40
ok "talking in that silence: under mic" "grep ' mic:' echo.txt | grep -qi 'I will write down how we can delete the old logs' && ! grep ' mic:' echo.txt | grep -qi 'schedule'"
echo_pcm 0.1 40 0 40
ok "talking as the speakers start: under mic" "grep ' mic:' echo.txt | grep -q 'delete the old logs' && ! grep ' mic:' echo.txt | grep -qi 'schedule'"
echo_pcm 0.1 -1 0 1 40 0.2
ok "40 s pause, then louder: learned again" "! grep ' mic:' echo.txt | grep -qi 'schedule'"
echo_pcm 0 40 0 40
ok "headphones after silence: all words under mic" "grep ' mic:' echo.txt | grep -qi 'I will write down how we can delete the old logs'"

echo "--- transcribe <file>"
mkdir file; cp a.wav file/talk.wav
ok "prints the path" "[[ \$($A transcribe file/talk.wav --lang en-US) == *file/talk.txt ]]"
ok "times, no labels, end" "grep -q '^00:00:00 Good morning' file/talk.txt && tail -1 file/talk.txt | grep -q '^# end 00:00:0'"
bad() { $A ${@[2,-1]} 2>err; rc=$?; ok "exit 1: $1" "(( $rc == 1 )) && grep -q '$1' err" }
bad "already exists" transcribe file/talk.wav --lang en-US
bad "does not exist" transcribe file/none.m4a --lang en-US
echo junk > file/junk.m4a; bad "cannot read" transcribe file/junk.m4a --lang en-US
cp a.wav file/two.wav; bad "not a supported language" transcribe file/two.wav --lang xx-XX
ok "no .txt after a failure" "[[ ! -e file/junk.txt && ! -e file/two.txt ]]"

echo "--- off"
rec off --transcribe off; sleep 2
ok "no helper" "[[ -z \$(pgrep -P $R) && \$(json transcript state) == off ]]"
stop; ok "no .txt" "[[ ! -e off.txt ]]"

echo "--- on, off, on again while recording"
rec toggle --transcribe off; sleep 2
ok "txt on" "[[ \$($A txt on --lang en-US) == 'txt on' && \$(json transcript state) == on ]]"
ok "position" "grep -qE '^# en-US, mic and sys, from 00:00:0[2-4]' toggle.txt"
sleep 2; ok "txt toggle: off" "[[ \$($A txt toggle) == 'txt off' ]]"
sleep 3; ok "txt on again" "[[ \$($A txt on --lang en-US) == 'txt on' ]]"; sleep 1; stop
ok "two sessions in one .txt, both ended" "[[ \$(grep -c '^# end' toggle.txt) == 2 && \$(grep -c from toggle.txt) == 2 ]]"

echo "--- faults"
for sig in STOP KILL SEGV; do
  rec $sig --transcribe en-US; state on; H=$(pgrep -P $R); kill -$sig $H; sleep 3
  [[ $sig == STOP ]] || ok "$sig: reported" "[[ \$(json transcript state) == failed ]] && grep -q 'helper crashed, signal' $sig.log"
  stop; kill -KILL $H 2>/dev/null
done
rec restart --transcribe en-US; state on; kill -KILL $(pgrep -P $R); state failed
ok "on again after a crash" "[[ \$($A txt on --lang en-US) == 'txt on' && \$(grep -c from restart.txt) == 2 ]]"; stop
rec frozen --transcribe en-US; state on; kill -STOP $(pgrep -P $R)
ok "off with a frozen helper fails in bounded time" "! $A txt off 2>err && grep -q 'did not finish' err"; stop
rec lang --transcribe xx-XX; ok "bad language: reported, still recording" "state failed && [[ \$(json recording) == 1 ]]"; stop
echo mine > exists.txt; rec exists --transcribe en-US; state failed; stop
ok "someone else's .txt untouched" "[[ \$(cat exists.txt) == mine ]] && grep -q 'already exists' exists.log"

echo; (( fails == 0 )) && echo "all passed" || { echo "$fails failed"; exit 1 }
