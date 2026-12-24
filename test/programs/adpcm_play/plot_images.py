#!/usr/bin/env python3
"""The 8 kS/s versus 48 kS/s comparison for the blog: the 0-20 kHz spectra of
the board's 1 kHz tone from the Saleae analog captures (the node's voltage
through the ~5 MHz analog front end, linear in the PDM's duty cycle) at
both playback rates, with the image levels at 7 / 9 kHz marked.

    plot_images.py <analog_8k.bin> <analog_48k.bin> <out.png>
"""
import sys

import numpy as np
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from pdm_analyse import load_saleae_analog, spectrum_dbfs, band_power   # noqa: E402


def one(path):
    rate, x = load_saleae_analog(path)
    x = x[:int(1.5 * rate)]
    full = x.max() - x.min()
    f, db, amp = spectrum_dbfs((x - x.mean()) / full, rate)
    return f, db, amp


def level(f, amp, f0, bw=3.0):
    return 10 * np.log10(band_power(f, amp, f0 - bw, f0 + bw) / 1.5)


def main(a8, a48, out):
    fig, ax = plt.subplots(2, 1, figsize=(11, 8), sharex=True)
    for k, (path, fs) in enumerate(((a8, 8000), (a48, 48000))):
        f, db, amp = one(path)
        tone = level(f, amp, 1000)
        m = f <= 20e3
        ax[k].plot(f[m], db[m] - tone, lw=0.5, color=f"C{k}")
        marks = []
        for fi in (7000, 9000, 15000, 17000):
            v = level(f, amp, fi) - tone
            marks.append(f"{fi / 1e3:.0f} kHz {v:+.1f} dBc")
            ax[k].annotate(f"{v:+.1f} dBc", (fi, v), textcoords="offset points", xytext=(0, 10), ha="center", fontsize=8)
        h = [level(f, amp, n * 1000) - tone for n in (2, 3, 4)]
        ax[k].set_ylim(-110, 5)
        ax[k].set_ylabel("dB relative to the 1 kHz tone")
        ax[k].grid(True, lw=0.3)
        ax[k].set_title(f"1 kHz tone played at {fs / 1e3:.0f} kS/s (board, Saleae analog 50 MS/s): "
                        f"{', '.join(marks[:2])}; H2 {h[0]:+.1f}, H3 {h[1]:+.1f}, H4 {h[2]:+.1f} dBc")
    ax[1].set_xlabel("Hz")
    fig.suptitle("PRISM sigma-delta DAC on the Arty: the same 1 kHz tone, 8 kS/s (zero-order hold images at 7 / 9 kHz) "
                 "versus the table stepped at 48 kS/s", fontsize=10)
    fig.tight_layout()
    fig.savefig(out, dpi=110)
    print("wrote", out)


if __name__ == "__main__":
    main(*sys.argv[1:4])
