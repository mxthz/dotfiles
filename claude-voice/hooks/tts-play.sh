#!/bin/sh
# Kokoro player, run as its own process group by speak-reply.sh.
# Usage: tts-play.sh TEXTFILE VOICE WORKDIR [TICKET]. Synthesis starts at once; playback waits until TICKET is the lowest in tts-queue/.
# Synthesizes sentence by sentence (producer) while one tts-player process plays the wavs back to back (consumer); without tts-player it falls back to afplay launches.
exec >/dev/null 2>&1
TEXTFILE=$1; VOICE=$2; WORK=$3; TICKET=$4
HERE=$(cd "$(dirname "$0")" && pwd)
TTS=${TTS_DIR:-$(cd "$(dirname "$0")/.." && pwd)/tts}
KOKO=${KOKO_BIN:-$TTS/bin/koko}
PLAYER=${TTS_PLAYER_BIN:-$TTS/bin/tts-player}
AFPLAY=${TTS_AFPLAY:-afplay}
PLAYPID=
# Diagnostic trail shared by every reply (tts-log rotates it at ~1 MB). Never prints, never fails the reply.
PLOG=${TTS_PLAYBACK_LOG:-$TTS/playback.log}
LOGBIN=$TTS/bin/tts-log
RID=${TICKET##*/}; [ -n "$RID" ] || RID=${WORK##*/}
ENDED=
tlog() { [ -x "$LOGBIN" ] && "$LOGBIN" "$PLOG" "$RID" "$@" >/dev/null 2>&1; return 0; }
# koko bakes in the espeak-ng data path of its build dir; without this override phonemization fails and it outputs a buzz.
export PIPER_ESPEAKNG_DATA_DIRECTORY=$TTS
trap 'ENDED=1; tlog "end reason=TERM (stop-speech or kill)"; rm -rf "$WORK"; [ -n "$TICKET" ] && rm -f "$TICKET"; exit 0' TERM
trap 'ENDED=1; tlog "end reason=INT"; rm -rf "$WORK"; [ -n "$TICKET" ] && rm -f "$TICKET"; exit 0' INT
trap 'ENDED=1; tlog "end reason=HUP"; rm -rf "$WORK"; [ -n "$TICKET" ] && rm -f "$TICKET"; exit 0' HUP
trap 'RC=$?; [ -z "$ENDED" ] && tlog "end reason=exit-trap rc=$RC"; [ -n "$WATCH" ] && kill "$WATCH" 2>/dev/null; MP=$(cat "$WORK/mic.pid" 2>/dev/null); [ -n "$MP" ] && kill "$MP" 2>/dev/null; rm -rf "$WORK"; [ -n "$TICKET" ] && rm -f "$TICKET"; [ -n "$WATCH" ] && kill "$WATCH" 2>/dev/null; [ -n "$PLAYPID" ] && kill "$PLAYPID" 2>/dev/null' EXIT

# Dictation guard: stop speaking once the default input device starts running (hold-Space voice mode).
# --watch arms only after the mic was seen idle, so an already-open call does not mute speech; a missing or failing helper (rc 2) never stops anything. TERM is ignored here so stop-speech.sh survives its own group kill and removes the PID file.
MICBIN=$TTS/bin/mic-running
WATCH=
# mic-running's own parent-death check is not relied on (its parent is this subshell, not tts-play.sh). The subshell supervises it: TERM kills it, and a poller kills it once the main script's pid is gone, so even kill -9 of tts-play.sh leaves nothing behind. Its pid goes to $WORK/mic.pid so the EXIT trap can kill it directly.
MAIN=$$
if [ -x "$MICBIN" ]; then
  (
    trap 'kill "$M" "$P" 2>/dev/null; exit 0' TERM INT HUP
    "$MICBIN" --watch &
    M=$!
    printf '%s\n' "$M" > "$WORK/mic.pid" 2>/dev/null
    (
      while kill -0 "$M" 2>/dev/null; do
        kill -0 "$MAIN" 2>/dev/null || { kill "$M" 2>/dev/null; exit 0; }
        sleep 0.1
      done
    ) &
    P=$!
    wait "$M"; RC=$?
    kill "$P" 2>/dev/null
    [ "$RC" -eq 0 ] || exit 0
    trap "" TERM
    tlog "mic-watcher fired (input device running): calling stop-speech"
    "$HERE/stop-speech.sh"
  ) &
  WATCH=$!
fi

case $VOICE in
  ff_*) LAN=fr-fr ;;
  bf_*|bm_*) LAN=en-gb ;;
  *) LAN=en-us ;;
esac

# One sentence per line.
sed -E 's/([.!?]+["'"'"')]*)[[:space:]]+/\1\
/g' "$TEXTFILE" | grep -v '^[[:space:]]*$' > "$WORK/sent"
# A long second sentence behind a short first one is cut at its first comma/semicolon/colon, so the part that plays right after sentence 1 is ready in time. Cut points are listed in $WORK/soft: their wav gets the short pause (SOFT_TAIL in tts-trim.py).
awk -v SHORT="${TTS_SHORT_FIRST:-45}" -v LONG="${TTS_LONG_SECOND:-70}" -v MINC="${TTS_MIN_CHUNK:-20}" -v SOFT="$WORK/soft" '
  NR == 2 && length(prev) < SHORT && length($0) > LONG && match(substr($0, MINC), /[,;:] | (and|but|which|because|while|then|so) /) {
    k = MINC - 1 + RSTART
    if (substr($0, k, 1) ~ /[,;:]/) { c1 = substr($0, 1, k); c2 = substr($0, k + 2) }
    else { c1 = substr($0, 1, k - 1); c2 = substr($0, k + 1) }
    print c1; print c2; print NR > SOFT; next
  }
  { prev = $0; print }
' "$WORK/sent" > "$WORK/lines"
N=$(wc -l < "$WORK/lines" | tr -d ' ')
tlog "reply start sentences=$N voice=$VOICE pid=$$ work=${WORK##*/}"
tlog "split $(awk '{ printf "%ss%d=\"%.40s\"", (NR > 1 ? " | " : ""), NR, $0 }' "$WORK/lines")"

# One synthesis job: koko, trim, publish s$1.wav. The feed loop below plays strictly in order, so jobs may finish out of order.
synth() {
  i=$1; line=$2
  tlog "koko start s$i"
  "$KOKO" -l "$LAN" -m "$TTS/kokoro-v1.0.int8.onnx" -d "$TTS/voices-v1.0.bin" -s "$VOICE" --mono \
    text "$line" -o "$WORK/p$i.wav" </dev/null
  KRC=$?
  tlog "koko end s$i rc=$KRC" "%wav:$WORK/p$i.wav"
  # Trimming is best effort; an untrimmed file still plays.
  if [ -s "$WORK/p$i.wav" ]; then
    TRIM=py
    /usr/bin/python3 -I "$HERE/tts-trim.py" "$WORK/p$i.wav" "$WORK/t$i.wav" $SOFTARG 2>/dev/null || { TRIM=cp-fallback; cp "$WORK/p$i.wav" "$WORK/t$i.wav"; }
    tlog "trim end s$i via=$TRIM" "%wav:$WORK/t$i.wav"
    mv "$WORK/t$i.wav" "$WORK/s$i.wav" 2>/dev/null || { tlog "mv failed s$i: empty placeholder"; : > "$WORK/s$i.wav"; }
  else
    tlog "koko output empty/missing s$i: empty placeholder"
    : > "$WORK/s$i.wav"
  fi
}

# Producer: up to JOBS koko processes at once (TTS_JOBS overrides; they scale across cores), started in sentence order. Stopping kills the whole process group, so extra koko processes die with it.
(
  # Sentence 1 and the part after it are synthesized together only when sentence 1 is short enough to run dry before sentence 2 is ready; two koko processes slow each other a little, which would delay a long first sentence.
  JOBS=${TTS_JOBS:-}
  if [ -z "$JOBS" ]; then
    JOBS=1; [ "$(head -n 1 "$WORK/lines" | wc -m)" -le "${TTS_SHORT_FIRST:-45}" ] && JOBS=2
  fi
  case $JOBS in ''|*[!0-9]*|0) JOBS=1 ;; esac
  i=0; PIDS=
  while IFS= read -r line; do
    i=$((i+1))
    while :; do
      LIVE=; C=0
      for p in $PIDS; do kill -0 "$p" 2>/dev/null && { LIVE="$LIVE $p"; C=$((C+1)); }; done
      PIDS=$LIVE
      [ "$C" -lt "$JOBS" ] && break
      sleep 0.05
    done
    SOFTARG=; grep -qx "$i" "$WORK/soft" 2>/dev/null && SOFTARG=soft
    synth "$i" "$line" &
    PIDS="$PIDS $!"
  done < "$WORK/lines"
  wait
) &
PROD=$!

# Turn: wait until our ticket is the lowest. A vanished ticket means we were stopped; dead earlier players are pruned.
if [ -n "$TICKET" ]; then
  CFG=$(dirname "$HERE")
  . "$HERE/tts-queue.sh"
  tlog "waiting for turn"
  while :; do
    [ -f "$TICKET" ] || { tlog "ticket vanished while waiting its turn: exiting"; exit 0; }
    HEAD=
    for t in "$QDIR"/[0-9]*; do [ -f "$t" ] && { HEAD=$t; break; }; done
    [ "$HEAD" = "$TICKET" ] && break
    [ -n "$HEAD" ] && tts_ticket_dead "$HEAD" && tts_prune
    sleep 0.05
  done
  tlog "turn reached"
fi

# Preferred path: one persistent tts-player per reply, fed each wav path as soon as it exists. A tts-player that is missing or dies falls back to afplay for the remaining sentences.
if [ -x "$PLAYER" ] && mkfifo "$WORK/fifo" 2>/dev/null; then
  # Opened read-write so neither end blocks; closing fd 3 later gives the player its EOF.
  exec 3<>"$WORK/fifo"
  "$PLAYER" ${TTS_PLAYER_VOL:+-v "$TTS_PLAYER_VOL"} -l "$PLOG" -i "$RID" < "$WORK/fifo" 3>&- &
  PLAYPID=$!
  tlog "player launched pid=$PLAYPID"
else
  tlog "no tts-player (missing or mkfifo failed): afplay fallback"
fi

# Waits for each sentence as long as the producer lives (a fixed timeout dropped slow first sentences, e.g. cold model start behind another reply).
# Fallback: one afplay launch costs ~0.85 s of dead air on top of the audio, so every sentence that is already synthesised joins the next launch.
i=1
while [ "$i" -le "$N" ]; do
  while [ ! -f "$WORK/s$i.wav" ] && kill -0 "$PROD" 2>/dev/null; do sleep 0.05; done
  if [ -n "$PLAYPID" ] && ! kill -0 "$PLAYPID" 2>/dev/null; then tlog "player pid=$PLAYPID is gone before s$i: afplay fallback"; PLAYPID=; exec 3>&-; fi
  if [ -s "$WORK/s$i.wav" ] && [ -n "$PLAYPID" ]; then
    printf '%s\n' "$WORK/s$i.wav" >&3
    tlog "feed fed s$i" "%wav:$WORK/s$i.wav"
    i=$((i+1))
  elif [ -s "$WORK/s$i.wav" ]; then
    j=$((i+1)); set -- "$WORK/s$i.wav"
    while [ "$j" -le "$N" ] && [ -s "$WORK/s$j.wav" ]; do set -- "$@" "$WORK/s$j.wav"; j=$((j+1)); done
    tlog "feed afplay s$i..s$((j-1))"
    if [ "$#" -gt 1 ] && /usr/bin/python3 -I "$HERE/tts-join.py" "$WORK/g$i.wav" "$@" 2>/dev/null; then
      $AFPLAY "$WORK/g$i.wav"
    else
      for f in "$@"; do $AFPLAY "$f"; done
    fi
    rm -f "$WORK/g$i.wav"
    k=$i; while [ "$k" -lt "$j" ]; do rm -f "$WORK/s$k.wav"; k=$((k+1)); done
    i=$j
  else
    if [ -f "$WORK/s$i.wav" ]; then tlog "feed skipped s$i reason=empty file"; else tlog "feed skipped s$i reason=file missing, producer gone"; fi
    rm -f "$WORK/s$i.wav"
    i=$((i+1))
  fi
done
tlog "feed loop done"
if [ -n "$PLAYPID" ]; then exec 3>&-; wait "$PLAYPID"; PRC=$?; tlog "player exited status=$PRC"; PLAYPID=; fi
wait "$PROD"; tlog "producer exited status=$?"
ENDED=1; tlog "end reason=natural"
