import sys, wave, math, struct

path, secs, amp = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
rate = 48000
n = int(rate * secs)
with wave.open(path, 'wb') as w:
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(rate)
    frames = bytearray()
    for i in range(n):
        t = i / rate
        v = amp * (math.sin(2 * math.pi * 440 * t) + 0.5 * math.sin(2 * math.pi * 660 * t))
        s = int(max(-1.0, min(1.0, v)) * 32767)
        frames += struct.pack('<hh', s, s)
    w.writeframes(bytes(frames))
print('wrote', path, secs, 's')
