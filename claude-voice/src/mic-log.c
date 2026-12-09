// Persistent logger: records which processes start/stop recording from an input device (CoreAudio process objects, macOS 14.2+).
// Appends lines to the event log (default ~/.claude-pro/tts/mic-events.log, or argv[1]):
//   EPOCH_MS start|stop|seen PID BUNDLEID ANCESTORS
// ANCESTORS is the comma-separated parent chain of PID at event time ("-" if none); BUNDLEID is "-" if unknown.
// "seen" = already recording when the logger started (start time unknown; consumers ignore it).
// The ancestor chain is captured at event time so a session can still be matched after a short-lived recorder has exited.
// Event driven (property listeners), no polling, needs no microphone permission. The log is rotated to <log>.1 above 256 KiB.
// Build: clang -O2 -o mic-log mic-log.c -framework CoreAudio -framework CoreFoundation
#include <CoreAudio/CoreAudio.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

#define MAXP 512
#define MAX_LOG 262144

static const char *path;
static char oldpath[4096];
static dispatch_queue_t q;

typedef struct { AudioObjectID obj; pid_t pid; char bundle[256]; int running; int used; } Proc;
static Proc procs[MAXP];

static long long now_ms(void) { struct timeval tv; gettimeofday(&tv, NULL); return (long long)tv.tv_sec * 1000 + tv.tv_usec / 1000; }

static const AudioObjectPropertyAddress addrList = { kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
static const AudioObjectPropertyAddress addrIn = { kAudioProcessPropertyIsRunningInput, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
// Wildcard: the HAL may not send a dedicated notification for IsRunningInput, so any change re-reads it.
static const AudioObjectPropertyAddress addrAny = { kAudioObjectPropertySelectorWildcard, kAudioObjectPropertyScopeWildcard, kAudioObjectPropertyElementWildcard };
static const AudioObjectPropertyAddress addrPid = { kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
static const AudioObjectPropertyAddress addrBid = { kAudioProcessPropertyBundleID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };

static pid_t ppid_of(pid_t p) {
  struct kinfo_proc kp; size_t sz = sizeof kp; int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, p };
  if (sysctl(mib, 4, &kp, &sz, NULL, 0) != 0 || sz == 0) return 0;
  return kp.kp_eproc.e_ppid;
}

static void chain_of(pid_t p, char *out, size_t n) {
  size_t len = 0; out[0] = 0;
  pid_t c = ppid_of(p);
  for (int i = 0; i < 32 && c > 1; i++) {
    len += snprintf(out + len, n - len, "%s%d", len ? "," : "", (int)c);
    if (len >= n) break;
    c = ppid_of(c);
  }
  if (!out[0]) snprintf(out, n, "-");
}

static void emit(const char *kind, Proc *p, const char *chain) {
  FILE *f = fopen(path, "a");
  if (!f) return;
  if (ftell(f) > MAX_LOG) { fclose(f); rename(path, oldpath); f = fopen(path, "a"); if (!f) return; }
  fprintf(f, "%lld %s %d %s %s\n", now_ms(), kind, (int)p->pid, p->bundle[0] ? p->bundle : "-", chain);
  fclose(f);
}

static int obj_running(AudioObjectID o) {
  UInt32 v = 0, sz = sizeof v;
  if (AudioObjectGetPropertyData(o, &addrIn, 0, NULL, &sz, &v) != noErr) return 0;
  return v != 0;
}

static OSStatus on_in(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c);

// Re-read one process object's input state and log a transition.
static void check(Proc *p, int initial) {
  int r = obj_running(p->obj);
  if (r == p->running) return;
  p->running = r;
  char chain[512];
  if (r) chain_of(p->pid, chain, sizeof chain); else snprintf(chain, sizeof chain, "-");
  emit(r ? (initial ? "seen" : "start") : "stop", p, chain);
}

static void rescan(int initial) {
  AudioObjectID ids[MAXP]; UInt32 sz = sizeof ids;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addrList, 0, NULL, &sz, ids) != noErr) return;
  UInt32 cnt = sz / sizeof(AudioObjectID);
  int seen[MAXP] = {0};
  for (UInt32 i = 0; i < cnt; i++) {
    int slot = -1, freeslot = -1;
    for (int j = 0; j < MAXP; j++) {
      if (procs[j].used && procs[j].obj == ids[i]) { slot = j; break; }
      if (!procs[j].used && freeslot < 0) freeslot = j;
    }
    if (slot < 0) {
      if (freeslot < 0) continue;
      slot = freeslot;
      Proc *p = &procs[slot];
      memset(p, 0, sizeof *p);
      p->obj = ids[i]; p->used = 1;
      UInt32 s = sizeof(pid_t); pid_t pid = 0;
      AudioObjectGetPropertyData(p->obj, &addrPid, 0, NULL, &s, &pid);
      p->pid = pid;
      CFStringRef b = NULL; s = sizeof b;
      if (AudioObjectGetPropertyData(p->obj, &addrBid, 0, NULL, &s, &b) == noErr && b) {
        CFStringGetCString(b, p->bundle, sizeof p->bundle, kCFStringEncodingUTF8);
        CFRelease(b);
      }
      AudioObjectAddPropertyListener(p->obj, &addrAny, on_in, NULL);
      check(p, initial);
    }
    seen[slot] = 1;
  }
  // Process objects that disappeared: close any open recording.
  for (int j = 0; j < MAXP; j++) {
    if (!procs[j].used || seen[j]) continue;
    AudioObjectRemovePropertyListener(procs[j].obj, &addrAny, on_in, NULL);
    if (procs[j].running) { procs[j].running = 0; emit("stop", &procs[j], "-"); }
    procs[j].used = 0;
  }
}

static OSStatus on_in(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c) {
  dispatch_async(q, ^{
    for (int j = 0; j < MAXP; j++) if (procs[j].used && procs[j].obj == o) { check(&procs[j], 0); break; }
  });
  return noErr;
}
static OSStatus on_list(AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a, void *c) {
  dispatch_async(q, ^{ rescan(0); });
  return noErr;
}

int main(int argc, char **argv) {
  char def[4096];
  if (argc > 1) path = argv[1];
  else { snprintf(def, sizeof def, "%s/.claude-pro/tts/mic-events.log", getenv("HOME")); path = def; }
  snprintf(oldpath, sizeof oldpath, "%s.1", path);
  q = dispatch_queue_create("mic-log", DISPATCH_QUEUE_SERIAL);
  dispatch_sync(q, ^{ rescan(1); });
  AudioObjectAddPropertyListener(kAudioObjectSystemObject, &addrList, on_list, NULL);
  dispatch_main();
  return 0;
}
