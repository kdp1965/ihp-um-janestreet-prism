#!/usr/bin/env python3
"""Reconstruct and measure the PRISM sigma-delta DAC's PDM stream from a
Saleae capture of uo_out[7].

    pdm_analyse.py <digital_0.bin> [--fs 8000] [--tone HZ] [--samples FILE.npy]
                   [--wav OUT.wav] [--png PREFIX] [--title TEXT] [--seconds S] [--exact]
    pdm_analyse.py --analog <analog_0.bin> [--tone HZ] [--fs 8000] [--wav OUT.wav] [--png PREFIX] [--title TEXT]

Two digital modes.  --exact is the bit-exact one described below (a clean
node: every edge on the 60 MHz grid).  The default, "node" mode, is for
what the Arty's JA Pmod delivers (200 ohm series resistors into the test
board, the audio Pmod and the probe: tau 15-20 ns, so a single bit's high
time reads 4-22 ns and the runs smear): the duty cycle of the node is
integrated exactly from the edge times into 25-clock bins (2.4 MS/s), the
edge-interval histogram is reported, the audio and spectra come from that
duty-cycle waveform, the per-period means are the node's duty cycle per
sample period (the clock calibrated from the tone when --tone is given),
and the image levels at fs +- f0 are measured.  --analog takes Logic 2's
analog export (float32 volts, 50 MS/s) of the same node: an independent
reconstruction through the Saleae's ~5 MHz analog front end.

<digital_0.bin> is Logic 2's binary export of one digital channel (header
"<SALEAE>", version, type, initial state, begin, end, count, then the
transition times as float64 seconds; written by board_run.py).

Steps: (1) the 60 MHz bit clock is recovered from the transitions (every
edge sits on the clock grid: the edge indices are unwrapped with the nominal
period and a least-squares line gives the period and phase; the residual
is the Saleae's 2 ns quantisation), and the level between edges gives one
bit per clock.  (2) The sample period P = 60e6 / fs clocks is located by
the phase at which the ones per period are closest to multiples of P / 256
(the modulator makes exactly sample * P / 256 +- 1 ones per period), and
the per-period means are converted to 8-bit samples: the "PDM mean error"
is their distance from an integer, in LSB.  (3) The stream is decimated by
75 (boxcar, 800 kHz) for the in-band spectrum (Hann), from which the tone
frequency (parabolic peak interpolation), SNR, THD and SINAD in 20 Hz-4 kHz
and 20 Hz-20 kHz are computed when --tone is given.  (4) The audio is
rebuilt as the Pmod does it: a first-order 200 kHz low-pass, then a
4th-order Butterworth at 20 kHz, decimated to 48 kHz, written as 16-bit WAV.
(5) Plots in the style of sd_dac_plots.py: <PREFIX>_time.png (the whole
capture through the RC over the recovered sample staircase, a 3 ms zoom,
5 us of raw bits) and <PREFIX>_spectrum.png (100 Hz-30 MHz log envelope of
a 100 ms window raw / RC / RC-RC, and 0-20 kHz per bin from the whole
capture).

Needs numpy, scipy, matplotlib (the sdplotenv venv).
"""
import os
import struct
import sys

import numpy as np
from scipy import signal
from scipy.io import wavfile

FS = 60e6
T_NOM = 1 / FS


def arg(argv, name, default=None, conv=str):
    return conv(argv[argv.index(name) + 1]) if name in argv else default


def load_saleae(path):
    with open(path, "rb") as f:
        hdr = f.read(44)
        ident, ver, typ, init, t0, t1, n = struct.unpack("<8siiIddQ", hdr)
        assert ident == b"<SALEAE>" and typ == 0, "not a Logic 2 digital binary export"
        t = np.fromfile(f, dtype="<f8", count=n)
    return init, t0, t1, t


def load_saleae_analog(path):
    with open(path, "rb") as f:
        ident, ver, typ, t0, rate, ds, n = struct.unpack("<8siidQQQ", f.read(48))
        assert ident == b"<SALEAE>" and typ == 1, "not a Logic 2 analog binary export"
        x = np.fromfile(f, dtype="<f4", count=n).astype(np.float64)
    return rate, x


def duty_bins(init, t, W, seconds=None):
    """ the node's duty cycle (0..1) in bins of W seconds, integrated exactly from the edge list """
    if seconds:
        t = t[t < t[0] + seconds]
    lvl0 = init & 1
    # level in [t[k], t[k+1]) is lvl0 ^ ((k + 1) & 1); cumulative high time at each edge
    lv = (lvl0 + 1 + np.arange(len(t) - 1)) & 1
    seg = np.diff(t) * lv
    Hk = np.concatenate([[0.0], np.cumsum(seg)])          # high time up to edge k (from t[0])
    tt = t - t[0]
    nb = int(tt[-1] / W)
    edges = np.arange(nb + 1) * W
    k = np.searchsorted(tt, edges, side="right") - 1
    k = np.clip(k, 0, len(tt) - 1)
    lvk = (lvl0 + 1 + k) & 1
    H = Hk[k] + lvk * (edges - tt[k])
    return np.diff(H) / W, tt, Hk, lvl0


def high_time(tt, Hk, lvl0, x):
    """ H(x): the node's high time from the first edge to time x (array) """
    k = np.clip(np.searchsorted(tt, x, side="right") - 1, 0, len(tt) - 1)
    return Hk[k] + (((lvl0 + 1 + k) & 1) * (x - tt[k]))


def interval_histogram(t, nmax=120e-9, step=2e-9):
    dt = np.diff(t)
    h, e = np.histogram(dt, bins=np.arange(0, nmax + step, step))
    return h, e, dt


def recover_bits(init, t0, t1, t, seconds=None):
    """ the bit clock from the edges; returns bits (uint8, one per clock), the fitted period and the residual rms """
    if seconds:
        t = t[t < t[0] + seconds] if len(t) else t
    dt = np.diff(t)
    steps = np.rint(dt / T_NOM).astype(np.int64)
    bad = steps < 1
    if bad.any():
        print(f"  warning: {bad.sum()} edge pairs closer than one clock (glitches?), merged")
        steps[bad] = 1
    n = np.concatenate([[0], np.cumsum(steps)])                  # edge indices on the nominal grid
    # least squares t = a + b n (in float64 with n centred for conditioning)
    nc = n - n.mean()
    b = np.dot(nc, t - t.mean()) / np.dot(nc, nc)
    a = t.mean() - b * n.mean()
    resid = t - (a + b * n)
    # refine: re-snap the edges with the fitted period (drift corrected), once
    n2 = np.rint((t - a) / b).astype(np.int64)
    if not np.array_equal(n2, n):
        dup = np.diff(n2) < 1
        print(f"  refit moved {np.count_nonzero(n2 != n)} edges ({dup.sum()} collisions)")
        n = n2
        nc = n - n.mean()
        b = np.dot(nc, t - t.mean()) / np.dot(nc, nc)
        a = t.mean() - b * n.mean()
        resid = t - (a + b * n)
    N = int(n[-1]) + 1
    bits = np.zeros(N, dtype=np.uint8)
    # level after edge k holds for clocks n[k] .. n[k+1]-1; before the first edge: the initial state
    marks = np.zeros(N, dtype=np.uint8)
    marks[n] = 1
    # parity in chunks (the cumsum of 180 M uint8 would need int32: do it 32 M at a time)
    carry = init & 1
    CH = 1 << 25
    for s in range(0, N, CH):
        c = np.cumsum(marks[s:s + CH], dtype=np.int32)
        bits[s:s + CH] = ((c + carry) & 1).astype(np.uint8)
        carry = (carry + int(c[-1])) & 1
    return bits, b, resid.std(), n


def find_phase(bits, P, nbits=6_000_000):
    """ the start phase of the sample periods.  Any 256 consecutive clocks inside one period hold
        exactly `sample` ones, so the 256-clock running sum r[k] only changes where the window
        straddles a period boundary b: k in [b - 255, b].  The histogram of those k modulo P is an
        interval of 256 bins whose upper end is the phase. """
    M = min(len(bits), nbits)
    c = np.cumsum(bits[:M], dtype=np.int32)
    r = c[256:] - c[:-256]
    ch = np.flatnonzero(np.diff(r)) + 1
    h = np.bincount(ch % P, minlength=P) > 0
    if h.all() or not h.any():
        return 0, float("nan")
    # the longest circular run of empty bins: the occupied interval ends just before it starts
    hh = np.concatenate([h, h])
    best, run, start = (0, 0), 0, 0
    for i, v in enumerate(hh):
        if not v:
            if run == 0:
                start = i
            run += 1
            if run > best[0]:
                best = (run, start)
        else:
            run = 0
    phi = best[1] % P                                 # first empty bin after the occupied interval
    w = bits[phi:phi + (M - phi) // P * P].reshape(-1, P).sum(axis=1).astype(float) * 256 / P
    return phi, np.abs(w - np.rint(w)).max()


def period_means(bits, P, phi):
    K = (len(bits) - phi) // P
    w = bits[phi:phi + K * P].reshape(K, P).sum(axis=1).astype(float)
    return w * 256 / P                       # the sample estimate in LSB


def decimate_boxcar(bits, D):
    K = len(bits) // D
    return bits[:K * D].reshape(K, D).mean(axis=1)


def spectrum_dbfs(x, fs):
    """ Hann FFT in dBFS: 0 dBFS = a sine of amplitude 0.5 of the pin's 0..1 """
    x = x - x.mean()
    w = np.hanning(len(x))
    X = np.fft.rfft(x * w)
    f = np.fft.rfftfreq(len(x), 1 / fs)
    amp = 2 * np.abs(X) / w.sum()
    return f, 20 * np.log10(np.maximum(amp / 0.5, 1e-15)), amp


def band_power(f, amp, lo, hi, exclude=()):
    m = (f >= lo) & (f <= hi)
    for a, b in exclude:
        m &= ~((f >= a) & (f <= b))
    return (amp[m] ** 2).sum() / 2          # sine amplitude -> power


def image_levels(f, amp, f0, fs_list, bw):
    """ the level of the images at fs +- f0 relative to the tone, for each fs """
    ENBW = 1.5
    tone = band_power(f, amp, f0 - bw, f0 + bw) / ENBW
    out = {}
    for fs in fs_list:
        for fi in (fs - f0, fs + f0):
            if fi < f[-1]:
                out[fi] = 10 * np.log10(band_power(f, amp, fi - bw, fi + bw) / ENBW / tone)
    return out


def tone_metrics(f, amp, f0_nom, fmax_list=(4e3, 20e3)):
    """ the tone (parabolic interpolation of the peak near f0), SNR / THD / SINAD in 20 Hz .. fmax """
    df = f[1] - f[0]
    sel = (f > f0_nom * 0.9) & (f < f0_nom * 1.1)
    k = np.argmax(np.where(sel, amp, 0))
    a0, a1, a2 = np.log(amp[k - 1] + 1e-30), np.log(amp[k] + 1e-30), np.log(amp[k + 1] + 1e-30)
    d = 0.5 * (a0 - a2) / (a0 - 2 * a1 + a2) if (a0 - 2 * a1 + a2) != 0 else 0.0
    f0 = f[k] + d * df
    bw = max(12 * df, 3.0)                                      # the Hann lobe + leakage margin
    ENBW = 1.5                                                  # Hann: a band sum of amp^2 / 2 is 1.5 x the power
    tone = band_power(f, amp, f0 - bw, f0 + bw) / ENBW
    out = {"f0": f0, "tone_dbfs": 10 * np.log10(tone / 0.125)}   # 0.125 = power of a 0.5-amplitude sine
    for fmax in fmax_list:
        harm = [(h * f0 - bw, h * f0 + bw) for h in range(2, int(fmax // f0) + 1)]
        hp = sum(band_power(f, amp, a, b) for a, b in harm) / ENBW
        rest = band_power(f, amp, 20, fmax, exclude=[(f0 - bw, f0 + bw)] + harm) / ENBW
        tag = f"{int(fmax / 1e3)}k"
        out[f"snr_{tag}"] = 10 * np.log10(tone / rest)
        out[f"thd_{tag}"] = 10 * np.log10(hp / tone) if hp > 0 else -200
        out[f"sinad_{tag}"] = 10 * np.log10(tone / (rest + hp))
    return out


def rc_chain(bits_u8, chunk=1 << 24):
    """ first-order 200 kHz RC, then a 4th-order Butterworth at 20 kHz, at the full rate, chunked;
        returns the 20 kHz output decimated to 48 kHz and the RC-only output decimated by 25 (2.4 MHz) """
    b1, a1 = signal.butter(1, 200e3, fs=FS)
    b2, a2 = signal.butter(4, 20e3, fs=FS)
    z1 = signal.lfilter_zi(b1, a1) * 0.5
    z2 = signal.lfilter_zi(b2, a2) * 0.5
    out48, rc25 = [], []
    D48, D25 = int(FS / 48e3), 25
    for s in range(0, len(bits_u8), chunk):
        x = bits_u8[s:s + chunk].astype(np.float64)
        y1, z1 = signal.lfilter(b1, a1, x, zi=z1)
        y2, z2 = signal.lfilter(b2, a2, y1, zi=z2)
        rc25.append(y1[::D25])
        out48.append(y2[::D48])
    return np.concatenate(out48), np.concatenate(rc25)


def analyse_waveform(x, rate, fs, tone, title, wav, png, extra_note="", analog=False):
    """ x: a duty-cycle (0..1) or voltage waveform at `rate`; the in-band spectrum, tone metrics,
        image levels, the audio through RC 200 kHz + 4th-order 20 kHz to 48 kHz, the plots """
    full = (x.max() - x.min()) if analog else 1.0        # analog: dBFS relative to the swing seen (the rail-to-rail node); duty: 0..1
    ylab = "V" if analog else "duty cycle (0..1)"
    xn = (x - x.mean()) / full
    f, db, amp = spectrum_dbfs(xn, rate)
    res = {}
    if tone:
        res = tone_metrics(f, amp, tone)
        bw = max(12 * (f[1] - f[0]), 3.0)
        res["images"] = image_levels(f, amp, res["f0"], sorted({fs, 8000.0, 48000.0}), bw)
        print(f"  tone {res['f0']:.3f} Hz at {res['tone_dbfs']:.2f} dBFS; 20 Hz-4 kHz: SNR {res['snr_4k']:.1f} dB, THD {res['thd_4k']:.1f} dB, "
              f"SINAD {res['sinad_4k']:.1f} dB; 20 Hz-20 kHz: SNR {res['snr_20k']:.1f} dB, THD {res['thd_20k']:.1f} dB, SINAD {res['sinad_20k']:.1f} dB")
        print("  images relative to the tone: " + ", ".join(f"{k / 1e3:.0f} kHz {v:+.1f} dBc" for k, v in res["images"].items()))
    # audio
    b1, a1 = signal.butter(1, 200e3, fs=rate) if rate > 1e6 else (None, None)
    y = signal.lfilter(b1, a1, xn) if b1 is not None else xn
    b2, a2 = signal.butter(4, 20e3, fs=rate)
    y = signal.lfilter(b2, a2, y)
    up, down = 48000, int(round(rate))
    g = np.gcd(up, down)
    y48 = signal.resample_poly(y, up // g, down // g) if down // g > 1 else y
    if wav:
        w = y48 - y48.mean()
        w = w / max(np.abs(w).max(), 1e-9) * 0.9
        wavfile.write(wav, 48000, (w * 32767).astype(np.int16))
        print(f"  wrote {wav}: {len(w) / 48000:.2f} s at 48 kHz")
    if png:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        tms = np.arange(len(x)) / rate * 1e3
        fig, ax = plt.subplots(2, 1, figsize=(11, 7))
        m = tms <= min(tms[-1], 40.0)
        ax[0].plot(tms[m], x[m], lw=0.4, label=f"node waveform ({rate / 1e6:.1f} MS/s){extra_note}")
        t48 = np.arange(len(y48)) / 48e3 * 1e3
        m48 = t48 <= min(tms[-1], 40.0)
        ax[0].plot(t48[m48], y48[m48] * full + x.mean(), lw=0.8, label="RC 200 kHz + 4th-order 20 kHz (the WAV)")
        ax[0].set_title(f"{title}: the first 40 ms"); ax[0].set_xlabel("ms"); ax[0].set_ylabel(ylab)
        ax[0].legend(loc="upper right", fontsize=8)
        a, b = 10.0, 13.0
        m = (tms >= a) & (tms <= b); m48 = (t48 >= a) & (t48 <= b)
        ax[1].plot(tms[m], x[m], lw=0.5, label="node waveform")
        ax[1].plot(t48[m48], y48[m48] * full + x.mean(), lw=0.9, label="filtered (the WAV)")
        ax[1].set_title(f"{a:.0f}-{b:.0f} ms"); ax[1].set_xlabel("ms"); ax[1].set_ylabel(ylab)
        ax[1].legend(loc="upper right", fontsize=8)
        fig.tight_layout(); fig.savefig(png + "_time.png", dpi=110); plt.close(fig)
        fig, ax = plt.subplots(2, 1, figsize=(11, 8))
        mm = f <= min(60e3, rate / 2)
        ax[0].plot(f[mm], db[mm], lw=0.5)
        ax[0].set_xlim(0, min(60e3, rate / 2)); ax[0].set_ylim(-120, 5); ax[0].grid(True, lw=0.3)
        ax[0].set_xlabel("Hz"); ax[0].set_ylabel("dBFS per bin")
        if res:
            ax[0].set_title(f"{title}: 0-60 kHz (Hann, {f[1] - f[0]:.2f} Hz bins): tone {res['f0']:.2f} Hz, SINAD {res['sinad_4k']:.1f} dB / THD {res['thd_4k']:.1f} dB "
                            f"in 20 Hz-4 kHz; images " + ", ".join(f"{k / 1e3:.0f} k {v:+.0f} dBc" for k, v in res["images"].items()))
            for k, v in res["images"].items():
                ax[0].annotate(f"{v:+.0f} dBc", (k, db[np.argmin(np.abs(f - k))]), textcoords="offset points", xytext=(0, 8), ha="center", fontsize=7)
        else:
            ax[0].set_title(f"{title}: 0-60 kHz")
        mm = f <= 20e3
        ax[1].plot(f[mm], db[mm], lw=0.5)
        ax[1].set_xlim(0, 20e3); ax[1].set_ylim(-120, 5); ax[1].grid(True, lw=0.3); ax[1].set_xlabel("Hz"); ax[1].set_ylabel("dBFS per bin")
        ax[1].set_title("0-20 kHz")
        fig.tight_layout(); fig.savefig(png + "_spectrum.png", dpi=110); plt.close(fig)
        print(f"  wrote {png}_time.png, {png}_spectrum.png")
    return res, f, db, amp


def node_mode(path, fs, tone, wav, png, title, seconds):
    P = int(round(FS / fs))
    init, t0, t1, t = load_saleae(path)
    print(f"{path}: {len(t)} edges in {t1 - t0:.3f} s ({len(t) / (t1 - t0) / 1e6:.2f} M edges/s), initial state {init}")
    if len(t) < 1000:
        print("  too few edges: the pin is not toggling"); return
    if seconds:
        t = t[t < t[0] + seconds]
    h, e, dt = interval_histogram(t)
    short = np.count_nonzero(dt < 8e-9)
    print(f"  edge intervals: {short} of {len(dt)} shorter than 8 ns ({100 * short / len(dt):.1f} %), "
          f"median {np.median(dt) * 1e9:.1f} ns; histogram peaks (ns): " +
          ", ".join(f"{e[i] * 1e9:.0f}" for i in np.argsort(h)[-4:][::-1]))
    W = 25 / FS
    duty, tt, Hk, lvl0 = duty_bins(init, t, W)
    rate = FS / 25
    print(f"  node duty cycle in {len(duty)} bins of 25 clocks ({len(duty) / rate:.3f} s): mean {duty.mean():.4f}")
    res, f, db, amp = analyse_waveform(duty, rate, fs, tone, title, wav, png, extra_note=" = duty cycle per 25 clocks")
    # the clock from the tone (the tone is f = fs / 8, fs / 18.18.., exact in clock units)
    eps = 0.0
    if tone and res:
        eps = res["f0"] / tone - 1
        print(f"  clock from the tone: {(1 + eps) * 60:.6f} MHz ({eps * 1e6:+.1f} ppm)")
    Ps = P / (FS * (1 + eps))                       # the sample period in seconds
    # per-period duty: the phase that maximises the staircase's step energy
    K = int((tt[-1] - 2 * Ps) / Ps)
    best = None
    for step, centre, span in ((Ps / 60, Ps / 2, Ps), (Ps / 3000, None, Ps / 30)):
        if centre is None:
            centre = best[1]
        phis = np.arange(centre - span / 2, centre + span / 2, step)
        for phi in phis:
            if phi < 0:
                continue
            b = phi + np.arange(K + 1) * Ps
            m = np.diff(high_time(tt, Hk, lvl0, b)) / Ps
            score = np.sum(np.diff(m) ** 2)
            if best is None or score > best[0]:
                best = (score, phi, m)
    m = best[2] * 256
    err = m - np.rint(m)
    print(f"  per-period duty x 256 ({K} periods of {P} clocks, phase {best[1] * 1e6:.2f} us): {m.min():.1f}..{m.max():.1f}, "
          f"distance from an integer: rms {err.std():.3f} LSB, max {np.abs(err).max():.3f} LSB "
          f"(a clean node: < {256 / P:.3f}; the slowed node: the duty cycle, not the bit count)")
    if png:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        fig, ax = plt.subplots(2, 1, figsize=(11, 7))
        ax[0].bar(e[:-1] * 1e9, h, width=2, align="edge")
        for k in range(1, 6):
            ax[0].axvline(k * 1e9 / FS, color="C3", lw=0.6, ls="--")
        ax[0].set_xlabel("edge interval, ns (dashed: 1..5 clocks of 60 MHz)"); ax[0].set_ylabel("count")
        ax[0].set_title(f"{title}: edge-interval histogram of the node, {len(dt)} intervals, {short} shorter than 8 ns")
        # a 5 us raster of the node's digital view around 11.5 ms
        c = 11.5e-3
        sel = (tt >= c) & (tt < c + 5e-6)
        tsel = np.concatenate([[c], tt[sel], [c + 5e-6]])
        k0 = np.searchsorted(tt, c, side="right") - 1
        lv = [(lvl0 + 1 + k0) & 1]
        for _ in range(len(tsel) - 2):
            lv.append(lv[-1] ^ 1)
        lv.append(lv[-1])
        ax[1].step((tsel - c) * 1e6, lv, where="post", lw=0.8)
        ax[1].set_ylim(-0.1, 1.1); ax[1].set_xlabel("us"); ax[1].set_title("5 us of the node as the Saleae's comparator sees it (11.5 ms into the capture)")
        fig.tight_layout(); fig.savefig(png + "_edges.png", dpi=110); plt.close(fig)
        print(f"  wrote {png}_edges.png")


def analog_mode(path, fs, tone, wav, png, title, seconds):
    rate, x = load_saleae_analog(path)
    if seconds:
        x = x[:int(seconds * rate)]
    print(f"{path}: {len(x)} analog samples at {rate / 1e6:.0f} MS/s ({len(x) / rate:.3f} s): {x.min():.3f}..{x.max():.3f} V, mean {x.mean():.3f} V")
    analyse_waveform(x, rate, fs, tone, title, wav, png, extra_note=" (Saleae analog, V)", analog=True)


def main(argv):
    if "--analog" in argv:
        i = argv.index("--analog")
        analog_mode(argv[i + 1], arg(argv, "--fs", 8000, float), arg(argv, "--tone", None, float), arg(argv, "--wav"),
                    arg(argv, "--png"), arg(argv, "--title", "analog"), arg(argv, "--seconds", None, float))
        return
    path = argv[0]
    fs = arg(argv, "--fs", 8000, float)
    if "--exact" not in argv:
        node_mode(path, fs, arg(argv, "--tone", None, float), arg(argv, "--wav"), arg(argv, "--png"),
                  arg(argv, "--title", os.path.basename(os.path.dirname(os.path.abspath(path)))), arg(argv, "--seconds", None, float))
        return
    tone = arg(argv, "--tone", None, float)
    samples_file = arg(argv, "--samples")
    wav = arg(argv, "--wav")
    png = arg(argv, "--png")
    title = arg(argv, "--title", os.path.basename(os.path.dirname(os.path.abspath(path))))
    seconds = arg(argv, "--seconds", None, float)
    P = int(round(FS / fs))

    init, t0, t1, t = load_saleae(path)
    print(f"{path}: {len(t)} edges in {t1 - t0:.3f} s ({len(t) / (t1 - t0) / 1e6:.2f} M edges/s), initial state {init}")
    if len(t) < 1000:
        print("  too few edges: the pin is not toggling"); return
    bits, period, resid, n = recover_bits(init, t0, t1, t, seconds)
    print(f"  bit clock {1 / period / 1e6:.6f} MHz ({(1 / period / FS - 1) * 1e6:+.1f} ppm of 60 MHz), edge residual {resid * 1e9:.2f} ns rms, "
          f"{len(bits)} bits ({len(bits) / FS:.3f} s), mean {bits.mean():.4f}")
    phi, ferr = find_phase(bits, P)
    print(f"  period phase {phi} (max fractional error over the first windows {ferr:.4f} LSB)")
    s_est = period_means(bits, P, phi)
    s_round = np.rint(s_est)
    lsb_err = s_est - s_round
    print(f"  sample period {P} clocks, phase {phi}: {len(s_est)} periods; PDM mean error |ones * 256 / P - sample|: "
          f"max {np.abs(lsb_err).max():.4f} LSB, rms {lsb_err.std():.4f} LSB (theory: within {256 / P:.4f} LSB); "
          f"samples {s_round.min():.0f}..{s_round.max():.0f}, mean {s_round.mean():.2f}")
    if samples_file:
        ref = np.load(samples_file).astype(int)
        # align the recovered samples to the reference by cross-correlation of the first 20000
        a = s_round[:20000] - s_round[:20000].mean()
        r = ref[:len(ref)] - ref.mean()
        c = signal.correlate(r.astype(float), a, mode="valid")
        off = int(np.argmax(c))
        m = min(len(s_round), len(ref) - off)
        d = s_round[:m] - ref[off:off + m]
        print(f"  vs the reference samples: offset {off}, {np.count_nonzero(d == 0)} of {m} equal, max |diff| {np.abs(d).max():.0f}")

    # decimated stream for the in-band spectrum
    D = 75
    xd = decimate_boxcar(bits, D)
    f, db, amp = spectrum_dbfs(xd, FS / D)
    res = {}
    if tone:
        res = tone_metrics(f, amp, tone)
        print(f"  tone {res['f0']:.3f} Hz at {res['tone_dbfs']:.2f} dBFS; 20 Hz-4 kHz: SNR {res['snr_4k']:.1f} dB, THD {res['thd_4k']:.1f} dB, "
              f"SINAD {res['sinad_4k']:.1f} dB; 20 Hz-20 kHz: SNR {res['snr_20k']:.1f} dB, THD {res['thd_20k']:.1f} dB, SINAD {res['sinad_20k']:.1f} dB")
        # the amplitude from the recovered samples
        amp_lsb = (s_round.max() - s_round.min()) / 2
        print(f"  recovered sample swing {s_round.min():.0f}..{s_round.max():.0f} (amplitude {amp_lsb:.1f} LSB, table 26..230)")

    # the audio: RC 200 kHz -> 4th-order 20 kHz -> 48 kHz
    y48, rc25 = rc_chain(bits)
    if wav:
        y = y48 - y48.mean()
        y = y / max(np.abs(y).max(), 1e-9) * 0.9
        wavfile.write(wav, 48000, (y * 32767).astype(np.int16))
        print(f"  wrote {wav}: {len(y) / 48000:.2f} s at 48 kHz")

    if png:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        # ---- time plot ----
        fig, ax = plt.subplots(3, 1, figsize=(11, 9))
        t25 = np.arange(len(rc25)) * 25 / FS * 1e3
        show_ms = min(len(rc25) * 25 / FS * 1e3, 40.0)
        m = t25 <= show_ms
        ax[0].plot(t25[m], rc25[m], lw=0.5, label="PDM through RC 200 kHz (board capture)")
        ts = (phi + np.arange(len(s_round)) * P) / FS * 1e3
        ms = ts <= show_ms
        ax[0].step(ts[ms], s_round[ms] / 256.0, where="post", lw=0.8, alpha=0.7, label="recovered samples / 256")
        ax[0].set_title(f"{title}: the first {show_ms:.0f} ms of the capture"); ax[0].set_xlabel("ms"); ax[0].set_ylabel("pin mean (0..1)")
        ax[0].legend(loc="upper right", fontsize=8)
        a, b = 10.0, 13.0
        m = (t25 >= a) & (t25 <= b)
        y48t = np.arange(len(y48)) / 48e3 * 1e3
        m48 = (y48t >= a) & (y48t <= b)
        ax[1].plot(t25[m], rc25[m], lw=0.7, label="PDM, RC 200 kHz")
        ax[1].plot(y48t[m48], y48[m48], lw=0.9, label="RC 200 kHz + 4th-order 20 kHz (the WAV)")
        ax[1].set_title(f"{a:.0f}-{b:.0f} ms, the filtered stream"); ax[1].set_xlabel("ms"); ax[1].set_ylabel("pin mean (0..1)")
        ax[1].legend(loc="upper right", fontsize=8)
        c = int(11.5e-3 * FS)
        us = np.arange(c, c + 300)
        ax[2].step(us / FS * 1e6, bits[us], where="post", lw=0.8)
        k = (c - phi) // P
        ax[2].set_ylim(-0.1, 1.1)
        ax[2].set_title(f"5 us of the raw PDM bits at {c / FS * 1e3:.2f} ms (sample {s_round[k]:.0f}: "
                        f"{int(bits[phi + k * P:phi + k * P + 256].sum())} ones per 256 clocks)")
        ax[2].set_xlabel("us")
        fig.tight_layout()
        fig.savefig(png + "_time.png", dpi=110); plt.close(fig)
        # ---- spectrum plot ----
        b1, a1 = signal.butter(1, 200e3, fs=FS)
        b2, a2 = signal.butter(1, 20e3, fs=FS)
        W = int(0.1 * FS)
        raw = bits[:W].astype(np.float64)
        rcw = signal.lfilter(b1, a1, raw)
        rcrc = signal.lfilter(b2, a2, rcw)
        fig, ax = plt.subplots(2, 1, figsize=(11, 9))
        for name, x in (("PDM raw", raw), ("PDM, RC 200 kHz", rcw), ("PDM, RC-RC 200 k / 20 kHz", rcrc)):
            fw, dbw, _ = spectrum_dbfs(x, FS)
            edges = np.logspace(2, np.log10(FS / 2), 1501)
            idx = np.searchsorted(fw, edges)
            fo, do = [], []
            for i in range(1500):
                lo, hi = idx[i], max(idx[i + 1], idx[i] + 1)
                if lo >= len(dbw):
                    break
                fo.append(np.sqrt(edges[i] * edges[i + 1])); do.append(dbw[lo:hi].max())
            ax[0].semilogx(fo, do, lw=0.7, label=name)
        ax[0].set_xlim(100, FS / 2); ax[0].set_ylim(-140, 10)
        ax[0].set_title(f"{title}: 100 ms of the board's PDM stream, 100 Hz - 30 MHz (peak envelope per log bin)")
        ax[0].set_xlabel("Hz"); ax[0].set_ylabel("dBFS (0 dBFS = full-swing sine)"); ax[0].grid(True, which="both", lw=0.3)
        ax[0].legend(loc="upper left", fontsize=8)
        mm = f <= 20e3
        ax[1].plot(f[mm], db[mm], lw=0.5, label=f"PDM raw, decimated by {D}, the whole {len(bits) / FS:.1f} s (Hann, {f[1] - f[0]:.2f} Hz bins)")
        ax[1].set_xlim(0, 20e3); ax[1].set_ylim(-140, 10); ax[1].set_xlabel("Hz"); ax[1].set_ylabel("dBFS per bin"); ax[1].grid(True, lw=0.3)
        if res:
            ax[1].set_title(f"0 - 20 kHz: tone {res['f0']:.2f} Hz at {res['tone_dbfs']:.1f} dBFS, SNR {res['snr_4k']:.1f} dB / THD {res['thd_4k']:.1f} dB in 20 Hz-4 kHz, "
                            f"SNR {res['snr_20k']:.1f} dB in 20 Hz-20 kHz")
        else:
            ax[1].set_title("0 - 20 kHz")
        ax[1].legend(loc="upper right", fontsize=8)
        fig.tight_layout()
        fig.savefig(png + "_spectrum.png", dpi=110); plt.close(fig)
        print(f"  wrote {png}_time.png, {png}_spectrum.png")


if __name__ == "__main__":
    main(sys.argv[1:])
