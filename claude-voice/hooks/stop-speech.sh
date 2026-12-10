#!/bin/sh
# Stops all speech: the playing reply and every queued one (process groups, tickets, work dirs). Always exits 0, prints nothing.
exec >/dev/null 2>&1
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CFG=$(dirname "$SCRIPT_DIR")
PIDFILE=$CFG/tts-say.pid
. "$SCRIPT_DIR/tts-queue.sh"
LOGBIN=$CFG/tts/bin/tts-log
tlog() { [ -x "$LOGBIN" ] && "$LOGBIN" "${TTS_PLAYBACK_LOG:-$CFG/tts/playback.log}" stop-speech "$@" >/dev/null 2>&1; return 0; }
tlog "invoked"
tts_lock
trap tts_unlock EXIT

# kill_group PGID: only ours, i.e. the group leader is the player script, koko, tts-player or afplay.
kill_group() {
  case $1 in
    ''|*[!0-9]*) return ;;
  esac
  CMD=$(ps -p "$1" -o command= 2>/dev/null)
  LEAD=$(ps -p "$1" -o pgid= 2>/dev/null | tr -d ' ')
  case $CMD in
    *tts-play.sh*|*/koko\ *|*/tts-player*|*/afplay\ *)
      [ "$LEAD" = "$1" ] && { tlog "TERM process group $1"; kill -s TERM -- "-$1"; }
      ;;
  esac
}
rm_work() { case $1 in "$CFG"/tts-work.*) rm -rf "$1" ;; esac; }

# Newest ticket first, so no waiter can advance to the head while the playing one dies.
for t in $(ls -r "$QDIR" 2>/dev/null | grep -E '^[0-9]{10}$'); do
  kill_group "$(sed -n 1p "$QDIR/$t")"
done
if [ -f "$PIDFILE" ]; then
  kill_group "$(sed -n 1p "$PIDFILE")"
fi
for t in $(ls "$QDIR" 2>/dev/null | grep -E '^[0-9]{10}$'); do
  rm_work "$(sed -n 2p "$QDIR/$t")"
  rm -f "$QDIR/$t"
done
[ -f "$PIDFILE" ] && { rm_work "$(sed -n 2p "$PIDFILE")"; rm -f "$PIDFILE"; }
rm -f "$QDIR"/*.tmp "$PAUSEFILE" "$MICHOLD" "$MICOVR"
exit 0
