# Sourced by tts-start.sh, tts-play.sh, tts-control.sh, stop-speech.sh and speak-text.sh; needs CFG.
# Queue: $QDIR holds one ticket per reply (10-digit number, lowest plays first).
# A ticket's line 1 is the player's pgid (empty until started), line 2 its work dir.
QDIR=$CFG/tts-queue
QLOCK=$CFG/tts-queue.lock
# Exists while the user has paused playback (tts-control.sh pause): the whole queue stays paused, so every reply that takes its turn starts paused. Cleared by stop-speech.sh and, when the queue is empty, by tts-start.sh.
PAUSEFILE=$QDIR/paused
# Mic hold (tts-play.sh): MICHOLD exists while the head reply waits for the microphone to go idle; it is kept between replies while the mic stays busy, so the next reply starts held. MICOVR exists after a manual resume during a hold: the mic is then ignored until it next goes idle. Both are separate from PAUSEFILE, so a manual pause survives the mic going idle.
MICHOLD=$QDIR/mic-held
MICOVR=$QDIR/mic-override

# mkdir lock. A lock whose owner pid is dead, or that is older than 10 s, is broken; after 3 s we proceed unlocked rather than block speech.
tts_lock() {
  _n=0
  mkdir -p "$QDIR" 2>/dev/null
  while ! mkdir "$QLOCK" 2>/dev/null; do
    _o=$(cat "$QLOCK/pid" 2>/dev/null)
    _m=$(stat -f %m "$QLOCK" 2>/dev/null || echo 0)
    if { [ -n "$_o" ] && ! kill -0 "$_o" 2>/dev/null; } || [ $(( $(date +%s) - _m )) -gt 10 ]; then
      rm -rf "$QLOCK"; continue
    fi
    _n=$((_n+1)); [ "$_n" -gt 60 ] && return 1
    sleep 0.05
  done
  echo $$ > "$QLOCK/pid"
}
tts_unlock() { [ "$(cat "$QLOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$QLOCK"; return 0; }

# True when the player of ticket $1 is gone (pid no longer a tts-play.sh, or never started within 5 s).
tts_ticket_dead() {
  _pg=$(sed -n 1p "$1" 2>/dev/null)
  if [ -z "$_pg" ]; then
    _m=$(stat -f %m "$1" 2>/dev/null) || return 1
    [ $(( $(date +%s) - _m )) -gt 5 ]; return
  fi
  case $(ps -p "$_pg" -o command= 2>/dev/null) in *tts-play.sh*) return 1 ;; esac
  return 0
}

# Removes tickets (and their work dirs) whose player died without cleaning up, e.g. kill -9.
tts_prune() {
  for _t in "$QDIR"/[0-9]*; do
    [ -f "$_t" ] || continue
    if tts_ticket_dead "$_t"; then
      _w=$(sed -n 2p "$_t")
      case $_w in "$CFG"/tts-work.*) rm -rf "$_w" ;; esac
      rm -f "$_t"
    fi
  done
}
