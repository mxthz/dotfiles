#!/bin/sh
# Playback control for the Kokoro read-aloud queue (used by the KokoroBar menu bar app, usable by hand).
# Usage: tts-control.sh status|pause|resume|toggle|stop|replay [ID|N]|list
#   status   prints idle, playing or paused (idle = no live ticket in tts-queue/)
#   pause    pauses the player of the reply at the head of the queue (SIGUSR1 to tts-player) and keeps the whole queue paused:
#            the flag file tts-queue/paused makes every later reply start paused too, until resume or stop
#   resume   clears the flag and resumes the current player (SIGUSR2)
#   toggle   paused -> resume, playing -> pause, idle -> replay
#   stop     stop-speech.sh (stops everything, clears the queue and the pause flag)
#   replay   stops current speech, then speaks a tts-history entry again: the newest, or the one given as a 10-digit id or as
#            an index (1 = newest, as in list order); a short number that is not a valid index is tried as an id
#   list     history, newest first, one entry per line, tab separated: id, time (HH:MM), label (project - prompt, agent report,
#            or the first words of an entry without sidecar), first ~200 chars of the reply. Nothing else on stdout.
# Exit 1 when the action is impossible (nothing playing, no history, no tts-player to pause, e.g. afplay fallback).
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CFG=$(dirname "$SCRIPT_DIR")
. "$SCRIPT_DIR/tts-queue.sh"

# Head ticket: the lowest one whose reply is still alive. Sets HEAD, empty when idle.
find_head() {
  HEAD=
  for _t in "$QDIR"/[0-9]*; do
    [ -f "$_t" ] || continue
    tts_ticket_dead "$_t" && continue
    HEAD=$_t; return
  done
}

# Ids (10-digit stems of tts-history/*.txt), newest first.
history_ids() { ls "${TTS_HISTORY_DIR:-$CFG/tts-history}" 2>/dev/null | grep -E '^[0-9]{10}\.txt$' | sort -r | sed 's/\.txt$//'; }

state() {
  find_head
  if [ -z "$HEAD" ]; then echo idle
  elif [ -f "$PAUSEFILE" ]; then echo paused
  else echo playing; fi
}

# Signals the tts-player of the head reply; its pid is in the work dir (written by tts-play.sh). Retries briefly: the player may be launching.
signal_player() {
  _n=0
  while [ "$_n" -lt 8 ]; do
    find_head
    if [ -n "$HEAD" ]; then
      _w=$(sed -n 2p "$HEAD")
      _p=$(cat "$_w/player.pid" 2>/dev/null)
      case $_p in ''|*[!0-9]*) ;; *)
        case $(ps -p "$_p" -o command= 2>/dev/null) in *tts-player*) kill "-$1" "$_p" 2>/dev/null && return 0 ;; esac ;;
      esac
    fi
    _n=$((_n+1)); sleep 0.1
  done
  return 1
}

case $1 in
  status) state ;;
  pause)
    # Under the queue lock, so tts-start.sh (which clears a leftover flag when the queue is empty) cannot interleave with the head re-check and the flag creation.
    tts_lock; trap tts_unlock EXIT
    case $(state) in playing) ;; paused) exit 0 ;; *) exit 1 ;; esac
    find_head; H0=$HEAD
    mkdir -p "$QDIR"; : > "$PAUSEFILE" || exit 1
    if ! signal_player USR1; then
      # Same head and no player to signal (afplay fallback): nothing can pause, so undo. If the head changed meanwhile, the flag stays: the next reply starts paused by it.
      find_head; [ "$HEAD" = "$H0" ] && rm -f "$PAUSEFILE"
      exit 1
    fi ;;
  resume)
    # Unconditional while a reply is queued: the player ignores a resume when it is not paused. Under the queue lock like pause, so the two cannot interleave.
    tts_lock; trap tts_unlock EXIT
    find_head; [ -n "$HEAD" ] || exit 1
    rm -f "$PAUSEFILE"
    signal_player USR2 || exit 1 ;;
  toggle)
    case $(state) in
      playing) exec "$0" pause ;;
      paused) exec "$0" resume ;;
      *) exec "$0" replay ;;
    esac ;;
  stop) exec "$SCRIPT_DIR/stop-speech.sh" ;;
  replay)
    HIST=${TTS_HISTORY_DIR:-$CFG/tts-history}
    ALL=$(history_ids)
    if [ -z "$2" ]; then PICK=$(printf '%s\n' "$ALL" | head -n 1)
    else
      case $2 in *[!0-9]*) echo "tts-control: bad id or index: $2" >&2; exit 2 ;; esac
      PICK=$(printf '%s\n' "$ALL" | awk -v a="$2" 'length(a) == 10 && $0 == a { print; exit } length(a) < 10 && NR == a + 0 { print; exit } length(a) < 10 && $0 + 0 == a + 0 { alt = $0 } END { if (alt) print alt }' | head -n 1)
    fi
    [ -n "$PICK" ] || { echo "tts-control: no history entry to replay" >&2; exit 1; }
    "$SCRIPT_DIR/stop-speech.sh"
    exec "$SCRIPT_DIR/tts-start.sh" "$HIST/$PICK.txt" ;;
  list)
    HIST=${TTS_HISTORY_DIR:-$CFG/tts-history}
    history_ids | while IFS= read -r id; do
      [ -n "$id" ] || continue
      first=$(head -c 1200 "$HIST/$id.txt" 2>/dev/null | tr '\n\t' '  ' | tr -s ' ' | LC_ALL=en_US.UTF-8 cut -c1-200)
      mt=$(stat -f %m "$HIST/$id.txt" 2>/dev/null || echo 0)
      meta=
      [ -f "$HIST/$id.json" ] && meta=$(jq -r --arg first "$first" --argjson mt "$mt" '
        def clean: gsub("[\\t\\n\\r]+"; " ") | gsub(" +"; " ");
        (if .kind == "agent" then ((.project // "") | clean) as $p | (if $p != "" then $p + " — " else "" end) + "agent report" + (if (.agent // "") != "" then ": " + (.agent | clean) else "" end)
         else ((.project // "") | clean) as $p | ((.prompt // "") | clean) as $q | ((.title // "") | clean) as $t
           | ($p + (if ($q != "" or $t != "") and $p != "" then " — " else "" end) + (if $q != "" then $q else $t end)) end) as $label
        | [((.time // $mt) | tostring), (if $label != "" then $label else ($first | .[0:60]) end)] | join("\t")' "$HIST/$id.json" 2>/dev/null)
      if [ -z "$meta" ]; then
        meta=$(printf '%s\t%s' "$mt" "$(printf '%s' "$first" | LC_ALL=en_US.UTF-8 cut -c1-60)")
      fi
      t=${meta%%"$(printf '\t')"*}; label=${meta#*"$(printf '\t')"}
      case $t in ''|*[!0-9]*) t=$mt ;; esac
      printf '%s\t%s\t%s\t%s\n' "$id" "$(date -r "$t" +%H:%M)" "$label" "$first"
    done ;;
  *) echo "usage: tts-control.sh status|pause|resume|toggle|stop|replay [id|n]|list" >&2; exit 2 ;;
esac
