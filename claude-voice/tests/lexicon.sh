#!/bin/sh
# Silent test of the pronunciation step: hooks/tts-lexicon.pl on its own, then tts-play.sh run from a scratch copy
# (scratch CFG, so the live queue is never touched) with a recording koko stub and a no-op afplay: nothing is synthesized or played.
# Usage: sh tests/lexicon.sh
HOOKS=$(cd "$(dirname "$0")/.." && pwd)/hooks
T=$(mktemp -d "${TMPDIR:-/tmp}/lexicon.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT INT TERM
PASS=0; FAIL=0
LEX() { /usr/bin/perl "$HOOKS/tts-lexicon.pl" "$@"; }
eq() {  # name input expected [userfile]
  got=$(printf '%s\n' "$2" | LEX ${4:+"$4"})
  if [ "$got" = "$3" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$3" "$got"; fi
}

eq mr 'the MR is approved' 'the M R is approved'
eq number 'MR !33 is open' 'M R !33 is open'
eq glued 'see MR!33.' 'see M R!33.'
eq plural 'two MRs are open' "two M R's are open"
eq possessive "the MR's status" "the M R's status"
eq curly 'the MR’s status' "the M R's status"
eq end 'Approved MR.' 'Approved M R.'
eq mr-title 'Mr. Smith and Mr Jones' 'Mr. Smith and Mr Jones'
eq mrs-title 'Mrs. Smith, MRS Smith' 'Mrs. Smith, MRS Smith'
eq mri 'an MRI scan' 'an MRI scan'
eq hmr 'HMR and SMR' 'HMR and SMR'
eq under 'MR_ID and aMR' 'MR_ID and aMR'
eq lower 'mr smith' 'mr smith'
eq pr-untouched 'the PR and the JSON file' 'the PR and the JSON file'

printf '# comment\n\nFOO\tfoo bar\nMR\tmerge request\n' > "$T/user"
eq user-extra 'FOO and FOOD' 'foo bar and FOOD' "$T/user"
eq user-overrides-builtin 'MR is open' 'merge request is open' "$T/user"
eq user-missing 'MR is open' 'M R is open' "$T/none"

# tts-play.sh: koko receives the fixed text with the English voice; the source text is unchanged.
mkdir -p "$T/cfg/hooks" "$T/cfg/tts/bin" "$T/work" || exit 1
for f in tts-play.sh tts-queue.sh tts-lexicon.pl tts-trim.py tts-join.py; do cp "$HOOKS/$f" "$T/cfg/hooks/$f"; done
: > "$T/cfg/tts/kokoro-v1.0.int8.onnx"; : > "$T/cfg/tts/voices-v1.0.bin"
cat > "$T/cfg/tts/bin/koko" <<'STUB'
#!/bin/sh
lan=; txt=; out=
while [ $# -gt 0 ]; do
  case $1 in -l) lan=$2; shift ;; -s) voice=$2; shift ;; text) txt=$2; shift ;; -o) out=$2; shift ;; esac
  shift
done
printf '%s|%s|%s\n' "$voice" "$lan" "$txt" >> "$KOKO_CALLS"
printf 'x' > "$out"
STUB
chmod +x "$T/cfg/tts/bin/koko"
export KOKO_CALLS=$T/calls
run() {  # text file contents, extra env via VARS
  : > "$KOKO_CALLS"; rm -rf "$T/work"/*; mkdir "$T/work/w"
  printf '%s\n' "$1" > "$T/work/text"
  TTS_DIR=$T/cfg/tts KOKO_BIN=$T/cfg/tts/bin/koko TTS_PLAYER_BIN=$T/cfg/tts/bin/none TTS_AFPLAY=true TTS_PLAYBACK_LOG=$T/play.log \
    TTS_LEXICON=${2:-$T/none} TTS_JOBS=1 ${HOOK_SH:-sh} "$T/cfg/hooks/tts-play.sh" "$T/work/text" am_eric "$T/work/w"
  cat "$KOKO_CALLS"
}
chk() {  # name want got
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; fi
}
chk play-en 'am_eric|en-us|The M R is approved.' "$(run 'The MR is approved.')"
chk play-fr-text 'am_eric|en-us|La M R est prête et le test passe.' "$(run 'La MR est prête et le test passe.')"
chk play-user 'am_eric|en-us|foo bar is merge request.' "$(run 'FOO is MR.' "$T/user")"
chk play-source 'The MR is approved.' "$(run 'The MR is approved.' >/dev/null; cat "$T/work/text")"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
