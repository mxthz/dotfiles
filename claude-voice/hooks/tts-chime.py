# Writes the soft two-note chime played before each Claude reply. Usage: tts-chime.py OUT.wav
# Same format as koko's output (24 kHz mono float32), so tts-player queues it gapless with the speech. PEAK sets the loudness.
import math, os, struct, sys

RATE = 24000
PEAK = 0.12
NOTES = [(0.00, 784.0, 0.16), (0.09, 1174.7, 0.20)]  # start s, Hz, length s
TAIL = 0.06

n = int(RATE * (max(t + d for t, _, d in NOTES) + TAIL))
buf = [0.0] * n
for start, hz, dur in NOTES:
    a = int(start * RATE)
    for k in range(int(dur * RATE)):
        t = k / RATE
        env = min(1.0, t / 0.006) * math.exp(-t * 22.0)
        buf[a + k] += env * (math.sin(2 * math.pi * hz * t) + 0.15 * math.sin(4 * math.pi * hz * t))
m = max(abs(x) for x in buf)
data = struct.pack('<%df' % n, *[x / m * PEAK for x in buf])
head = b'RIFF' + struct.pack('<I', 36 + len(data)) + b'WAVE' + b'fmt ' + struct.pack('<IHHIIHH', 16, 3, 1, RATE, RATE * 4, 4, 32) + b'data' + struct.pack('<I', len(data))
tmp = sys.argv[1] + '.new'
open(tmp, 'wb').write(head + data)
os.replace(tmp, sys.argv[1])
