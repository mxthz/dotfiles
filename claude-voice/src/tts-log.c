// Appends one line to the playback log: "YYYY-MM-DD HH:MM:SS.mmm ID message". Usage: tts-log LOGFILE ID MESSAGE...
// Rotates LOGFILE to LOGFILE.1 once it passes ~1 MB. Silent, always exits 0.
// Build: clang -O2 -o tts-log tts-log.c
#include <fcntl.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <sys/time.h>
#include <unistd.h>

// "%wav:PATH" expands to "bytes=N dur=S.SSs rate=R ch=C bits=B" (or "missing"), read from the wav header.
static size_t wav_desc(const char *path, char *out, size_t cap) {
  FILE *f = fopen(path, "rb");
  if (!f) return snprintf(out, cap, "file=missing");
  fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
  unsigned char h[512]; size_t r = fread(h, 1, sizeof h, f); fclose(f);
  unsigned rate = 0, n = 0; unsigned short ch = 0, bits = 0; int have = 0;
  for (size_t p = 12; r >= 12 && p + 8 <= r; ) {
    unsigned cn; memcpy(&cn, h + p + 4, 4);
    if (!memcmp(h + p, "fmt ", 4) && p + 24 <= r) { memcpy(&ch, h + p + 10, 2); memcpy(&rate, h + p + 12, 4); memcpy(&bits, h + p + 22, 2); have = 1; }
    else if (!memcmp(h + p, "data", 4)) { n = cn; if ((long)(p + 8 + n) > sz) n = sz - p - 8; break; }
    p += 8 + cn + (cn & 1);
  }
  if (!have || !rate || !ch || !bits) return snprintf(out, cap, "bytes=%ld dur=?", sz);
  return snprintf(out, cap, "bytes=%ld dur=%.2fs rate=%u ch=%u bits=%u", sz, (double)n / (rate * ch * (bits / 8)), rate, ch, bits);
}

int main(int argc, char **argv) {
  if (argc < 3) return 0;
  char buf[2048]; size_t n = 0;
  struct timeval tv; gettimeofday(&tv, NULL);
  struct tm tm; time_t s = tv.tv_sec; localtime_r(&s, &tm);
  n = strftime(buf, sizeof buf, "%Y-%m-%d %H:%M:%S", &tm);
  n += snprintf(buf + n, sizeof buf - n, ".%03d %s", (int)(tv.tv_usec / 1000), argv[2]);
  for (int i = 3; i < argc && n < sizeof buf - 2; i++) {
    buf[n++] = ' ';
    if (!strncmp(argv[i], "%wav:", 5)) { char d[256]; wav_desc(argv[i] + 5, d, sizeof d); for (const char *p = d; *p && n < sizeof buf - 2; p++) buf[n++] = *p; continue; }
    for (const char *p = argv[i]; *p && n < sizeof buf - 2; p++) buf[n++] = (*p == '\n' || *p == '\r') ? ' ' : *p;
  }
  buf[n++] = '\n';
  struct stat st;
  if (stat(argv[1], &st) == 0 && st.st_size > 1000000) {
    char old[4096]; snprintf(old, sizeof old, "%s.1", argv[1]);
    rename(argv[1], old);
  }
  int fd = open(argv[1], O_WRONLY | O_APPEND | O_CREAT, 0644);
  if (fd >= 0) { (void)!write(fd, buf, n); close(fd); }
  return 0;
}
