# Concatenates the float32 WAVs koko writes (same format, as trimmed by tts-trim.py) into one.
# Usage: tts-join.py OUT.wav IN.wav... Exits 1 on any failure; the caller then plays the files one by one.
import struct, sys

out, ins = sys.argv[1], sys.argv[2:]
head, parts = None, []
for p in ins:
    b = open(p, 'rb').read()
    i = b.index(b'data')
    n = struct.unpack('<I', b[i + 4:i + 8])[0]
    if head is None:
        head = bytearray(b[:i + 8])
    elif b[8:i] != head[8:i]:
        sys.exit(1)
    parts.append(b[i + 8:i + 8 + n])
data = b''.join(parts)
struct.pack_into('<I', head, len(head) - 4, len(data))
struct.pack_into('<I', head, 4, len(head) - 8 + len(data))
open(out, 'wb').write(bytes(head) + data)
