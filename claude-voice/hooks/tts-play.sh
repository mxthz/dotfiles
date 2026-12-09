#!/bin/sh
# Kokoro player, run as its own process group by speak-reply.sh.
# Usage: tts-play.sh TEXTFILE VOICE WORKDIR [TICKET]. Synthesis starts at once; playback waits until TICKET is the lowest in tts-queue/.
# Synthesizes sentence by sentence (producer) while one tts-player process plays the wavs back to back (consumer); without tts-player it falls back to afplay launches.
exec >/dev/null 2>&1
TEXTFILE=$1; VOICE=$2; WORK=$3; TICKET=$4
HERE=$(cd "$(dirname "$0")" && pwd)
CFG=$(dirname "$HERE")
. "$HERE/tts-queue.sh"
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
    while :; do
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
      # A paused queue is kept: dictating while paused must not wipe the paused replies. --watch fires once, so re-arm it (it waits for the mic to go idle first) or dictation after the resume would no longer stop speech.
      [ -f "$PAUSEFILE" ] || break
      tlog "mic-watcher fired while paused: queue kept, re-arming"
      sleep 0.2
    done
    trap "" TERM
    tlog "mic-watcher fired (input device running): calling stop-speech"
    "$HERE/stop-speech.sh"
  ) &
  WATCH=$!
fi

# Language is decided once per reply from the whole text, so the voice never flips mid-reply. French needs clear dominance: English with a French name or quote stays English.
# tts-voice-fr (or TTS_FR_VOICE) overrides the French voice. koko lang must be `fr`: `fr-fr` produces silence.
FR_VOICE=${TTS_FR_VOICE:-}
if [ -z "$FR_VOICE" ] && [ -f "$CFG/tts-voice-fr" ]; then
  FR_VOICE=$(head -n 1 "$CFG/tts-voice-fr" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
fi
printf '%s' "$FR_VOICE" | grep -Eq '^[a-z]{2}_[a-z]+$' || FR_VOICE=ff_siwis
# Words, not characters: accented words count once each and at most 2 in total, so an English text with a few borrowed words (cafe, resume) is not pulled to French. Apostrophes are normalized and typographic quotes dropped so "c'est" and "j'ai" match with either apostrophe.
# French also wins on a short reply with no English function word at all and at least 2 French points (e.g. "C'est fait.").
# WEAK words (a plus en la du ce se ne ou mon un) are also English words or common in English text: they count as points but never suffice, so both rules also need one STRONG point (a non-weak French word or an accented word).
FR_SCORE=$(tr '[:upper:]' '[:lower:]' < "$TEXTFILE" | LC_ALL=C sed -E "s/’|‘/'/g; s/“|”|«|»|—|–|…/ /g" | LC_ALL=C tr -c "a-z'\200-\377" '\n' | LC_ALL=C awk '
  BEGIN {
    n = split("le la les des une un est et je il elle vous nous pour avec dans pas que qui sur ce cette du au aux sont ont mais ou par ne se ses mon voici en a plus fait tout c'"'"'est j'"'"'ai", f, " ")
    for (i = 1; i <= n; i++) fr[f[i]] = 1
    n = split("a plus en la du ce se ne ou mon un", w, " ")
    for (i = 1; i <= n; i++) weak[w[i]] = 1
    n = split("the of and to is in that it for with are this you not be on as at by from have was but or an we they will can your i it'"'"'s i'"'"'m", e, " ")
    for (i = 1; i <= n; i++) en[e[i]] = 1
  }
  { if ($0 in fr) { F++; if (!($0 in weak)) S++ } else if ($0 in en) E++; else if ($0 ~ /é|è|ê|à|ç|ù|â|î|ô|û|œ|ï|ë|ü/) A++ }
  END { if (A > 2) A = 2; printf "%d %d %d", F + A, E, S + A }')
FR_N=${FR_SCORE%% *}; REST=${FR_SCORE#* }; EN_N=${REST%% *}; FR_S=${REST##* }
LANG_DET=other
if [ "$FR_S" -ge 1 ] && { { [ "$FR_N" -ge 4 ] && [ "$FR_N" -ge $((EN_N * 3)) ]; } || { [ "$EN_N" -eq 0 ] && [ "$FR_N" -ge 2 ]; }; }; then LANG_DET=fr; VOICE=$FR_VOICE; fi

case $VOICE in
  ff_*) LAN=fr ;;
  bf_*|bm_*) LAN=en-gb ;;
  *) LAN=en-us ;;
esac

# One sentence per line.
sed -E 's/([.!?]+["'"'"')]*)[[:space:]]+/\1\
/g' "$TEXTFILE" | grep -v '^[[:space:]]*$' > "$WORK/sent"
# LC_ALL=C: awk splits on bytes whatever the user's locale. A long second sentence behind a short first one is cut at its first comma/semicolon/colon, so the part that plays right after sentence 1 is ready in time. Cut points are listed in $WORK/soft: their wav gets the short pause (SOFT_TAIL in tts-trim.py).
LC_ALL=C awk -v SHORT="${TTS_SHORT_FIRST:-45}" -v LONG="${TTS_LONG_SECOND:-70}" -v MINC="${TTS_MIN_CHUNK:-20}" -v SOFT="$WORK/soft" '
  NR == 2 && length(prev) < SHORT && length($0) > LONG && match(substr($0, MINC), /[,;:] | (and|but|which|because|while|then|so) /) {
    k = MINC - 1 + RSTART
    if (substr($0, k, 1) ~ /[,;:]/) { c1 = substr($0, 1, k); c2 = substr($0, k + 2) }
    else { c1 = substr($0, 1, k - 1); c2 = substr($0, k + 1) }
    print c1; print c2; print NR > SOFT; next
  }
  { prev = $0; print }
' "$WORK/sent" > "$WORK/lines.new" && mv "$WORK/lines.new" "$WORK/lines" || { rm -f "$WORK/lines.new" "$WORK/soft"; cp "$WORK/sent" "$WORK/lines"; }
N=$(wc -l < "$WORK/lines" | tr -d ' ')
tlog "reply start sentences=$N voice=$VOICE lang=$LAN detect=$LANG_DET fr=$FR_N en=$EN_N strong=$FR_S pid=$$ work=${WORK##*/}"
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
  # Paused queue: the player starts paused when the pause file exists (-p), checked after it has blocked SIGUSR1/2. Until then the signals are ignored (inherited across exec) so an early one does not kill it; such a signal is lost, but pause and resume change the flag file before signalling, so the file check covers it.
  PFLAG=; [ -n "$TICKET" ] && PFLAG=$PAUSEFILE
  ( trap '' USR1 USR2; exec 3>&-; exec "$PLAYER" ${PFLAG:+-p "$PFLAG"} ${TTS_PLAYER_VOL:+-v "$TTS_PLAYER_VOL"} -l "$PLOG" -i "$RID" < "$WORK/fifo" ) &
  PLAYPID=$!
  printf '%s\n' "$PLAYPID" > "$WORK/player.pid" 2>/dev/null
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
