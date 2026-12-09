#!/bin/sh
# Queues a tts-play.sh player, detached in its own process group, for the text in file $1.
# It plays after every earlier queued reply (tickets in tts-queue/).
# Prints nothing; exits 1 when TTS assets are missing, 0 once playback has started.
exec >/dev/null 2>&1
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CFG=$(dirname "$SCRIPT_DIR")
PIDFILE=$CFG/tts-say.pid
TEXTFILE=$1
[ -s "$TEXTFILE" ] || exit 1

TTS_DIR=${TTS_DIR:-$CFG/tts}
KOKO_BIN=${KOKO_BIN:-$TTS_DIR/bin/koko}
export TTS_DIR KOKO_BIN
[ -x "$KOKO_BIN" ] && [ -f "$TTS_DIR/kokoro-v1.0.int8.onnx" ] && [ -f "$TTS_DIR/voices-v1.0.bin" ] || exit 1

# tts-voice names a Kokoro voice (am_eric, bm_george, ...). French replies switch to ff_siwis in tts-play.sh (override: tts-voice-fr).
VOICE=am_eric
if [ -f "$CFG/tts-voice" ]; then
  PIN=$(head -n 1 "$CFG/tts-voice" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  if printf '%s' "$PIN" | grep -Eq '^[a-z]{2}_[a-z]+$'; then VOICE=$PIN; fi
fi

. "$SCRIPT_DIR/tts-queue.sh"
tts_lock
trap tts_unlock EXIT
tts_prune
LAST=
for t in "$QDIR"/[0-9]*; do [ -f "$t" ] && LAST=${t##*/}; done
# A pause left behind with nothing queued (e.g. the paused player was killed) must not make this reply start paused.
[ -z "$LAST" ] && rm -f "$PAUSEFILE"
TICKET=$QDIR/$(printf '%010d' $(( $(printf '%s' "${LAST:-0}" | sed -E 's/^0+//; s/^$/0/') + 1 )))
: > "$TICKET" || exit 1

WORK=$(mktemp -d "$CFG/tts-work.XXXXXX") || { rm -f "$TICKET"; exit 1; }
cp "$TEXTFILE" "$WORK/text" || { rm -rf "$WORK"; rm -f "$TICKET"; exit 1; }
# Job control gives the player its own process group, so stop-speech.sh can kill synthesis and playback together.
set -m
nohup "$SCRIPT_DIR/tts-play.sh" "$WORK/text" "$VOICE" "$WORK" "$TICKET" </dev/null >/dev/null 2>&1 &
PG=$!
printf '%s\n%s\n' "$PG" "$WORK" > "$TICKET.tmp" && mv "$TICKET.tmp" "$TICKET"
printf '%s\n%s\n' "$PG" "$WORK" > "$PIDFILE"
exit 0
