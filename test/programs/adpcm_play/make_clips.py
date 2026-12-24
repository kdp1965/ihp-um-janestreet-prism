#!/usr/bin/env python3
"""Build the IMA ADPCM clip files adpcm_play decodes on the board.

    make_clips.py <in.wav> <out.bin> [--seconds S] [--start T|--busiest] [--level 0.8]
    make_clips.py --tone <hz> <rate> <seconds> <out.bin> [--level 0.8]

The WAV is 16-bit mono (afconvert -f WAVE -d LEI16@8000 -c 1 in.m4a out.wav).
The excerpt (the loudest S-second window by RMS unless --start is given) is
scaled so its peak is `level` of full scale (80 %: nothing clips in the
8-bit DAC), encoded with the reference IMA coder the chroma is tested
against (test/user_peripherals/prism/adpcm_model.py: bit-exact), and
written as

    "PADP"  u32 rate  u32 samples  u32 hash   then the nibbles, two per byte,
    the earlier sample in the low nibble

where hash is the rotate-left-5-xor over the decoded samples in offset
binary (pred + 32768, 16 bits), as main.c computes it from the CRC register.
With --pcm DIR also writes DIR/<clip>.pcm.npy (the decoded 16-bit samples, for the analysis).
"""
import os
import struct
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "user_peripherals", "prism"))
import adpcm_model as adpcm   # noqa: E402

MAGIC = b"PADP"
PCM_DIR = None            # --pcm DIR: also save the decoded 16-bit samples there as <clip>.pcm.npy (for the analysis)


def hash_samples(pcm):
    h = 0
    for v in pcm:
        h = (((h << 5) | (h >> 27)) & 0xFFFFFFFF) ^ ((int(v) + 32768) & 0xFFFF)
    return h


def encode_clip(pcm, rate, out):
    pcm = [int(v) for v in pcm]
    st = adpcm.ImaState()
    nibbles, decoded = [], []
    for v in pcm:
        n = st.encode(v)
        nibbles.append(n)
        decoded.append(st.predictor)
    if len(nibbles) & 1:
        nibbles.append(0); decoded.append(st.decode(0))      # (never: the lengths below are even)
    packed = bytes(nibbles[i] | (nibbles[i + 1] << 4) for i in range(0, len(nibbles), 2))
    n = len(nibbles)
    h = hash_samples(decoded)
    with open(out, "wb") as f:
        f.write(MAGIC + struct.pack("<III", rate, n, h) + packed)
    if PCM_DIR:
        np.save(os.path.join(PCM_DIR, os.path.basename(out) + ".pcm.npy"), np.array(decoded, dtype=np.int16))
    err = np.array(decoded) - np.array(pcm[:n])
    sig = np.sqrt(np.mean(np.array(pcm[:n], dtype=float) ** 2))
    noise = np.sqrt(np.mean(err.astype(float) ** 2))
    print(f"{out}: {n} samples at {rate} Hz ({n / rate:.1f} s), {16 + len(packed)} bytes, hash {h:08x}, "
          f"peak {max(abs(v) for v in pcm)}, coder SNR {20 * np.log10(sig / noise):.1f} dB, "
          f"first samples {decoded[:4]}, final index {st.index}")


def read_wav(path):
    """ 16-bit mono WAV (afconvert writes WAVE_FORMAT_EXTENSIBLE, which the wave module refuses) """
    from scipy.io import wavfile
    rate, data = wavfile.read(path)
    assert data.dtype == np.int16 and data.ndim == 1, "16-bit mono WAV wanted"
    return rate, data.astype(float)


def busiest_window(x, rate, seconds):
    """ start index of the loudest `seconds` window (RMS over 1-s blocks) """
    blk = rate
    nb = len(x) // blk
    rms = np.array([np.sqrt(np.mean(x[k * blk:(k + 1) * blk] ** 2)) for k in range(nb)])
    w = int(seconds)
    best = max(range(nb - w), key=lambda k: rms[k:k + w].mean())
    return best * blk


def main(argv):
    global PCM_DIR
    level = float(argv[argv.index("--level") + 1]) if "--level" in argv else 0.8
    if "--pcm" in argv:
        PCM_DIR = argv[argv.index("--pcm") + 1]
        os.makedirs(PCM_DIR, exist_ok=True)
    if argv[0] == "--tone":
        hz, rate, secs, out = float(argv[1]), int(argv[2]), float(argv[3]), argv[4]
        n = int(secs * rate) & ~1
        t = np.arange(n) / rate
        pcm = np.round(level * 32767 * np.sin(2 * np.pi * hz * t)).astype(int)
        encode_clip(pcm, rate, out)
        return
    src, out = argv[0], argv[1]
    secs = float(argv[argv.index("--seconds") + 1]) if "--seconds" in argv else 25.0
    rate, x = read_wav(src)
    n = int(secs * rate) & ~1
    if "--start" in argv:
        a = int(float(argv[argv.index("--start") + 1]) * rate)
    else:
        a = busiest_window(x, rate, secs)
    seg = x[a:a + n]
    seg = seg - seg.mean()
    seg = seg * (level * 32767 / np.max(np.abs(seg)))
    print(f"{src}: excerpt {a / rate:.1f}-{(a + n) / rate:.1f} s, rms {np.sqrt(np.mean(seg ** 2)) / 32768:.3f} FS")
    encode_clip(np.round(seg).astype(int), rate, out)


if __name__ == "__main__":
    main(sys.argv[1:])
