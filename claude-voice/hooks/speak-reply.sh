#!/bin/sh
# Stop hook: read Claude's final reply aloud when the Voice output style is active, the turn was dictated (flag from
# dictation-turn.sh), or the model marked the reply as spoken on request; a reply marked as written is never spoken.
# Always exits 0 and prints nothing to stdout.
exec >/dev/null 2>&1

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# CFG: shared assets/state dir (tts/, tts-say.pid), fixed to the profile that holds these scripts.
CFG=$(dirname "$SCRIPT_DIR")
# User settings come from the active profile; Claude Code leaves CLAUDE_CONFIG_DIR unset for the default one.
# TTS_USER_SETTINGS overrides the user settings path (testing only).
USER_SETTINGS=${TTS_USER_SETTINGS:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json}

command -v jq || exit 0
INPUT=$(cat)
CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty')
MSG=$(printf '%s' "$INPUT" | jq -r '.last_assistant_message // empty')
[ -n "$MSG" ] || exit 0

# Precedence: project local > project shared > user. First file that sets outputStyle wins.
STYLE=
for f in "$CWD/.claude/settings.local.json" "$CWD/.claude/settings.json" "$USER_SETTINGS"; do
  [ -n "$CWD" ] || [ "$f" = "$USER_SETTINGS" ] || continue
  [ -f "$f" ] || continue
  s=$(jq -r '.outputStyle // empty' "$f" 2>/dev/null)
  if [ -n "$s" ]; then STYLE=$s; break; fi
done
# A dictated turn (flag written by dictation-turn.sh) also speaks. The flag is not consumed: every Stop speaks, including
# turns triggered by agent or task notifications (no UserPromptSubmit), until dictation-turn.sh removes it on a typed prompt
# or a reply marked as written arrives (below).
FLAGS=${TTS_FLAG_DIR:-$CFG/tts-voice-turn}
find "$FLAGS" -type f -mtime +1 -delete 2>/dev/null
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' | tr -cd 'A-Za-z0-9_-')
FLAG=
if [ -n "$SID" ] && [ -f "$FLAGS/$SID" ]; then FLAG=1; fi
# Reply-mode marker the model puts first when the user asked for it (see dictation-turn.sh): U+2063 = written reply on a
# dictated turn, U+2064 = spoken reply on a typed turn. Matched as UTF-8 bytes; a copy still in its sample brackets counts.
# MPFX is what may come before it: whitespace, BOM, NBSP, NNBSP, zero-width chars, and the start of code, bold, a quote,
# a heading or a list item.
MPFX='(?:\s|\xef\xbb\xbf|\xc2\xa0|\xe2\x80[\x8b-\x8d\xaf]|\xe2\x81\xa0|`|\*\*|>|#+[ \t]|[-*+][ \t]|\d+[.)][ \t])*'
MARK=$(printf '%s' "$MSG" | PFX=$MPFX LC_ALL=C perl -0777 -ne 'print /\A$ENV{PFX}\[?\xe2\x81([\xa3\xa4])/ ? ($1 eq "\xa3" ? "text" : "voice") : ""')
log_mode() {  # action reason: the model's choice, in the dictation log and the playback log
  DLOG=${TTS_DICTATION_LOG:-$CFG/tts/dictation-turn.log}
  [ -w "$(dirname "$DLOG")" ] && printf '%s sid=%s reply=%s reason=%s\n' "${TTS_NOW:-$(date +%s)}" "$SID" "$1" "$2" >> "$DLOG"
  TTSD=${TTS_DIR:-$CFG/tts}
  [ -x "$TTSD/bin/tts-log" ] && "$TTSD/bin/tts-log" "${TTS_PLAYBACK_LOG:-$TTSD/playback.log}" stop-hook "reply $1 reason=$2 sid=$SID"
}
VSTYLE=
[ "$(printf '%s' "$STYLE" | tr '[:upper:]' '[:lower:]')" = voice ] && VSTYLE=1
if [ "$MARK" = text ]; then
  # Dropping the flag keeps later replies of this turn (agent or task notifications) silent too. Under the Voice output style
  # only this reply is skipped.
  if [ -n "$FLAG" ] || [ -n "$VSTYLE" ]; then log_mode skip model-text; fi
  rm -f "$FLAGS/$SID"
  exit 0
fi
if [ -z "$FLAG" ] && [ -z "$VSTYLE" ]; then
  [ "$MARK" = voice ] || exit 0
  log_mode speak model-voice
fi

TEXT=$(printf '%s\n' "$MSG" | PFX=$MPFX LC_ALL=C perl -0777 -pe 's/\A($ENV{PFX})(?:\[\xe2\x81[\xa3\xa4]\]?|\xe2\x81[\xa3\xa4])/$1/; s/\xe2\x81[\xa3\xa4]//g' | awk '
  /^[ \t]*(```|~~~)/ { fence = !fence; next }
  fence { next }
  { print }
' | sed -E \
  -e 's/`//g' \
  -e 's/!?\[([^]]*)\]\([^)]*\)/\1/g' \
  -e 's/^[[:blank:]]*#+[[:blank:]]*//' \
  -e 's/^[[:blank:]]*([-*+]|[0-9]+[.)])[[:blank:]]+//' \
  -e 's/[*_#|]//g' \
  | tr '\n\t' '  ' | tr -s ' ' | sed -E 's/^ +//; s/ +$//' | LC_ALL=en_US.UTF-8 cut -c1-1200)
[ -n "$TEXT" ] || exit 0

# History: last 10 spoken replies, newest has the highest counter. Each has a sidecar NNNNNNNNNN.json (time, project, title,
# prompt, kind, agent) for the menu bar "Recent" list: context from dictation-turn.sh's <sid>.ctx; kind is "agent" when the
# last non-user turn (<sid>.agent) is newer than the last user prompt (<sid>.last). Entries without a sidecar stay valid.
HIST=${TTS_HISTORY_DIR:-$CFG/tts-history}
CTX='{}'; NEW=; TITLE=
if mkdir -p "$HIST"; then
  LAST=$(ls "$HIST" | grep -E '^[0-9]{10}\.txt$' | sort | tail -n 1 | sed -E 's/\.txt$//; s/^0+//')
  NEW=$(printf '%010d' $(( ${LAST:-0} + 1 )))
  KIND=reply; ADESC=; CTX='{}'
  if [ -n "$SID" ]; then
    [ -r "$FLAGS/$SID.ctx" ] && CTX=$(cat "$FLAGS/$SID.ctx")
    AT=0; UT=0
    [ -r "$FLAGS/$SID.agent" ] && IFS=$(printf '\t') read -r AT ADESC < "$FLAGS/$SID.agent"
    [ -r "$FLAGS/$SID.last" ] && read -r UT < "$FLAGS/$SID.last"
    case "$AT" in *[!0-9]*|'') AT=0 ;; esac
    case "$UT" in *[!0-9]*|'') UT=0 ;; esac
    [ "$AT" -gt "$UT" ] && KIND=agent
  fi
  [ "$KIND" = agent ] || ADESC=
  # Fresher than the title saved at prompt time: Claude Code writes the session title into the transcript after the first turn.
  TITLE=
  TPATH=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty')
  [ -r "$TPATH" ] && TITLE=$(tail -c 2000000 "$TPATH" | grep -aE '"type":"(ai|custom)-title"' | tail -n 1 | jq -r '(.customTitle // .aiTitle // "") | .[0:100]')
  # Written back so dictation-turn.sh carries it into the next prompt's context file.
  [ -n "$TITLE" ] && [ -f "$FLAGS/$SID.ctx" ] && printf '%s' "$CTX" | jq -c --arg t "$TITLE" '.title = $t' > "$FLAGS/$SID.ctx.s$$" && mv "$FLAGS/$SID.ctx.s$$" "$FLAGS/$SID.ctx" || rm -f "$FLAGS/$SID.ctx.s$$"
  TMPJ=$(mktemp "$HIST/.tmp.XXXXXX") && printf '%s' "$CTX" | jq -c --arg cwd "$CWD" --arg kind "$KIND" --arg agent "$ADESC" --arg title "$TITLE" --arg sid "$SID" --argjson now "${TTS_NOW:-$(date +%s)}" \
    '{time: $now, project: (if $cwd != "" then ($cwd | sub("/+$"; "") | split("/") | last // "") else (.project // "") end),
      title: (if $title != "" then $title else (.title // "") end), prompt: (.prompt // ""), kind: $kind, agent: $agent, sid: $sid}' > "$TMPJ" && mv "$TMPJ" "$HIST/$NEW.json" || rm -f "$TMPJ"
  TMPH=$(mktemp "$HIST/.tmp.XXXXXX") && printf '%s' "$TEXT" > "$TMPH" && mv "$TMPH" "$HIST/$NEW.txt" || rm -f "$TMPH"
  ls "$HIST" | grep -E '^[0-9]{10}\.txt$' | sort -r | tail -n +11 | while IFS= read -r old; do rm -f "$HIST/$old" "$HIST/${old%.txt}.json"; done
fi

# Source label (announcement and menu bar): the project, or the first 4 words of the session title when another session of the same
# project spoke within TTS_LABEL_WINDOW seconds (default 3600; found through the "sid" of the last 10 history sidecars) or the project is unknown.
PROJ=
[ -n "$CWD" ] && PROJ=$(printf '%s' "$CWD" | sed -E 's#/+$##; s#.*/##')
[ -n "$PROJ" ] || PROJ=$(printf '%s' "$CTX" | jq -r '.project // empty')
AMBIG=
if [ -n "$SID" ] && [ -n "$PROJ" ] && [ -n "$NEW" ]; then
  AMBIG=$( (cd "$HIST" && ls | grep -E '^[0-9]{10}\.json$' | grep -v "^$NEW" | sort -r | head -n 10 | xargs cat) 2>/dev/null \
    | jq -s --arg p "$PROJ" --arg sid "$SID" --argjson floor "$(( ${TTS_NOW:-$(date +%s)} - ${TTS_LABEL_WINDOW:-3600} ))" \
      'any(.[]; .project == $p and (.sid // "") != "" and .sid != $sid and (.time // 0) >= $floor)' 2>/dev/null)
fi
LABEL=$PROJ
if [ -z "$LABEL" ] || [ "$AMBIG" = true ]; then
  [ -n "$TITLE" ] || TITLE=$(printf '%s' "$CTX" | jq -r '.title // empty')
  SHORT=$(printf '%s' "$TITLE" | tr '[:cntrl:]' ' ' | awk '{ n = NF < 4 ? NF : 4; for (i = 1; i <= n; i++) printf "%s%s", $i, (i < n ? " " : "") }' \
    | LC_ALL=en_US.UTF-8 sed -E 's/^["“”«»]+//; s/[[:punct:]“”«»]+$//; s/ +$//' | awk '{ n = gsub(/"/, "&"); if (n % 2) gsub(/"/, ""); print }')
  [ -n "$SHORT" ] && LABEL=$SHORT
fi

printf '%s' "$TEXT" > "$CFG/.tts-text.$$" && TTS_SRC_SID=$SID TTS_SRC_LABEL=$LABEL "$SCRIPT_DIR/tts-start.sh" "$CFG/.tts-text.$$"
rm -f "$CFG/.tts-text.$$"
exit 0
