#!/usr/local/bin/python3.11
"""Four spectra (one pass per tone) from an i2s_mic tone-test log -> SVG."""
import sys, re, math, numpy as np
log, out = sys.argv[1], sys.argv[2]
want = [int(a) for a in sys.argv[3].split(',')]          # pass indices to plot
labels = sys.argv[4].split(',')
lines = open(log, errors='replace').read().splitlines()
blocks, cur, rate = [], None, 46875.0
for l in lines:
    if l.startswith('DUMP'): cur = []
    elif l.startswith('END') and cur is not None: blocks.append(cur); cur = None
    elif cur is not None and re.fullmatch(r'[0-9a-f]{6}', l.strip()):
        v = int(l, 16); cur.append(v - 0x1000000 if v & 0x800000 else v)
W, H, PW, PH = 960, 720, 420, 300
svg = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" font-family="sans-serif" font-size="12">',
       f'<rect width="{W}" height="{H}" fill="white"/>',
       f'<text x="20" y="22" font-size="14">i2s_mic tone test, 2026-12-27: Mac speaker tones into the MSM261S4030H0 on the Arty, 4096-sample Hann spectra, dBFS re 2^23</text>']
for q, (k, lab) in enumerate(zip(want, labels)):
    x = np.array(blocks[k], float); x -= x.mean(); n = len(x); w = np.hanning(n)
    X = np.abs(np.fft.rfft(x*w)) / (w.sum()/2); f = np.fft.rfftfreq(n, 1/rate)
    db = 20*np.log10(np.maximum(X, 1e-3)/2**23)
    i = int(np.argmax(X[3:])) + 3
    Xp = np.abs(np.fft.rfft(x*w, 4*n)); fp = np.fft.rfftfreq(4*n, 1/rate); Xp[:12] = 0; fpk = fp[int(np.argmax(Xp))]   # 2.9 Hz resolution
    ox, oy = 40 + (q % 2) * (PW + 60), 50 + (q // 2) * (PH + 50)
    lo, hi = -140, -30
    def fy(d): return oy + PH - (max(min(d, hi), lo) - lo) / (hi - lo) * PH
    def fx(fr): return ox + fr / (rate/2) * PW
    svg.append(f'<rect x="{ox}" y="{oy}" width="{PW}" height="{PH}" fill="none" stroke="#999"/>')
    for d in range(lo, hi+1, 20):
        svg.append(f'<line x1="{ox}" y1="{fy(d):.1f}" x2="{ox+PW}" y2="{fy(d):.1f}" stroke="#eee"/><text x="{ox-30}" y="{fy(d)+4:.1f}">{d}</text>')
    for kf in range(0, 24, 4):
        svg.append(f'<text x="{fx(kf*1000)-8:.1f}" y="{oy+PH+14}">{kf}k</text>')
    pts = " L".join(f"{fx(a):.1f},{fy(b):.1f}" for a, b in zip(f[1:], db[1:]))
    svg.append(f'<path d="M{pts}" fill="none" stroke="#d62728" stroke-width="0.8"/>')
    svg.append(f'<text x="{ox+8}" y="{oy+16}" font-weight="bold">{lab}: pass {k}, peak {fpk:.1f} Hz at {db[i]:.1f} dBFS</text>')
svg.append('</svg>')
open(out, 'w').write("\n".join(svg)); print("wrote", out)
