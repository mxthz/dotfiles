// Gapless wav player. Reads wav paths (one per line) from stdin, queues them on one AudioQueue, exits after EOF once all audio has played.
// Usage: tts-player [-v VOLUME] [-l LOGFILE] [-i ID] [-s STARTEDFILE] [-p PAUSEFILE]... (STARTEDFILE is created once audio first starts while not paused; starts paused when any PAUSEFILE exists, up to 4; SIGUSR1 pauses, SIGUSR2 resumes; the log gets timestamped lines for queued/done buffers, skipped files, AudioQueue errors and exit; same line format as tts-log). The first file fixes the format (PCM16 or float32); files of another format are skipped.
// Build: clang -O2 -o tts-player tts-player.c -framework AudioToolbox -framework CoreFoundation
#include <AudioToolbox/AudioToolbox.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <fcntl.h>
#include <stdarg.h>
#include <sys/time.h>
#include <unistd.h>

static const char *logpath, *logid = "player";
// One append per line (open/write/close) so concurrent writers interleave by line and a rotated file is not kept open.
static void logev(const char *ev, const char *arg) {
  if (!logpath) return;
  char buf[1024];
  struct timeval tv; gettimeofday(&tv, NULL);
  struct tm tm; time_t sec = tv.tv_sec; localtime_r(&sec, &tm);
  int n = (int)strftime(buf, sizeof buf, "%Y-%m-%d %H:%M:%S", &tm);
  n += snprintf(buf + n, sizeof buf - n, ".%03d %s player %s %s\n", (int)(tv.tv_usec / 1000), logid, ev, arg);
  if (n >= (int)sizeof buf) { n = sizeof buf - 1; buf[n - 1] = '\n'; }
  int fd = open(logpath, O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd >= 0) { (void)!write(fd, buf, n); close(fd); }
}
static void logf_(const char *ev, const char *fmt, ...) {
  if (!logpath) return;
  char m[600]; va_list ap; va_start(ap, fmt); vsnprintf(m, sizeof m, fmt, ap); va_end(ap);
  logev(ev, m);
}

static void on_term(int s) { logf_("signal", "%d exit", s); _exit(0); }

static const char *loadwhy = "";
static unsigned char *load(const char *path, size_t *len, AudioStreamBasicDescription *fmt) {
  loadwhy = "open-failed";
  FILE *f = fopen(path, "rb");
  if (!f) return NULL;
  fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
  if (sz < 44) { fclose(f); loadwhy = "too-small"; return NULL; }
  unsigned char *b = malloc(sz);
  if (!b || fread(b, 1, sz, f) != (size_t)sz) { fclose(f); free(b); loadwhy = "read-failed"; return NULL; }
  fclose(f);
  if (memcmp(b, "RIFF", 4) || memcmp(b + 8, "WAVE", 4)) { free(b); loadwhy = "not-wav"; return NULL; }
  unsigned short tag = 0, ch = 0, bits = 0; unsigned rate = 0; int have = 0;
  long p = 12;
  while (p + 8 <= sz) {
    unsigned n; memcpy(&n, b + p + 4, 4);
    if (!memcmp(b + p, "fmt ", 4) && p + 8 + 16 <= sz) {
      memcpy(&tag, b + p + 8, 2); memcpy(&ch, b + p + 10, 2);
      memcpy(&rate, b + p + 12, 4); memcpy(&bits, b + p + 22, 2);
      if (tag == 0xFFFE && n >= 26 && p + 8 + 26 <= sz) memcpy(&tag, b + p + 8 + 24, 2);
      have = 1;
    } else if (!memcmp(b + p, "data", 4) && have) {
      if (p + 8 + (long)n > sz) n = sz - p - 8;
      if (!((tag == 3 && bits == 32) || (tag == 1 && bits == 16)) || !ch) { free(b); loadwhy = "unsupported-format"; return NULL; }
      memset(fmt, 0, sizeof *fmt);
      fmt->mSampleRate = rate; fmt->mFormatID = kAudioFormatLinearPCM;
      fmt->mFormatFlags = (tag == 3 ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) | kAudioFormatFlagIsPacked;
      fmt->mChannelsPerFrame = ch; fmt->mBitsPerChannel = bits;
      fmt->mBytesPerFrame = fmt->mBytesPerPacket = ch * bits / 8; fmt->mFramesPerPacket = 1;
      n -= n % fmt->mBytesPerFrame;
      memmove(b, b + p + 8, n);
      *len = n;
      return b;
    }
    p += 8 + (long)n + (n & 1);
  }
  free(b); loadwhy = "no-data-chunk"; return NULL;
}

static volatile int pending = 0;

// Pause/resume. SIGUSR1/SIGUSR2 are blocked in every thread and taken by one sigwait thread, so the AudioQueue calls never run in a signal handler. pmu guards pq/paused/started with the feed loop in main: while paused, buffers keep queueing, nothing completes, so pending cannot reach 0 and the drained-restart below normally does not fire while paused. It can fire when the pause came after the audio had drained: the next buffer then restarts the queue but, paused, leaves it stopped, and do_resume starts it.
static pthread_mutex_t pmu = PTHREAD_MUTEX_INITIALIZER;
static AudioQueueRef pq = NULL;
static int paused = 0, started = 0;
// tts-play.sh's mic hold tells a reply that has been audible (cut by the mic) from one held before any audio (resumed later).
static const char *startedfile;
static int marked;
static void mark_started(void) {
  if (marked || !startedfile) return;
  marked = 1;
  int fd = open(startedfile, O_WRONLY | O_CREAT, 0644);
  if (fd >= 0) close(fd);
  logev("started", startedfile);
}
static void do_pause(void) {
  pthread_mutex_lock(&pmu);
  if (!paused) {
    paused = 1;
    OSStatus e = pq ? AudioQueuePause(pq) : 0;
    logf_("paused", "err=%d pending=%d", (int)e, pending);
  }
  pthread_mutex_unlock(&pmu);
}
static void do_resume(void) {
  pthread_mutex_lock(&pmu);
  if (paused) {
    paused = 0;
    // Before the first enqueue, or right after a drained restart, nothing is started yet: the feed loop starts the queue itself.
    OSStatus e = (pq && started) ? AudioQueueStart(pq, NULL) : 0;
    if (pq && started && e == noErr) mark_started();
    logf_("resumed", "err=%d pending=%d", (int)e, pending);
  }
  pthread_mutex_unlock(&pmu);
}
static void *sig_thread(void *u) {
  (void)u;
  sigset_t set; sigemptyset(&set); sigaddset(&set, SIGUSR1); sigaddset(&set, SIGUSR2);
  for (;;) {
    int s;
    if (sigwait(&set, &s) != 0) continue;
    if (s == SIGUSR1) do_pause(); else do_resume();
  }
  return NULL;
}

static void done_cb(void *u, AudioQueueRef q, AudioQueueBufferRef b) {
  (void)u;
  UInt32 bytes = b->mAudioDataByteSize;
  AudioQueueFreeBuffer(q, b);
  int left = pending - 1;
  logf_("done", "bytes=%u pending=%d%s", (unsigned)bytes, left, left == 0 ? " (queue drained)" : "");
  __sync_fetch_and_sub(&pending, 1);
}

static void running_cb(void *u, AudioQueueRef q, AudioQueuePropertyID id) {
  (void)u; UInt32 r = 0, sz = sizeof r;
  OSStatus e = AudioQueueGetProperty(q, id, &r, &sz);
  logf_("running", "%u err=%d pending=%d", (unsigned)r, (int)e, pending);
}

int main(int argc, char **argv) {
  float vol = 1.0f; const char *pausefiles[4]; int npause = 0;
  for (int i = 1; i < argc; i++)
    if (!strcmp(argv[i], "-v") && i + 1 < argc) vol = (float)atof(argv[++i]);
    else if (!strcmp(argv[i], "-l") && i + 1 < argc) logpath = argv[++i];
    else if (!strcmp(argv[i], "-i") && i + 1 < argc) logid = argv[++i];
    else if (!strcmp(argv[i], "-s") && i + 1 < argc) startedfile = argv[++i];
    else if (!strcmp(argv[i], "-p") && i + 1 < argc) { if (npause < 4) pausefiles[npause++] = argv[i + 1]; i++; }
  signal(SIGTERM, on_term); signal(SIGINT, on_term); signal(SIGHUP, on_term);
  signal(SIGPIPE, SIG_IGN);
  { // Mask first, then reset the disposition: a parent may start us with SIGUSR1/2 ignored to survive the exec window, and an ignored signal is discarded before sigwait can see it, so the disposition must not stay SIG_IGN. Signals dropped before this point are covered by the pausefile check below.
    sigset_t set; sigemptyset(&set); sigaddset(&set, SIGUSR1); sigaddset(&set, SIGUSR2);
    pthread_sigmask(SIG_BLOCK, &set, NULL);
    signal(SIGUSR1, SIG_DFL); signal(SIGUSR2, SIG_DFL);
    pthread_t th;
    if (pthread_create(&th, NULL, sig_thread, NULL) == 0) pthread_detach(th);
  }
  for (int i = 0; i < npause; i++) if (access(pausefiles[i], F_OK) == 0) {
    pthread_mutex_lock(&pmu); paused = 1; pthread_mutex_unlock(&pmu);
    logf_("paused", "start %s", pausefiles[i]);
    break;
  }
  logf_("start", "pid=%d vol=%g", (int)getpid(), vol);
  int lines = 0, queued = 0;

  AudioQueueRef q = NULL; AudioStreamBasicDescription qf;
  char line[4096];
  while (fgets(line, sizeof line, stdin)) {
    line[strcspn(line, "\r\n")] = 0;
    if (!*line) continue;
    lines++;
    AudioStreamBasicDescription f; size_t len = 0;
    unsigned char *d = load(line, &len, &f);
    if (!d || !len) { logf_("skip", "%s reason=%s", line, d ? "zero-length" : loadwhy); free(d); continue; }
    if (!q) {
      qf = f;
      OSStatus e = AudioQueueNewOutput(&qf, done_cb, NULL, NULL, NULL, 0, &q);
      if (e != noErr) { logf_("error", "AudioQueueNewOutput %d exit=2", (int)e); return 2; }
      AudioQueueAddPropertyListener(q, kAudioQueueProperty_IsRunning, running_cb, NULL);
      logf_("format", "rate=%.0f ch=%u bits=%u", qf.mSampleRate, (unsigned)qf.mChannelsPerFrame, (unsigned)qf.mBitsPerChannel);
      AudioQueueSetParameter(q, kAudioQueueParam_Volume, vol);
      pthread_mutex_lock(&pmu); pq = q; pthread_mutex_unlock(&pmu);
    } else if (f.mSampleRate != qf.mSampleRate || f.mChannelsPerFrame != qf.mChannelsPerFrame ||
               f.mBitsPerChannel != qf.mBitsPerChannel || f.mFormatFlags != qf.mFormatFlags) {
      logf_("skip", "%s reason=format-mismatch", line); free(d); continue;
    }
    AudioQueueBufferRef buf;
    { OSStatus e = AudioQueueAllocateBuffer(q, (UInt32)len, &buf);
      if (e != noErr) { logf_("skip", "%s reason=alloc-failed err=%d", line, (int)e); free(d); continue; } }
    memcpy(buf->mAudioData, d, len); buf->mAudioDataByteSize = (UInt32)len;
    free(d);
    // A queue that ran dry keeps its timeline: a buffer enqueued later is scheduled right after the last one, which is already in the past, so its first part (as long as the idle gap) is dropped. Restart the queue so the timeline begins at the new buffer.
    pthread_mutex_lock(&pmu);
    if (started && pending == 0) {
      OSStatus re = AudioQueueStop(q, true);
      started = 0;
      logf_("restart", "queue was drained, stop err=%d", (int)re);
    }
    int before = __sync_fetch_and_add(&pending, 1);
    OSStatus ee = AudioQueueEnqueueBuffer(q, buf, 0, NULL);
    queued++;
    logf_("queued", "%s bytes=%zu pending_before=%d enqueue_err=%d", line, len, before, (int)ee);
    if (ee != noErr) { __sync_fetch_and_sub(&pending, 1); AudioQueueFreeBuffer(q, buf); pthread_mutex_unlock(&pmu); continue; }
    if (!started) {
      // Paused: leave the queue stopped with the buffers lined up; do_resume starts it.
      OSStatus se = paused ? 0 : AudioQueueStart(q, NULL);
      if (se != noErr) { logf_("error", "AudioQueueStart %d exit=2", (int)se); return 2; }
      started = 1;
      if (!paused) mark_started();
    }
    pthread_mutex_unlock(&pmu);
  }
  logf_("eof", "lines=%d queued=%d pending=%d", lines, queued, pending);
  if (q) {
    // Completion callbacks fire once a buffer has played out; Stop(false) alone can return early.
    while (pending > 0) usleep(5000);
    AudioQueueStop(q, true);
    AudioQueueDispose(q, true);
  }
  logf_("exit", "0 queued=%d", queued);
  return 0;
}
