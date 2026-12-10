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
# Source of the reply (tts-start.sh writes $WORK/src: session id, label). last-sid in the queue dir remembers the session of the last Claude reply that fed audio; it is written at that first feed and its mtime is refreshed when the reply ends.
SRC_SID=$(sed -n 1p "$WORK/src" 2>/dev/null); SRC_LABEL=$(sed -n 2p "$WORK/src" 2>/dev/null)
LASTSID=$QDIR/last-sid; SID_SET=
sid_write() { [ -n "$SRC_SID" ] && [ -z "$SID_SET" ] && printf '%s\n' "$SRC_SID" > "$LASTSID.tmp" && mv "$LASTSID.tmp" "$LASTSID" && SID_SET=1; return 0; }
ANNPID=
# The announcement job is a subshell with koko or the trimmer below it: take the children first, since they are re-parented once the subshell dies.
kill_ann() { [ -n "$ANNPID" ] && { _c=$(pgrep -P "$ANNPID" 2>/dev/null); kill "$ANNPID" $_c 2>/dev/null; }; ANNPID=; return 0; }
sid_touch() { [ -n "$SID_SET" ] && [ "$(cat "$LASTSID" 2>/dev/null)" = "$SRC_SID" ] && touch "$LASTSID"; return 0; }
# koko bakes in the espeak-ng data path of its build dir; without this override phonemization fails and it outputs a buzz.
export PIPER_ESPEAKNG_DATA_DIRECTORY=$TTS
kill_mic() { _m=$(cat "$WORK/mic.pid" 2>/dev/null); [ -n "$_m" ] && kill "$_m" 2>/dev/null; return 0; }
# The mic watcher goes first, so it cannot act once the ticket is gone and the next reply has taken its turn.
cleanup() { [ -n "$WATCH" ] && kill "$WATCH" 2>/dev/null; kill_mic; rm -rf "$WORK"; [ -n "$TICKET" ] && rm -f "$TICKET"; return 0; }
trap 'ENDED=1; C_=; [ -e "$WORK/cut" ] && C_=1; if [ -n "$C_" ]; then tlog "end reason=mic-cut"; else tlog "end reason=TERM (stop-speech or kill)"; fi; cleanup; [ -n "$C_" ] && tts_unlock; exit 0' TERM
trap 'ENDED=1; tlog "end reason=INT"; cleanup; exit 0' INT
trap 'ENDED=1; tlog "end reason=HUP"; cleanup; exit 0' HUP
trap 'RC=$?; sid_touch; kill_ann; [ -z "$ENDED" ] && tlog "end reason=exit-trap rc=$RC"; cleanup; [ -n "$PLAYPID" ] && kill "$PLAYPID" 2>/dev/null' EXIT

MAIN=$$
WATCH=
# Language is decided once per reply from the whole text, so the voice never flips mid-reply. French needs clear dominance: English with a French name or quote stays English.
# tts-voice-fr (or TTS_FR_VOICE) overrides the French voice. koko lang must be `fr`: `fr-fr` produces silence.
FR_VOICE=${TTS_FR_VOICE:-}
if [ -z "$FR_VOICE" ] && [ -f "$CFG/tts-voice-fr" ]; then
  FR_VOICE=$(head -n 1 "$CFG/tts-voice-fr" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
fi
printf '%s' "$FR_VOICE" | grep -Eq '^[a-z]{2}_[a-z]+$' || FR_VOICE=ff_siwis
# Words, not characters. Code is dropped first (fenced blocks, inline backtick spans), then chunks that are identifiers or paths (an inner - / _ . as in le-module, src/la/du.c, v1.2) and flags (--en), so code does not score. Elisions (c' j' l' qu' n' m' d' s', both apostrophes) count as one strong French word each. U+00A0 and U+202F count as spaces; uppercase accented letters are lowercased explicitly because tr does not do it under LC_ALL=C.
# Points: F = French words + accented words (accents at most 2 in total, so borrowed words like cafe or resume cannot pull an English text over). S = strong French words only (accents do not count). N = token count.
# WEAK words (a plus en la du ce se ne ou mon un de mal souci peux) are also English words or common in English text: they score but are never strong. Both rules below need S >= 1:
#   F >= 4 and F >= 3 * English count; or English count 0 and (F >= 3, or F >= 2 covering at least half of the tokens, or a single token): "C'est fait.", "Le test passe.", "Pas de souci.", "Pas mal." are French; "Des Moines." and "Le Monde article summarised." (one French-looking word among names or English) stay English.
NB=$(printf '\302\240'); NNB=$(printf '\342\200\257')
FR_SCORE=$(LC_ALL=C awk '
  inf { if (index($0, "```")) inf = 0; next }
  { gsub(/```[^`]*```/, " "); p = index($0, "```"); if (p) { $0 = substr($0, 1, p - 1); inf = 1 }; print }' "$TEXTFILE" \
  | LC_ALL=C sed -E 's/`[^`]*`/ /g' \
  | tr '[:upper:]' '[:lower:]' \
  | LC_ALL=C sed -E "s/’|‘/'/g; s/“|”|«|»|—|–|…/ /g; s/$NB|$NNB/ /g; s/À/à/g; s/Â/â/g; s/Ä/ä/g; s/Ç/ç/g; s/È/è/g; s/É/é/g; s/Ê/ê/g; s/Ë/ë/g; s/Î/î/g; s/Ï/ï/g; s/Ô/ô/g; s/Ö/ö/g; s/Ù/ù/g; s/Û/û/g; s/Ü/ü/g; s/Œ/œ/g" \
  | LC_ALL=C awk '
  { for (i = 1; i <= NF; i++) { c = $i; gsub(/^[^a-z0-9\200-\377-]+|[^a-z0-9\200-\377]+$/, "", c); if (c ~ /^-/ || c ~ /[^-\/_.][-\/_.]+[^-\/_.]/) continue; print c } }' | LC_ALL=C tr -c "a-z'\200-\377" '\n' | LC_ALL=C awk '
  BEGIN {
    n = split("le la les des une un est et je il elle vous nous pour avec dans pas que qui sur ce cette du au aux sont ont mais ou par ne se ses mon voici en a plus fait tout oui merci bon voilà c'"'"'est j'"'"'ai ça à très déjà bien bonne tu toi moi aussi être été encore passe marche de mal souci peux", f, " ")
    for (i = 1; i <= n; i++) fr[f[i]] = 1
    n = split("a plus en la du ce se ne ou mon un de mal souci peux", w, " ")
    for (i = 1; i <= n; i++) weak[w[i]] = 1
    n = split("the of and to is in that it for with are this you not be on as at by from have was but or an we they will can your i it'"'"'s i'"'"'m", e, " ")
    for (i = 1; i <= n; i++) en[e[i]] = 1
  }
  { t = $0; gsub(/^'"'"'+|'"'"'+$/, "", t); if (t == "") next; N++
    if (t in fr) { F++; if (!(t in weak)) S++ }
    else if (t in en) E++
    else if (t != "c'"'"'mon" && t != "d'"'"'oh" && match(t, /^(c|j|l|qu|n|m|d|s)'"'"'/) && length(t) > RLENGTH) {
      F++; S++; r = substr(t, RLENGTH + 1)
      if (r in fr) { F++; if (!(r in weak)) S++ } else if (r in en) E++
    }
    else if (t ~ /é|è|ê|à|ç|ù|â|î|ô|û|œ|ï|ë|ü/) A++ }
  END { if (A > 2) A = 2; printf "%d %d %d %d", F + A, E, S, N }')
FR_N=${FR_SCORE%% *}; REST=${FR_SCORE#* }; EN_N=${REST%% *}; REST=${REST#* }; FR_S=${REST%% *}; TOK_N=${REST##* }
LANG_DET=other
if [ "$FR_S" -ge 1 ] && { { [ "$FR_N" -ge 4 ] && [ "$FR_N" -ge $((EN_N * 3)) ]; } || { [ "$EN_N" -eq 0 ] && { [ "$FR_N" -ge 3 ] || { [ "$FR_N" -ge 2 ] && [ $((FR_N * 2)) -ge "$TOK_N" ]; } || [ "$TOK_N" -le 1 ]; }; }; }; then LANG_DET=fr; VOICE=$FR_VOICE; fi

case $VOICE in
  ff_*) LAN=fr ;;
  bf_*|bm_*) LAN=en-gb ;;
  *) LAN=en-us ;;
esac

# Announcement ("From <label>." / "De <label>."): only Claude replies (with a session id) and a label; only when last-sid exists, names another session, and is at most TTS_ANNOUNCE_GAP seconds old (default 600). Off with TTS_ANNOUNCE=0 or the file tts-announce-off.
ANN_GAP=${TTS_ANNOUNCE_GAP:-600}
ann_enabled() { [ -n "$SRC_SID" ] && [ -n "$SRC_LABEL" ] && [ "${TTS_ANNOUNCE:-1}" != 0 ] && [ ! -e "$CFG/tts-announce-off" ]; }
ann_wanted() {
  ann_enabled && [ -f "$LASTSID" ] && [ "$(cat "$LASTSID" 2>/dev/null)" != "$SRC_SID" ] \
    && [ $(( $(date +%s) - $(stat -f %m "$LASTSID" 2>/dev/null || echo 0) )) -le "$ANN_GAP" ]
}
SPOKEN=$(printf '%s' "$SRC_LABEL" | tr '_-' '  ' | tr -s ' ')
if [ "$LANG_DET" = fr ]; then ANN="De $SPOKEN."; else ANN="From $SPOKEN."; fi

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

# The announcement is synthesized ahead (in parallel with sentence 1) when it is likely: it is already due, or an earlier reply is still queued and may change last-sid.
if ann_enabled; then
  EARLIER=
  for t in "$QDIR"/[0-9]*; do [ "$t" = "$TICKET" ] && break; [ -f "$t" ] && EARLIER=1; done
  if [ -n "$EARLIER" ] || ann_wanted; then ( SOFTARG=soft; synth a0 "$ANN" ) & ANNPID=$!; fi
fi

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

# Mic hold: while any process records from a microphone (mic-watch), the replies queued behind this one wait. This reply is cut (dropped, it
# stays in tts-history) when the mic becomes busy while it is audible: the player created $WORK/started, and it is neither paused by hand
# nor already held. Otherwise (its turn came while the mic was busy, or it is paused by hand) its player is paused and it resumes
# TTS_MIC_GRACE_MS (default 1200) after the mic goes idle, unless the user paused by hand (PAUSEFILE wins).
# MICHOLD (content: the recording pids) is written before the player is signalled and is passed to it with -p, so a player still launching starts held.
# MICOVR holds the pids that were recording when the user resumed by hand during a hold: while every recorder is one of them the mic is ignored; a new recorder cuts the reply if it is playing (or holds it otherwise), and once the set is back inside the override (mic-watch reports a shrink only after the grace) playback resumes. Idle drops it.
# Off with TTS_MIC_HOLD=0 or the file tts-mic-hold-off; a file created mid-reply releases the hold and stops the watcher at the next mic event. Needs tts-player: the afplay fallback cannot be held.
# mic-watch writes to a FIFO so the traps can kill it by pid ($WORK/mic.pid); it also exits once this script's pid is gone (-w), even after kill -9.
# Every event first checks that this script still runs: a watcher outliving its reply must not touch the next reply's flags.
MICBIN=${TTS_MIC_WATCH_BIN:-$TTS/bin/mic-watch}
HOLDFLAG=
# A held player that is gone (killed, or died and replaced by the afplay fallback) can no longer be resumed: its flag would only show a stale "held".
drop_hold() { [ -n "$HOLDFLAG" ] && [ -e "$MICHOLD" ] && { tts_lock; rm -f "$MICHOLD"; tts_unlock; tlog "player gone: mic-held dropped"; }; return 0; }
if [ -n "$TICKET" ] && [ -x "$MICBIN" ] && [ -x "$PLAYER" ] && [ "${TTS_MIC_HOLD:-1}" != 0 ] && [ ! -e "$CFG/tts-mic-hold-off" ] && mkfifo "$WORK/mic" 2>/dev/null; then
  HOLDFLAG=$MICHOLD
  ( "$MICBIN" -g "${TTS_MIC_GRACE_MS:-1200}" -w "$MAIN" & M=$!; printf '%s\n' "$M" > "$WORK/mic.pid"; wait "$M"; echo "exit $?" ) > "$WORK/mic" &
  (
    # Defensive: fd 3 (the player FIFO) is opened after this subshell starts, but a watcher holding it would keep the player from its EOF.
    exec 3>&-
    alive() { kill -0 "$MAIN" 2>/dev/null; }
    # Sets PP to this reply's tts-player, waiting up to 2 s while it launches. Returns 2 when there is none (afplay fallback) or it died.
    player_pid() {
      _n=0
      while [ "$_n" -lt 40 ]; do
        PP=$(cat "$WORK/player.pid" 2>/dev/null)
        case $PP in
          none) PP=; return 2 ;;
          ''|*[!0-9]*) ;;
          *) kill -0 "$PP" 2>/dev/null || { PP=; return 2; }
             case $(ps -p "$PP" -o command= 2>/dev/null) in *tts-player*) return 0 ;; esac ;;
        esac
        _n=$((_n+1)); sleep 0.05
      done
      PP=; return 1
    }
    gone() { tlog "mic hold: no tts-player (fallback or died), watcher stops"; tts_lock; alive && rm -f "$MICHOLD"; tts_unlock; exit 0; }
    # The main script waits (up to 1 s, less as soon as the first event is handled) before it launches the player.
    first() { [ -n "$READY" ] || { : > "$WORK/mic.ready"; READY=1; }; }
    READY=
    # Ends this reply only: TERM to its own process group (tts-start.sh makes this script the group leader), whose trap removes the work
    # dir and the ticket, so the next reply takes its turn (held by MICHOLD, written just before). Other replies are not touched.
    # Called with the queue lock held; the TERM trap releases it once the ticket is gone, so a Resume in between cannot turn the
    # next reply's hold into an override. Without the group (or if its kill fails), the known pids are killed instead: the player
    # (player.pid), mic-watch (mic.pid) and every descendant of this script (producer, koko, trimmer, announcement job, this watcher),
    # then this script. One external kill sends them all, so signalling this watcher does not stop the list halfway.
    descendants() { for _d in $(pgrep -P "$1" 2>/dev/null); do echo "$_d"; descendants "$_d"; done; }
    cut() {
      tlog "mic busy pids=$1 while playing: reply cut (dropped, still in history)"
      : > "$WORK/cut"
      [ "$(ps -o pgid= -p "$MAIN" 2>/dev/null | tr -d ' ')" = "$MAIN" ] && kill -s TERM -- "-$MAIN" 2>/dev/null && exit 0
      tlog "mic cut: process group kill failed, killing the reply's processes"
      _k=
      for _f in player.pid mic.pid; do case $(cat "$WORK/$_f" 2>/dev/null) in ''|*[!0-9]*) ;; *) _k="$_k $(cat "$WORK/$_f")" ;; esac; done
      /bin/kill -s TERM $_k $(descendants "$MAIN") "$MAIN" 2>/dev/null
      exit 0
    }
    # release KEEP LABEL: ends a hold; the override is dropped unless KEEP is "keep". The player is resumed whenever it is not paused by
    # hand, even if the flag was lost (a resume of a player that is not paused is ignored).
    release() {
      tts_lock; alive || { tts_unlock; exit 0; }
      W=; [ -e "$MICHOLD" ] && W=1
      rm -f "$MICHOLD"; [ "$1" = keep ] || rm -f "$MICOVR"
      tts_unlock
      first
      player_pid; [ $? -eq 2 ] && gone
      tts_lock; S=; MP_=
      if [ -e "$PAUSEFILE" ]; then MP_=1; elif alive && [ -n "$PP" ] && kill -USR2 "$PP" 2>/dev/null; then S=1; fi
      tts_unlock
      [ -n "$W" ] && tlog "mic $2: released${MP_:+, still paused by hand} (resume sent=${S:-0})"
      return 0
    }
    while read -r ev pids; do
      alive || exit 0
      if [ -e "$CFG/tts-mic-hold-off" ]; then
        release drop "hold switched off (tts-mic-hold-off)"; tlog "mic hold switched off: watcher stops"; kill_mic; exit 0
      fi
      case $ev in
        busy)
          # With an override, hold only while some recorder is not in it; a set back inside it (after the shrink grace) releases.
          tts_lock; alive || { tts_unlock; exit 0; }
          H=1; CUT=
          if [ -e "$MICOVR" ]; then
            OV=$(cat "$MICOVR" 2>/dev/null); H=
            for p in $(printf '%s' "$pids" | tr ',' ' '); do case ",$OV," in *",$p,"*) ;; *) H=1 ;; esac; done
          fi
          if [ -n "$H" ]; then
            # Never on the first event: a player launched before mic-watch's first line (slow start) may already be audible, but the
            # mic was busy when this reply's turn came, so it is held, not cut.
            [ -n "$READY" ] && [ -e "$WORK/started" ] && [ ! -e "$PAUSEFILE" ] && [ ! -e "$MICHOLD" ] && CUT=1
            printf '%s\n' "$pids" > "$MICHOLD"
          fi
          [ -n "$CUT" ] && cut "$pids"
          tts_unlock
          if [ -z "$H" ]; then
            release keep "busy pids=$pids (inside the override)"
            [ -n "$W" ] || tlog "mic busy pids=$pids: not held (resumed by hand while these were recording)"
            continue
          fi
          first
          player_pid; [ $? -eq 2 ] && gone
          tts_lock; S=; alive && [ -e "$MICHOLD" ] && [ -n "$PP" ] && kill -USR1 "$PP" 2>/dev/null && S=1; tts_unlock
          tlog "mic busy pids=$pids: held (player signalled=${S:-0})" ;;
        idle) release drop idle ;;
        exit)
          case $pids in 2) W=": CoreAudio process objects unavailable (macOS older than 14.2), mic hold inactive" ;; *) W= ;; esac
          tlog "mic-watch exited rc=$pids$W" ;;
      esac
    done < "$WORK/mic"
    # mic-watch is gone (exit or EOF) while this reply still runs: nothing can end a hold any more, so end it now.
    alive && release drop "watcher ended"  ) &
  WATCH=$!
elif [ -n "$TICKET" ]; then
  # No hold for this reply: flags left by an earlier reply must not hold it or show it as held.
  tts_lock; rm -f "$MICHOLD" "$MICOVR"; tts_unlock
fi
# Decided at our turn: chime (tts/chime.wav, off with TTS_CHIME=0 or the file tts-chime-off) and announcement. last-sid becomes this session at the first audio feed (sid_write), so a reply stopped before any audio leaves it alone.
WANT_CHIME=; WANT_ANN=
if [ -n "$SRC_SID" ]; then
  [ -s "$TTS/chime.wav" ] && [ "${TTS_CHIME:-1}" != 0 ] && [ ! -e "$CFG/tts-chime-off" ] && WANT_CHIME=1
  ann_wanted && WANT_ANN=1
  [ -n "$WANT_ANN" ] && [ -z "$ANNPID" ] && { ( SOFTARG=soft; synth a0 "$ANN" ) & ANNPID=$!; }
fi
[ -n "$WANT_ANN" ] || kill_ann
tlog "source sid=${SRC_SID:-none} label=${SRC_LABEL:-none} chime=${WANT_CHIME:-0} announce=${WANT_ANN:-0}"

# Preferred path: one persistent tts-player per reply, fed each wav path as soon as it exists. A tts-player that is missing or dies falls back to afplay for the remaining sentences.
if [ -x "$PLAYER" ] && mkfifo "$WORK/fifo" 2>/dev/null; then
  # Opened read-write so neither end blocks; closing fd 3 later gives the player its EOF.
  exec 3<>"$WORK/fifo"
  # Paused queue or mic hold: the player starts paused when either flag file exists (-p), checked after it has blocked SIGUSR1/2. Until then the signals are ignored (inherited across exec) so an early one does not kill it; such a signal is lost, but pause, resume and the mic watcher change the flag file before signalling, so the file check covers it.
  PFLAG=; [ -n "$TICKET" ] && PFLAG=$PAUSEFILE
  if [ -n "$HOLDFLAG" ]; then _w=0; while [ ! -e "$WORK/mic.ready" ] && [ "$_w" -lt 20 ]; do sleep 0.05; _w=$((_w+1)); done; fi
  ( trap '' USR1 USR2; exec 3>&-; exec "$PLAYER" ${PFLAG:+-p "$PFLAG"} ${HOLDFLAG:+-p "$HOLDFLAG" -s "$WORK/started"} ${TTS_PLAYER_VOL:+-v "$TTS_PLAYER_VOL"} -l "$PLOG" -i "$RID" < "$WORK/fifo" ) &
  PLAYPID=$!
  printf '%s\n' "$PLAYPID" > "$WORK/player.pid" 2>/dev/null
  tlog "player launched pid=$PLAYPID"
else
  echo none > "$WORK/player.pid" 2>/dev/null
  tlog "no tts-player (missing or mkfifo failed): afplay fallback"
fi
[ -n "$PLAYPID" ] || kill_ann

# Chime and announcement go into the FIFO first, so they run gapless with the speech. The afplay fallback skips both (every launch costs dead air).
if [ -n "$PLAYPID" ]; then
  if [ -n "$WANT_CHIME" ]; then
    # tts-player locks its format to the first file (float32 mono 24 kHz), so a chime in another format would make every following sentence be skipped and silence the reply; only that format is fed (fmt chunk at offset 12; tag, channels, rate, bits at 20, 22, 24, 34).
    CH="$TTS/chime.wav"
    if [ "$(od -An -tx1 -j12 -N4 "$CH" 2>/dev/null | tr -d ' \n')" = 666d7420 ] && [ "$(od -An -tu2 -j20 -N2 "$CH" | tr -d ' ')" = 3 ] \
      && [ "$(od -An -tu2 -j22 -N2 "$CH" | tr -d ' ')" = 1 ] && [ "$(od -An -tu4 -j24 -N4 "$CH" | tr -d ' ')" = 24000 ] \
      && [ "$(od -An -tu2 -j34 -N2 "$CH" | tr -d ' ')" = 32 ]; then
      printf '%s\n' "$CH" >&3; tlog "feed chime"; sid_write
    else
      tlog "chime skipped: format"
    fi
  fi
  if [ -n "$WANT_ANN" ]; then
    # Capped at about 3 s: a slow synthesis would delay the reply, so the announcement is dropped.
    W=0
    while [ ! -f "$WORK/sa0.wav" ] && kill -0 "$ANNPID" 2>/dev/null && [ "$W" -lt 60 ]; do sleep 0.05; W=$((W+1)); done
    if [ -s "$WORK/sa0.wav" ]; then printf '%s\n' "$WORK/sa0.wav" >&3; tlog "feed announcement text=\"$ANN\""; sid_write; ANNPID=
    else tlog "announcement skipped: not ready after 3 s"; kill_ann; fi
  fi
fi

# Waits for each sentence as long as the producer lives (a fixed timeout dropped slow first sentences, e.g. cold model start behind another reply).
# Fallback: one afplay launch costs ~0.85 s of dead air on top of the audio, so every sentence that is already synthesised joins the next launch.
i=1
while [ "$i" -le "$N" ]; do
  while [ ! -f "$WORK/s$i.wav" ] && kill -0 "$PROD" 2>/dev/null; do sleep 0.05; done
  if [ -n "$PLAYPID" ] && ! kill -0 "$PLAYPID" 2>/dev/null; then tlog "player pid=$PLAYPID is gone before s$i: afplay fallback"; PLAYPID=; exec 3>&-; drop_hold; fi
  if [ -s "$WORK/s$i.wav" ] && [ -n "$PLAYPID" ]; then
    printf '%s\n' "$WORK/s$i.wav" >&3
    sid_write
    tlog "feed fed s$i" "%wav:$WORK/s$i.wav"
    i=$((i+1))
  elif [ -s "$WORK/s$i.wav" ]; then
    j=$((i+1)); set -- "$WORK/s$i.wav"
    while [ "$j" -le "$N" ] && [ -s "$WORK/s$j.wav" ]; do set -- "$@" "$WORK/s$j.wav"; j=$((j+1)); done
    sid_write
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
if [ -n "$PLAYPID" ]; then exec 3>&-; wait "$PLAYPID"; PRC=$?; tlog "player exited status=$PRC"; PLAYPID=; drop_hold; fi
wait "$PROD"; tlog "producer exited status=$?"
ENDED=1; tlog "end reason=natural"
