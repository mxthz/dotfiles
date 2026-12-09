#!/bin/sh
# Stop hook: read Claude's final reply aloud when the Voice output style is active.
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
# turns triggered by agent or task notifications (no UserPromptSubmit), until dictation-turn.sh removes it on a typed prompt.
FLAGS=${TTS_FLAG_DIR:-$CFG/tts-voice-turn}
find "$FLAGS" -type f -mtime +1 -delete 2>/dev/null
SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' | tr -cd 'A-Za-z0-9_-')
FLAG=
if [ -n "$SID" ] && [ -f "$FLAGS/$SID" ]; then FLAG=1; fi
if [ -z "$FLAG" ] && [ "$(printf '%s' "$STYLE" | tr '[:upper:]' '[:lower:]')" != "voice" ]; then exit 0; fi

TEXT=$(printf '%s\n' "$MSG" | awk '
  /^[ \t]*(```|~~~)/ { fence = !fence; next }
  fence { next }
  { print }
' | sed -E \
  -e 's/`//g' \
  -e 's/!?\[([^]]*)\]\([^)]*\)/\1/g' \
  -e 's/^[ \t]*#+[ \t]*//' \
  -e 's/^[ \t]*([-*+]|[0-9]+[.)])[ \t]+//' \
  -e 's/[*_#|]//g' \
  | tr '\n\t' '  ' | tr -s ' ' | sed -E 's/^ +//; s/ +$//' | cut -c1-1200)
[ -n "$TEXT" ] || exit 0

# History: last 10 spoken replies, newest has the highest counter.
HIST=${TTS_HISTORY_DIR:-$CFG/tts-history}
if mkdir -p "$HIST"; then
  LAST=$(ls "$HIST" | grep -E '^[0-9]{10}\.txt$' | sort | tail -n 1 | sed -E 's/\.txt$//; s/^0+//')
  NEW=$(printf '%010d' $(( ${LAST:-0} + 1 )))
  TMPH=$(mktemp "$HIST/.tmp.XXXXXX") && printf '%s' "$TEXT" > "$TMPH" && mv "$TMPH" "$HIST/$NEW.txt" || rm -f "$TMPH"
  ls "$HIST" | grep -E '^[0-9]{10}\.txt$' | sort -r | tail -n +11 | while IFS= read -r old; do rm -f "$HIST/$old"; done
fi

printf '%s' "$TEXT" > "$CFG/.tts-text.$$" && "$SCRIPT_DIR/tts-start.sh" "$CFG/.tts-text.$$"
rm -f "$CFG/.tts-text.$$"
exit 0
