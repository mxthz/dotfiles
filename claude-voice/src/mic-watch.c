// Microphone activity follower for the read-aloud mic hold (tts-play.sh).
// Usage: mic-watch [-g GRACE_MS] [-w PID]
// Prints "busy PID,PID..." or "idle" (one line, flushed) for the current state at start, then on every change: "busy" with the sorted
// pids of the recording processes as soon as any process records from an input device and again whenever that set gains a process.
// Losses wait GRACE_MS (default 1200; restarted by every further change): a set that shrinks is printed after it has stayed so for the
// grace, and "idle" once no process has recorded for the grace. A recorder that starts within the grace cancels it.
// Exits 0 when stdout is closed or PID (-w) is gone, 2 when CoreAudio process objects are unavailable (macOS before 14.2).
// Detection uses the per-process input state (kAudioProcessPropertyIsRunningInput, the same source as mic-log) rather than the input
// device's IsRunningSomewhere: on a headset the input and output are one device, so our own playback would count as mic use.
// Event driven (property listeners); a 0.5 s timer only re-checks the -w pid and re-reads the state in case a notification was missed.
// Build: clang -O2 -o mic-watch mic-watch.c -framework CoreAudio -framework CoreFoundation
#include <CoreAudio/CoreAudio.h>
#include <errno.h>
#include <dispatch/dispatch.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAXP 512

static dispatch_queue_t q;
static dispatch_source_t grace_timer;
static long grace_ms = 1200;
static pid_t watch_pid;
static int reported = -1, pending;
static char last_set[4096], pending_set[4096];

static const AudioObjectPropertyAddress addrList = { kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
static const AudioObjectPropertyAddress addrIn = { kAudioProcessPropertyIsRunningInput, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
static const AudioObjectPropertyAddress addrPid = { kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
// Wildcard, as in mic-log: the HAL may not send a dedicated notification for IsRunningInput.
static const AudioObjectPropertyAddress addrAny = { kAudioObjectPropertySelectorWildcard, kAudioObjectPropertyScopeWildcard, kAudioObjectPropertyElementWildcard };

static AudioObjectID known[MAXP];
static int nknown;

static void say(const char *s) {
  if (printf("%s\n", s) < 0 || fflush(stdout) != 0) exit(0);
}

static OSStatus on_change(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c);

static int cmp_pid(const void *a, const void *b) { pid_t x = *(const pid_t *)a, y = *(const pid_t *)b; return (x > y) - (x < y); }

// Re-reads the process list (adding listeners to new process objects); writes the sorted, comma-separated pids of the recording
// processes to set (empty when none) and returns their count.
static int any_input(char *set, size_t n) {
  AudioObjectID ids[MAXP]; UInt32 sz = sizeof ids;
  pid_t pids[MAXP]; int busy = 0;
  set[0] = 0;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addrList, 0, NULL, &sz, ids) != noErr) return 0;
  UInt32 cnt = sz / sizeof(AudioObjectID);
  for (UInt32 i = 0; i < cnt; i++) {
    int have = 0;
    for (int j = 0; j < nknown; j++) if (known[j] == ids[i]) { have = 1; break; }
    // Beyond MAXP process objects, new ones get no listener and are only seen by the 0.5 s re-read.
    if (!have && nknown < MAXP) {
      AudioObjectAddPropertyListener(ids[i], &addrAny, on_change, NULL);
      known[nknown++] = ids[i];
    }
    UInt32 v = 0, s = sizeof v;
    if (AudioObjectGetPropertyData(ids[i], &addrIn, 0, NULL, &s, &v) == noErr && v) {
      pid_t p = 0; s = sizeof p;
      AudioObjectGetPropertyData(ids[i], &addrPid, 0, NULL, &s, &p);
      pids[busy++] = p;
    }
  }
  qsort(pids, busy, sizeof *pids, cmp_pid);
  size_t len = 0;
  for (int i = 0; i < busy && len < n; i++) len += snprintf(set + len, n - len, "%s%d", i ? "," : "", (int)pids[i]);
  return busy;
}

// 1 when every pid of the comma-separated list a is in b.
static int subset(const char *a, const char *b) {
  char wb[sizeof last_set + 2], wa[sizeof last_set], *save, *t;
  snprintf(wb, sizeof wb, ",%s,", b); snprintf(wa, sizeof wa, "%s", a);
  for (t = strtok_r(wa, ",", &save); t; t = strtok_r(NULL, ",", &save)) {
    char k[32]; snprintf(k, sizeof k, ",%s,", t);
    if (!strstr(wb, k)) return 0;
  }
  return 1;
}

static void cancel_grace(void) {
  pending = 0;
  dispatch_source_set_timer(grace_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
}

static void report_busy(const char *set) {
  cancel_grace();
  reported = 1; snprintf(last_set, sizeof last_set, "%s", set);
  char line[sizeof last_set + 8]; snprintf(line, sizeof line, "busy %s", set); say(line);
}

static void update(void) {
  char set[sizeof last_set];
  int n = any_input(set, sizeof set);
  if (n && (reported != 1 || !subset(set, last_set))) report_busy(set);
  else if (n && !strcmp(set, last_set)) cancel_grace();
  else if (!n && reported == -1) { reported = 0; say("idle"); }
  else if (reported == 1 && (!pending || strcmp(set, pending_set))) {
    // A loss (fewer recorders or none): reported once it has lasted the grace.
    pending = 1; snprintf(pending_set, sizeof pending_set, "%s", set);
    dispatch_source_set_timer(grace_timer, dispatch_time(DISPATCH_TIME_NOW, grace_ms * NSEC_PER_MSEC), DISPATCH_TIME_FOREVER, 0);
  }
}

static OSStatus on_change(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c) {
  (void)o; (void)n; (void)a; (void)c;
  dispatch_async(q, ^{ update(); });
  return noErr;
}

int main(int argc, char **argv) {
  for (int i = 1; i < argc; i++)
    if (!strcmp(argv[i], "-g") && i + 1 < argc) {
      char *end; errno = 0; long g = strtol(argv[++i], &end, 10);
      if (errno || end == argv[i] || *end || g < 0) fprintf(stderr, "mic-watch: bad -g value '%s', using %ld ms\n", argv[i], grace_ms);
      else grace_ms = g;
    }
    else if (!strcmp(argv[i], "-w") && i + 1 < argc) watch_pid = (pid_t)atoi(argv[++i]);
  signal(SIGPIPE, SIG_IGN);
  UInt32 sz = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addrList, 0, NULL, &sz) != noErr) {
    fprintf(stderr, "mic-watch: CoreAudio process objects unavailable\n");
    return 2;
  }
  q = dispatch_queue_create("mic-watch", DISPATCH_QUEUE_SERIAL);
  grace_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
  dispatch_source_set_timer(grace_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
  dispatch_source_set_event_handler(grace_timer, ^{
    dispatch_source_set_timer(grace_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    if (!pending) return;
    pending = 0;
    char set[sizeof last_set];
    if (!any_input(set, sizeof set)) { reported = 0; last_set[0] = 0; say("idle"); }
    else if (strcmp(set, last_set)) report_busy(set);
  });
  dispatch_resume(grace_timer);
  dispatch_source_t tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
  dispatch_source_set_timer(tick, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), 500 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
  dispatch_source_set_event_handler(tick, ^{
    if (watch_pid > 0 && kill(watch_pid, 0) != 0) exit(0);
    update();
  });
  dispatch_resume(tick);
  dispatch_sync(q, ^{ update(); });
  AudioObjectAddPropertyListener(kAudioObjectSystemObject, &addrList, on_change, NULL);
  dispatch_main();
  return 0;
}
