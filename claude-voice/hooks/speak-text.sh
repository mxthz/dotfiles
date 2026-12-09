#!/bin/sh
# Reads text aloud on request: speak-text.sh < text. Empty or absent stdin falls back to the clipboard.
# Toggle: when speech is already playing or queued it only stops it; SPEAK_TEXT_NO_TOGGLE=1 skips that and always stops current speech and speaks the given text. Does not touch tts-history. Prints nothing; exits 1 with one stderr line when there is nothing to read.
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
export LC_ALL=en_US.UTF-8
MAX=${SPEAK_TEXT_MAX:-3000}
# Invocation log, capped at ~64 KB (one old copy kept); lets the user see whether a Service/hotkey reached the script.
LOG=${SPEAK_TEXT_LOG:-$(dirname "$SCRIPT_DIR")/tts/speak-text.log}
speak_log() {
  { [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 65536 ] && mv -f "$LOG" "$LOG.1"
    printf '%s len=%s source=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >> "$LOG"; } 2>/dev/null
  return 0
}

# Toggle: speech playing or queued means stop it and read nothing. Pruning first keeps dead tickets from counting as playing.
CFG=$(dirname "$SCRIPT_DIR")
. "$SCRIPT_DIR/tts-queue.sh"
BUSY=
if [ -z "$SPEAK_TEXT_NO_TOGGLE" ] && tts_lock; then
  tts_prune
  for _t in "$QDIR"/[0-9]*; do [ -f "$_t" ] && BUSY=1; done
  tts_unlock
fi
if [ -n "$BUSY" ]; then
  [ -t 0 ] || cat >/dev/null 2>&1
  speak_log 0 toggle-stop
  "$SCRIPT_DIR/stop-speech.sh"
  exit 0
fi

# A service may run without a stdin; only read a pipe or file, never a terminal.
TEXT=
if [ ! -t 0 ]; then TEXT=$(cat 2>/dev/null); fi
CLEAN=$(printf '%s' "$TEXT" | tr -s '[:space:]' ' ' | sed -E 's/^ +//; s/ +$//')
SRC=stdin
if [ -z "$CLEAN" ]; then
  SRC=clipboard
  CLEAN=$(pbpaste 2>/dev/null | tr -s '[:space:]' ' ' | sed -E 's/^ +//; s/ +$//')
fi
speak_log ${#CLEAN} "$SRC"
[ -n "$CLEAN" ] || { echo "speak-text: nothing to read (no selection, empty clipboard)" >&2; exit 1; }
CLEAN=$(printf '%s' "$CLEAN" | cut -c1-"$MAX")

TMP=$(mktemp "${TMPDIR:-/tmp}/speak-text.XXXXXX") || { echo "speak-text: cannot create temp file" >&2; exit 1; }
trap 'rm -f "$TMP"' EXIT
printf '%s\n' "$CLEAN" > "$TMP"
"$SCRIPT_DIR/stop-speech.sh"
TTS_SRC_SID= TTS_SRC_LABEL=selection "$SCRIPT_DIR/tts-start.sh" "$TMP" || { echo "speak-text: playback unavailable" >&2; exit 1; }
exit 0
