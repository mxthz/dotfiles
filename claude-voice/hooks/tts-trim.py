# Trims the silence Kokoro pads around each sentence (about 0.3 s before, 0.5 s after)
# so sentences join with a consistent natural pause. Usage: tts-trim.py IN.wav OUT.wav [soft]
# "soft" marks a mid-sentence cut (comma chunk) and keeps SOFT_TAIL instead of TAIL.
# Handles the float32 WAV that koko writes; on any failure copies the input unchanged.
import shutil, struct, sys

# Tuning: pause between sentences is about LEAD + TAIL (0.43 s). Raise TAIL for longer pauses.
LEAD = 0.03       # seconds of silence kept before speech
TAIL = 0.40       # seconds of silence kept after a sentence
SOFT_TAIL = 0.20  # seconds kept after a chunk cut at a comma
RATE = 24000
THRESH = 0.01

src, dst = sys.argv[1], sys.argv[2]
tail = SOFT_TAIL if len(sys.argv) > 3 and sys.argv[3] == 'soft' else TAIL
try:
    b = open(src, 'rb').read()
    i = b.index(b'data')
    n = struct.unpack('<I', b[i + 4:i + 8])[0] // 4
    s = struct.unpack('<%df' % n, b[i + 8:i + 8 + n * 4])
    a = next(k for k, x in enumerate(s) if abs(x) > THRESH)
    z = n - next(k for k, x in enumerate(reversed(s)) if abs(x) > THRESH)
    a = max(0, a - int(LEAD * RATE))
    z = min(n, z + int(tail * RATE))
    data = b[i + 8 + a * 4:i + 8 + z * 4]
    out = bytearray(b[:i + 8]) + data
    struct.pack_into('<I', out, i + 4, len(data))
    struct.pack_into('<I', out, 4, len(out) - 8)
    open(dst, 'wb').write(out)
except Exception:
    shutil.copyfile(src, dst)
