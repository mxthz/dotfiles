#!/bin/sh
# Silent test of the reply mode: dictation-turn.sh (mic detection, /text and /voice markers, injected context) and
# speak-reply.sh (flag, Voice style, the model's U+2063 / U+2064 markers). All state lives in a scratch dir and speak-reply.sh
# runs from a scratch copy whose tts-start.sh only records the text, so nothing plays and the live queue is never touched.
# Usage: sh tests/reply-mode.sh; HOOK_SH=dash runs the hooks with dash.
HOOKS=$(cd "$(dirname "$0")/.." && pwd)/hooks
T=$(mktemp -d "${TMPDIR:-/tmp}/reply-mode.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT INT TERM
NOW=2000000000
SH=${HOOK_SH:-sh}
MT=$(printf '\342\201\243'); MV=$(printf '\342\201\244')
PASS=0; FAIL=0; N=0
ok() { N=$((N + 1)); if [ "$1" = 0 ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$2"; fi; }

# --- dictation-turn.sh ---
# pid 4242 is the hook, its parent 4241 is claude; claude recorded from the mic 3 s before the submit.
printf '4242 4241 /bin/sh\n4241 1 /usr/local/bin/claude\n' > "$T/ps"
printf '%s000 start 4241 com.anthropic.claude-code 1\n' $((NOW - 3)) > "$T/events"

submit() {  # prompt [typed]; sets SID, OUT (hook stdout), CTXT (injected context)
  N=$((N + 1)); SID=s$N
  ev=$T/events; [ "$2" = typed ] && ev=$T/none
  OUT=$(jq -n -c --arg p "$1" --arg s "$SID" '{session_id: $s, prompt: $p, cwd: "/x/proj"}' \
    | TTS_FLAG_DIR="$T/flags" TTS_MIC_EVENTS="$ev" TTS_DICTATION_LOG="$T/dictation.log" TTS_NOW=$NOW \
      TTS_PS_FILE="$T/ps" TTS_SELF_PID=4242 $SH "$HOOKS/dictation-turn.sh")
  CTXT=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
  N=$((N - 1))
}
# expect: voice = flag + voice rules with the written-reply option, forced-voice = without it, typed = no flag + the hear-it
# note, text = nothing
mode() {  # want prompt [typed]
  submit "$2" "$3"
  case "$CTXT" in
    *"read aloud by a text-to-speech voice"*)
      case "$CTXT" in *"[$MT]"*) GOT=voice ;; *) GOT=forced-voice ;; esac
      [ -f "$T/flags/$SID" ] || GOT=inconsistent ;;
    *"to hear the reply"*"[$MV]"*) [ -f "$T/flags/$SID" ] && GOT=inconsistent || GOT=typed ;;
    '') [ -z "$OUT" ] && [ ! -f "$T/flags/$SID" ] && GOT=text || GOT=inconsistent ;;
    *) GOT=unknown ;;
  esac
  [ "$GOT" = "$1" ]; ok $? "want=$1 got=$GOT${3:+ ($3)}: $2"
}
has() {  # needle message: the last injected context contains needle
  case "$CTXT" in *"$1"*) ok 0 ;; *) ok 1 "$2" ;; esac
}

# Dictated: voice, and the model may still turn it into a written reply; requests in words are the model's to judge.
mode voice 'Explain the bug'
mode voice 'Explain as text.'
mode voice 'Réponds par écrit.'
mode voice 'No voice: the TTS is broken'
mode voice "I don't want you to read it aloud"
mode voice 'Why is there no way to reply in text'
mode voice 'Explain it, reply in text please.'
mode voice 'Explain as text, read it aloud'
has 'first character of your final message this turn (the text after your last tool call)' 'dictated context lacks the final-message scope'
case "$CTXT" in *'read it aloud", is a mode marker'*) ok 1 'dictated context still calls spoken phrases markers' ;; *) ok 0 ;; esac
# Only a trailing /text or /voice overrides, the last one wins; a path ending in /text is no marker.
mode text 'Fix the test /text'
mode text '/text'
mode forced-voice 'Explain as text /voice'
mode forced-voice 'Fix it /text /voice'
mode text 'Fix it /voice /text.'
mode voice 'Open src/text'
has 'This prompt was dictated' 'a path ending in /text lost the dictated context'
mode voice 'open ~/voice'
mode voice 'é/text'
mode typed 'open ~/voice' typed
# A question ending in the bare command is still a marker.
mode forced-voice 'What is /voice?' typed
# Typed: silent, with the short note that lets the model speak on an explicit request.
mode typed 'Explain the bug' typed
mode typed 'Explain as text.' typed
mode typed "Explain the bug, don't read it aloud" typed
mode typed 'Explain the bug, read it aloud' typed
mode typed 'Just say it in one line' typed
has 'first character of your final message this turn (the text after your last tool call)' 'typed note lacks the final-message scope'
has 'this message only' 'typed note is not scoped to this message'
case "$CTXT" in *'"say it"'*) ok 1 'typed note still lists a bare "say it"' ;; *) ok 0 ;; esac
mode text 'Explain the bug /text' typed
mode forced-voice 'Explain the bug /voice' typed
submit 'Explain the bug' typed
[ "$(printf '%s' "$OUT" | jq -r .hookSpecificOutput.hookEventName)" = UserPromptSubmit ]; ok $? "typed output is not hook JSON: $OUT"
[ "$(printf '%s' "$CTXT" | wc -c)" -lt 500 ]; ok $? "typed note is longer than 500 bytes"
# Turns Claude Code starts itself get no note and keep the flag as it was.
for p in '<task-notification><summary>Agent done</summary></task-notification>' \
  '<agent-message from="worker">Report</agent-message>' \
  'Another Claude session sent a message: <agent-message from="x">hi</agent-message>'; do
  submit "$p" typed
  [ -z "$OUT" ]; ok $? "non-user turn got context: $p"
done

grep -q "sid=s1 .*match=pid$" "$T/dictation.log"; ok $? 'dictation log lacks match=pid for s1'
grep -q "sid=s11 .*match=forced-text$" "$T/dictation.log"; ok $? 'dictation log lacks match=forced-text for s11'
# The Recent-menu context drops trailing /text and /voice markers only.
ctx() {  # want prompt
  submit "$2" typed
  [ "$(jq -r .prompt "$T/flags/$SID.ctx")" = "$1" ]; ok $? "ctx prompt: $(jq -r .prompt "$T/flags/$SID.ctx")"
}
ctx 'Explain the bug' 'Explain the bug /voice'
ctx 'Explain the bug' 'Explain the bug /text /voice.'
ctx 'Explain the bug, read it aloud' 'Explain the bug, read it aloud.'
ctx 'Open src/text' 'Open src/text'
ctx 'é/text' 'é/text'
ctx 'open ~/voice' 'open ~/voice'

# --- speak-reply.sh ---
# Scratch profile: $CFG is derived from the hook's own path, so a copy under $T/cfg keeps every path in the scratch dir.
# tts-start.sh and tts-log are stubs that only record.
mkdir -p "$T/cfg/hooks" "$T/spoken" "$T/tts/bin"
cp "$HOOKS/speak-reply.sh" "$T/cfg/hooks/"
cat > "$T/cfg/hooks/tts-start.sh" <<'EOF'
#!/bin/sh
cp "$1" "$(dirname "$0")/../../spoken/$(date +%s).$$"
EOF
cat > "$T/tts/bin/tts-log" <<'EOF'
#!/bin/sh
f=$1; shift; printf '%s\n' "$*" >> "$f"
EOF
chmod +x "$T/cfg/hooks/tts-start.sh" "$T/tts/bin/tts-log"
echo '{}' > "$T/plain.json"; echo '{"outputStyle": "Voice"}' > "$T/voice.json"

stop() {  # flag(1|'') settings reply [sid]; sets SPOKEN (text handed to tts-start.sh, or "<silent>")
  N=$((N + 1)); SID=${4:-r$N}
  [ -n "$1" ] && : > "$T/flags/$SID"
  rm -f "$T/spoken"/*
  jq -n -c --arg m "$3" --arg s "$SID" '{session_id: $s, cwd: "/x/proj", last_assistant_message: $m}' \
    | TTS_FLAG_DIR="$T/flags" TTS_HISTORY_DIR="$T/hist" TTS_DICTATION_LOG="$T/dictation.log" TTS_DIR="$T/tts" \
      TTS_PLAYBACK_LOG="$T/playback.log" TTS_USER_SETTINGS="$T/$2.json" TTS_NOW=$NOW $SH "$T/cfg/hooks/speak-reply.sh"
  N=$((N - 1))
  SPOKEN='<silent>'; for f in "$T/spoken"/*; do [ -f "$f" ] && SPOKEN=$(cat "$f"); done
}
speak() {  # want flag settings reply [sid]
  stop "$2" "$3" "$4" "$5"
  [ "$SPOKEN" = "$1" ]; ok $? "want=[$1] got=[$SPOKEN] flag=${2:-0} style=$3: $4"
}

speak 'The fix is in.' 1 plain 'The fix is in.'
speak '<silent>' '' plain 'The fix is in.'
speak '<silent>' 1 plain "$MT## Mutex
- one
- two"
speak '<silent>' 1 plain "[$MT]A mutex is a lock."
speak '<silent>' 1 plain "
  ${MT}A mutex is a lock."
speak 'A mutex is a lock.' '' plain "${MV}A mutex is a lock."
speak 'A mutex is a lock.' '' plain "[$MV] A mutex is a lock."
speak 'A mutex is a lock.' 1 plain "${MV}A mutex is a lock."
speak '<silent>' '' plain "${MT}A mutex is a lock."
speak 'Done, a mutex is a lock.' 1 plain "Done, a mutex${MT} is a lock."
speak '<silent>' '' plain "Done. ${MV}A mutex is a lock."
# What may precede the marker: BOM, NBSP, zero-width space, code, bold, a heading, a list item, a quote (whose ">" is still spoken: the markdown
# stripping does not handle quotes). A "]" after a bare marker stays.
BOM=$(printf '\357\273\277'); NBSP=$(printf '\302\240'); ZWSP=$(printf '\342\200\213')
speak '<silent>' 1 plain "${BOM}${MT}Written."
speak '<silent>' 1 plain "${NBSP}${MT}Written."
speak '<silent>' 1 plain "${ZWSP}${MT}Written."
speak '<silent>' 1 plain "\`${MT}code\` first."
speak '<silent>' 1 plain "**${MT}Bold** first."
speak '<silent>' 1 plain "> ${MT}Quoted."
speak 'Bold first.' '' plain "**${MV}Bold** first."
speak '> Quoted.' '' plain "> ${MV}Quoted."
speak '] is a bracket.' '' plain "${MV}] is a bracket."
speak '<silent>' 1 plain "# ${MT}Title"
speak '<silent>' 1 plain "1. ${MT}First"
speak 'Title' '' plain "## ${MV}Title"
speak 'bullet' '' plain "* ${MV}bullet"
speak 'bullet' '' plain "- ${MV}bullet"
# Voice output style: every reply is spoken, except one marked as written.
speak '<silent>' '' voice "${MT}A mutex is a lock."
speak 'A mutex is a lock.' '' voice 'A mutex is a lock.'
speak 'A mutex is a lock.' '' voice "${MV}A mutex is a lock."
# A reply without a marker is spoken as before on a voice turn, markdown or not.
speak 'Summary one two' 1 plain '## Summary
```sh
ls
```
- one
- two'
# The 1200-char cap counts characters, so it never splits a UTF-8 sequence.
LONG=$(awk 'BEGIN { for (i = 0; i < 1300; i++) printf "\303\251" }')
stop 1 plain "$LONG"
[ "$(printf '%s' "$SPOKEN" | LC_ALL=en_US.UTF-8 wc -m | tr -d ' ')" = 1200 ] && printf '%s' "$SPOKEN" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1
ok $? "cap: $(printf '%s' "$SPOKEN" | wc -c) bytes"

# Marker bookkeeping: text drops the flag and logs, voice logs and leaves no marker in the history.
stop 1 plain "${MT}Written reply."
[ ! -f "$T/flags/$SID" ]; ok $? 'model-text kept the voice flag'
grep -q "sid=$SID reply=skip reason=model-text$" "$T/dictation.log"; ok $? 'dictation log lacks reason=model-text'
grep -q "stop-hook reply skip reason=model-text sid=$SID$" "$T/playback.log"; ok $? 'playback log lacks reason=model-text'
stop '' plain "${MV}Spoken reply."
grep -q "sid=$SID reply=speak reason=model-voice$" "$T/dictation.log"; ok $? 'dictation log lacks reason=model-voice'
grep -q "stop-hook reply speak reason=model-voice sid=$SID$" "$T/playback.log"; ok $? 'playback log lacks reason=model-voice'
HTXT=$(ls "$T/hist"/*.txt | sort | tail -n 1)
[ "$(cat "$HTXT")" = 'Spoken reply.' ]; ok $? "history text: $(od -c "$HTXT" | head -n 2)"
grep -q "$MV\|$MT" "$T/hist"/*.txt; [ $? -ne 0 ]; ok $? 'a marker reached the history'

# End to end: a dictated turn whose reply is written stays silent for the notification replies that follow.
submit 'Explain the bug, I would rather read it'
DSID=$SID
speak '<silent>' '' plain "${MT}Here it is in writing." "$DSID"
speak '<silent>' '' plain 'Agent finished.' "$DSID"
# A typed turn whose reply the model marked as spoken: only that reply is spoken.
submit 'What is a mutex? Read it to me.' typed
TSID=$SID
speak 'A lock.' '' plain "${MV}A lock." "$TSID"
speak '<silent>' '' plain 'Agent finished.' "$TSID"

printf 'reply-mode: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
