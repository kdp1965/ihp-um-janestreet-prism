#!/usr/local/bin/python3.11
"""Per-pass analysis of an i2s_mic console log with DUMP_EVERY_PASS: for every DUMP..END block,
RMS and the strongest spectral peak (Hann, zero-padded FFT of the 4096 samples)."""
import sys, re, math, numpy as np
lines = open(sys.argv[1], errors='replace').read().splitlines()
blocks, cur, rate = [], None, 46875.0
for l in lines:
    if l.startswith('DUMP'):
        cur = []; m = re.search(r'rate=(\d+)', l); rate = float(m.group(1)) if m else rate
    elif l.startswith('END') and cur is not None:
        blocks.append(cur); cur = None
    elif cur is not None and re.fullmatch(r'[0-9a-f]{6}', l.strip()):
        v = int(l, 16); cur.append(v - 0x1000000 if v & 0x800000 else v)
stats = [l for l in lines if l.startswith('STATS')]
print(f"{len(blocks)} dump blocks, {len(stats)} STATS lines, rate {rate:.0f}")
for k, b in enumerate(blocks):
    x = np.array(b, float); x -= x.mean(); n = len(x)
    rms = math.sqrt((x**2).mean())
    w = np.hanning(n); X = np.abs(np.fft.rfft(x*w, 4*n)); f = np.fft.rfftfreq(4*n, 1/rate)
    X[:int(30*4*n/rate)] = 0                     # ignore < 30 Hz
    i = int(np.argmax(X)); pk = X[i]
    # peak amplitude in LSB (Hann coherent gain 0.5) and peak-to-median ratio
    amp = pk / (w.sum()/2) ; med = np.median(X[X>0])
    # second harmonic level
    j = int(round(2*i)); h2 = 20*math.log10(X[j]/pk) if j < len(X) and pk > 0 else float('nan')
    print(f"pass {k}: n={n} rms={rms:7.0f} LSB  peak {f[i]:7.1f} Hz  amp {amp:7.0f} LSB ({20*math.log10(max(amp,1)/2**23):6.1f} dBFS)"
          f"  peak/median {20*math.log10(pk/med):5.1f} dB  H2 {h2:6.1f} dB")
