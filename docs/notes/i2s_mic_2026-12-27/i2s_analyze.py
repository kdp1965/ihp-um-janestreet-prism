#!/usr/local/bin/python3.11
"""Parse the i2s_mic board program's console log: the STATS lines and the
DUMP ... END block of 6-digit hex samples (24-bit two's complement), then
check the capture without any acoustic stimulus: noise floor, DC offset,
byte / bit alignment, spectrum shape.  Writes <log>.samples.txt (signed
values), <log>.spectrum.txt and <log>.svg (waveform + spectrum)."""
import sys, re, math
import numpy as np

log = sys.argv[1]
rate = 46875.0
lines = open(log, errors='replace').read().splitlines()
stats = [l for l in lines if l.startswith('STATS')]
starts = [l for l in lines if 'I2S MIC START' in l or l.startswith('DA ones') or l.startswith('start-up') or l.startswith('first:') or l.startswith('resync')]
print("\n".join(starts[:12]))
print("\n".join(stats))

vals = []
inblock = False
for l in lines:
    if l.startswith('DUMP'):
        inblock = True
        m = re.search(r'rate=(\d+)', l)
        if m: rate = float(m.group(1))
        continue
    if l.startswith('END'):
        inblock = False
        continue
    if inblock and re.fullmatch(r'[0-9a-f]{6}', l.strip()):
        v = int(l.strip(), 16)
        vals.append(v - 0x1000000 if v & 0x800000 else v)
n = len(vals)
print(f"\n{n} dumped samples at {rate:.0f} S/s")
if n < 64:
    sys.exit("too few samples")
x = np.array(vals, dtype=np.float64)
raw = np.array([v & 0xFFFFFF for v in vals])
open(log + '.samples.txt', 'w').write("\n".join(str(v) for v in vals) + "\n")

mean = x.mean(); ac = x - mean
rms = math.sqrt((ac ** 2).mean())
print(f"min {x.min():.0f} max {x.max():.0f} mean (DC) {mean:.1f} = {mean / 2**23 * 100:.3f} % FS, RMS about mean {rms:.1f} LSB24 "
      f"= {20 * math.log10(max(rms, 1e-9) / 2**23):.1f} dBFS (per-bit LSB: {rms / 2**8:.2f} LSB16)")
# constant / stuck checks
uniq = len(set(vals))
print(f"distinct values {uniq}; all zero: {bool((x == 0).all())}; constant: {uniq == 1}")
# alignment checks: a bit shift between samples shows as huge sample-to-sample jumps
d = np.abs(np.diff(x))
big = int((d > 2 ** 20).sum())
print(f"sample-to-sample jumps > 2^20: {big} of {n - 1} (a byte / bit misalignment shows up here)")
# the top byte should sit at 0x00 / 0xFF (small signals), the low byte should look uniform
top = np.bincount((raw >> 16) & 0xFF, minlength=256)
lowb = np.bincount(raw & 0xFF, minlength=256)
print(f"top byte values seen: {[hex(i) for i in np.nonzero(top)[0][:12]]}{' ...' if (top > 0).sum() > 12 else ''}")
lo_nonzero = int((lowb > 0).sum())
print(f"low byte: {lo_nonzero} of 256 values occur; bits that never change in any sample: "
      f"{[b for b in range(24) if len(set((raw >> b) & 1)) == 1]}")
# "stuck LSBs" in a 24-bit MEMS stream: many parts output 18-20 real bits
# sign consistency: a wrong MSB alignment gives a bimodal distribution around +-2^23
hist_pos = int((x > 2 ** 22).sum()); hist_neg = int((x < -2 ** 22).sum())
print(f"samples beyond half scale: +{hist_pos} / -{hist_neg} (a wrong alignment puts most samples there)")

# spectrum (Hann), averaged over 1024-point segments
seg = 1024
nseg = n // seg
w = np.hanning(seg)
psd = np.zeros(seg // 2 + 1)
for k in range(nseg):
    s = ac[k * seg:(k + 1) * seg] * w
    psd += np.abs(np.fft.rfft(s)) ** 2
psd /= max(nseg, 1)
psd_db = 10 * np.log10(psd / (2 ** 23) ** 2 / (seg * (w ** 2).sum() / 2) + 1e-30)   # dBFS per bin-ish
f = np.fft.rfftfreq(seg, 1 / rate)
open(log + '.spectrum.txt', 'w').write("\n".join(f"{fi:.1f} {p:.1f}" for fi, p in zip(f, psd_db)) + "\n")
bands = [(0, 100), (100, 1000), (1000, 5000), (5000, 12000), (12000, rate / 2 + 1)]
tot = psd[1:].sum()
print("band energy share (bin 0 excluded):", ", ".join(f"{a:.0f}-{b:.0f} Hz {psd[1:][(f[1:] >= a) & (f[1:] < b)].sum() / tot * 100:.1f} %" for a, b in bands))
order = np.argsort(psd_db[1:])[::-1][:8] + 1
print("strongest bins:", ", ".join(f"{f[i]:.0f} Hz {psd_db[i]:.1f} dB" for i in order))
med = np.median(psd_db[1:])
peaks = [(f[i], psd_db[i]) for i in range(2, len(f) - 2) if psd_db[i] > med + 20 and psd_db[i] > psd_db[i - 1] and psd_db[i] > psd_db[i + 1]]
print(f"median bin {med:.1f} dB; peaks 20 dB above it: {[(round(a), round(b, 1)) for a, b in peaks[:10]]}")
lf = psd[(f > 0) & (f < 500)].mean(); hf = psd[(f > 5000) & (f < 15000)].mean()
print(f"low-frequency (<500 Hz) to mid (5-15 kHz) spectral density ratio: {10 * math.log10(lf / hf) if hf > 0 else float('inf'):.1f} dB")

# SVG: waveform (first 2048) and spectrum
W, H = 900, 520
def path(xs, ys):
    return "M" + " L".join(f"{a:.1f},{b:.1f}" for a, b in zip(xs, ys))
svg = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" font-family="sans-serif" font-size="12">',
       f'<rect width="{W}" height="{H}" fill="white"/>']
# waveform
m = min(n, 2048)
yr = max(np.abs(ac[:m]).max(), 1.0)
xs = 60 + np.arange(m) / m * (W - 80)
ys = 130 - ac[:m] / yr * 100
svg.append(f'<text x="60" y="18">i2s_mic: first {m} samples at {rate:.0f} S/s (DC {mean:.0f} removed, full scale +-{yr:.0f} LSB24; RMS {rms:.0f})</text>')
svg.append(f'<line x1="60" y1="130" x2="{W-20}" y2="130" stroke="#ccc"/>')
svg.append(f'<path d="{path(xs, ys)}" fill="none" stroke="#1f77b4" stroke-width="0.8"/>')
# spectrum
lo, hi = -160, 0
fx = 60 + f / (rate / 2) * (W - 80)
pd = np.clip(psd_db, lo, hi)
fy = 500 - (pd - lo) / (hi - lo) * 220
svg.append(f'<text x="60" y="265">spectrum, {nseg} x {seg}-point Hann averages, dBFS per bin; x 0 .. {rate/2:.0f} Hz</text>')
for db in range(-160, 1, 40):
    y = 500 - (db - lo) / (hi - lo) * 220
    svg.append(f'<line x1="60" y1="{y:.1f}" x2="{W-20}" y2="{y:.1f}" stroke="#eee"/><text x="20" y="{y+4:.1f}">{db}</text>')
for kf in range(0, int(rate / 2000) + 1, 5):
    xx = 60 + kf * 1000 / (rate / 2) * (W - 80)
    svg.append(f'<text x="{xx-8:.1f}" y="515">{kf}k</text>')
svg.append(f'<path d="{path(fx[1:], fy[1:])}" fill="none" stroke="#d62728" stroke-width="0.9"/>')
svg.append('</svg>')
open(log + '.svg', 'w').write("\n".join(svg))
print(f"wrote {log}.svg, {log}.samples.txt, {log}.spectrum.txt")
