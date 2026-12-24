#!/usr/bin/env python3
"""MFM floppy model for the PRISM flux chromas (chroma_mfm_flux / _play / _dec).

Pure Python, no cocotb: it is imported by the cocotb tests and runs stand-alone
on real flux captures (python3 -I mfm_model.py <file>).

    IBM track format      ibm_track_slice(), sector(), idam(), crc16()
    MFM coding            mfm_encode(), raw_to_intervals(), intervals_to_clocks()
    the capture format    capture_bytes(), CAPTURE_UNIT, interval_from_byte()
    the decoder           decode_intervals(), classify(), parse_stream()
    real flux             kryoflux_track(), scp_track_block(), scp_mini_image(),
                          flux_to_clocks(), index_slice(), histogram()

Units.  A "cell" is one data bit time: 2 us at 500 kb/s (HD, CELL_HD = 120
clocks of the 60 MHz PRISM clock), 4 us at 250 kb/s (DD, CELL_DD = 240).  A
"half cell" is one raw MFM bit slot (1 us HD); flux transitions are 2, 3 or
4 half cells apart = 1, 1.5, 2 cells = 120 / 180 / 240 clocks on an HD disk
and 240 / 360 / 480 on a DD disk.  The capture chroma records
floor(T / 2) - 1 for an interval of T clocks (CAPTURE_UNIT = 2 clocks,
CAPTURE_OFFSET = 1 unit): 59 / 89 / 119 HD, 119 / 179 / 239 DD.
"""

import math
import os
import random
import struct
import sys

CLK_HZ = 60_000_000
CELL_HD = 120            # clocks per data cell at 500 kb/s
CELL_DD = 240            # 250 kb/s

# ---- IBM MFM track format ---------------------------------------------------

GAP_BYTE = 0x4E
SYNC_BYTE = 0x00
A1 = 0xA1
IDAM = 0xFE
DAM = 0xFB
A1_RAW = 0x4489                          # A1 with the clock bit between bits 5 and 4 missing
RAW_C2 = 0x5224                          # C2 index mark (not used by the chromas)


def crc16(data, init=0xFFFF, poly=0x1021):
    """CRC-16/CCITT as the FDC computes it: MSB first, no reflection, no xor-out."""
    crc = init
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ poly) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def idam(c, h, r, n=2):
    """The ID record from the first A1 to the CRC: bytes, CRC included."""
    body = [A1, A1, A1, IDAM, c, h, r, n]
    crc = crc16(body)
    return body + [crc >> 8, crc & 0xFF]


def dam(data, mark=DAM):
    body = [A1, A1, A1, mark] + list(data)
    crc = crc16(body)
    return body + [crc >> 8, crc & 0xFF]


def ibm_track_slice(c=0, h=0, r=1, data=None, n=2, gap3=22, lead=16, tail=16, marks=None):
    """One sector's worth of track as (bytes, marks): lead gap, sync, ID
    record, gap 2, sync, data record, tail gap.  `marks` collects the byte
    indexes whose A1s are written with the missing clock."""
    if data is None:
        data = [(i * 7 + 3) & 0xFF for i in range(128 << n)]
    assert len(data) == 128 << n
    out = []
    marks = [] if marks is None else marks

    def put(bs, sync_marks=0):
        for i in range(sync_marks):
            marks.append(len(out) + i)
        out.extend(bs)

    put([GAP_BYTE] * lead)
    put([SYNC_BYTE] * 12)
    put(idam(c, h, r, n), 3)
    put([GAP_BYTE] * gap3)
    put([SYNC_BYTE] * 12)
    put(dam(data), 3)
    put([GAP_BYTE] * tail)
    return out, marks


# ---- MFM coding --------------------------------------------------------------

def mfm_encode(data, marks=(), prev_bit=0):
    """Bytes to raw MFM bits (clock, data, clock, data ...), MSB first.  A byte
    whose index is in `marks` is an A1 sync mark (raw 0x4489)."""
    raw = []
    marks = set(marks)
    for i, b in enumerate(data):
        if i in marks:
            assert b == A1
            raw.extend((A1_RAW >> (15 - k)) & 1 for k in range(16))
            prev_bit = 1
            continue
        for k in range(7, -1, -1):
            d = (b >> k) & 1
            raw.append(1 if (prev_bit == 0 and d == 0) else 0)     # clock
            raw.append(d)                                           # data
            prev_bit = d
    return raw


def mfm_decode_raw(raw):
    """Raw bits (already aligned: raw[0] is a clock bit) to bytes."""
    data_bits = raw[1::2]
    return [sum(data_bits[i + k] << (7 - k) for k in range(8)) for i in range(0, len(data_bits) - 7, 8)]


def raw_to_intervals(raw):
    """Raw bits to the list of flux intervals in half cells (2, 3 or 4 in legal
    MFM), from the first 1 to the last 1, plus the position of the first 1."""
    ones = [i for i, b in enumerate(raw) if b]
    return [b - a for a, b in zip(ones, ones[1:])], ones[0] if ones else None


def intervals_to_clocks(half_cells, cell_clocks=CELL_HD, speed=1.0, jitter=0.0, seed=1):
    """Half-cell intervals to clocks: cell_clocks per data cell (120 HD, 240 DD),
    the drive running `speed` times nominal, Gaussian jitter of `jitter`
    clocks (1 sigma) on every transition time.  Integer clocks, cumulative
    rounding so the speed error does not accumulate."""
    rnd = random.Random(seed)
    t = 0.0
    times = [0]
    half = cell_clocks / 2.0 * speed
    for hc in half_cells:
        t += hc * half
        times.append(int(round(t + (rnd.gauss(0.0, jitter) if jitter else 0.0))))
    out = [b - a for a, b in zip(times, times[1:])]
    assert min(out) > 40, "jitter made a flux interval too short for the pulse"
    return out


# ---- the capture format ------------------------------------------------------

CAPTURE_UNIT = 2          # clocks per unit
CAPTURE_OFFSET = 1        # units lost per flux (the export clock)
CAPTURE_MAX = 255         # saturation: a gap of 255 units (8.5 us) or more
MARK_INDEX_FALL = 0x00    # INDEX fell (a revolution starts)
MARK_INDEX_RISE = 0x01


def capture_byte(t_clocks):
    """What chroma_mfm_flux pushes for an interval of t clocks."""
    return min(CAPTURE_MAX, max(0, t_clocks // CAPTURE_UNIT - CAPTURE_OFFSET))


def capture_bytes(clocks):
    return [capture_byte(t) for t in clocks]


def interval_from_byte(b):
    """The nominal interval in clocks a capture byte stands for (within one clock)."""
    return (b + CAPTURE_OFFSET) * CAPTURE_UNIT


def strip_markers(stream):
    """Capture bytes without the index markers; returns (intervals, index positions)."""
    out, idx = [], []
    for b in stream:
        if b in (MARK_INDEX_FALL, MARK_INDEX_RISE):
            if b == MARK_INDEX_FALL:
                idx.append(len(out))
        else:
            out.append(b)
    return out, idx


# ---- the decoder (the reference for the chroma and for software decode) --------

def thresholds(cell_clocks):
    """(T1, T2) in clocks: the S / M and M / L boundaries at 1.25 and 1.75 cells."""
    return int(round(1.25 * cell_clocks)), int(round(1.75 * cell_clocks))


def classify(t, t1, t2):
    """An interval in clocks to 2, 3 or 4 half cells."""
    return 2 if t < t1 else 3 if t < t2 else 4


def decode_intervals(clocks, cell_clocks, t1=None, t2=None):
    """Flux intervals (clocks) to the raw bit stream: a 1 then n - 1 zeros per
    interval, the first flux taken as a 1."""
    if t1 is None:
        t1, t2 = thresholds(cell_clocks)
    raw = [1]
    for t in clocks:
        raw.extend([0] * (classify(t, t1, t2) - 1))
        raw.append(1)
    return raw


def find_syncs(raw):
    """Positions in the raw stream where an A1 mark (0x4489) ends."""
    v = 0
    out = []
    for i, b in enumerate(raw):
        v = ((v << 1) | b) & 0xFFFF
        if v == A1_RAW and i >= 15:
            out.append(i + 1)
    return out


def parse_stream(raw):
    """Raw bits to the records of an IBM track: a list of dicts with kind
    ('id' / 'data' / 'unknown'), the fields, the CRC check and the byte
    position.  Each run of A1 marks is followed by the address mark."""
    syncs = find_syncs(raw)
    recs = []
    i = 0
    while i < len(syncs):
        # a run of consecutive A1s (16 raw bits apart)
        j = i
        while j + 1 < len(syncs) and syncs[j + 1] - syncs[j] == 16:
            j += 1
        start = syncs[j]                      # the raw bit after the last A1
        n_a1 = j - i + 1
        bytes_after = mfm_decode_raw(raw[start:start + 16 * 600])
        rec = {"pos": start, "a1s": n_a1}
        if bytes_after and bytes_after[0] == IDAM and len(bytes_after) >= 7:
            c, h, r, n = bytes_after[1:5]
            crc = (bytes_after[5] << 8) | bytes_after[6]
            rec.update(kind="id", c=c, h=h, r=r, n=n, crc=crc,
                       crc_ok=crc16([A1] * 3 + bytes_after[:7]) == 0)
        elif bytes_after and bytes_after[0] in (DAM, 0xF8) and len(bytes_after) >= 3:
            # the size comes from the preceding ID record (512 if none)
            n = 2
            for p in reversed(recs):
                if p.get("kind") == "id":
                    n = p["n"]
                    break
            size = 128 << n
            if len(bytes_after) >= 1 + size + 2:
                body = bytes_after[:1 + size]
                crc = (bytes_after[1 + size] << 8) | bytes_after[2 + size]
                rec.update(kind="data", mark=bytes_after[0], data=body[1:], crc=crc,
                           crc_ok=crc16([A1] * 3 + body + [crc >> 8, crc & 0xFF]) == 0)
            else:
                rec.update(kind="data", mark=bytes_after[0], data=bytes_after[1:], crc=None, crc_ok=False)
        else:
            rec.update(kind="unknown", first=bytes_after[:4])
        recs.append(rec)
        i = j + 1
    return recs


def decode_capture(stream, cell_clocks):
    """Capture bytes (markers allowed) to the records."""
    units, _ = strip_markers(stream)
    clocks = [interval_from_byte(b) for b in units]
    return parse_stream(decode_intervals(clocks, cell_clocks))


def histogram(clocks, cell_clocks, bins_per_cell=None):
    """(centres in clocks, counts) over 0.5 .. 2.5 cells, one clock per bin,
    and the three peaks as (centre, fwhm, fraction) tuples."""
    lo, hi = cell_clocks // 2, cell_clocks * 5 // 2
    counts = {}
    for t in clocks:
        if lo <= t <= hi:
            counts[t] = counts.get(t, 0) + 1
    peaks = []
    total = max(1, sum(counts.values()))
    for k in (1.0, 1.5, 2.0):
        c = k * cell_clocks
        win = {t: n for t, n in counts.items() if abs(t - c) <= 0.25 * cell_clocks}
        if not win:
            peaks.append((None, None, 0.0))
            continue
        n = sum(win.values())
        mean = sum(t * m for t, m in win.items()) / n
        var = sum((t - mean) ** 2 * m for t, m in win.items()) / n
        peaks.append((mean, 2.355 * math.sqrt(var), n / total))
    return counts, peaks


# ---- real flux: KryoFlux stream files -----------------------------------------

KF_SCK_DEFAULT = 18432000 * 73 / 14 / 2      # 24.027428 MHz


def kryoflux_track(path):
    """A KryoFlux stream file to (flux intervals in sample ticks, index
    positions as flux list indexes, sample clock in Hz).  Index positions are
    the flux whose interval the index pulse falls in."""
    data = open(path, "rb").read()
    flux = []
    index_stream_pos = []
    sck = KF_SCK_DEFAULT
    i = 0
    acc = 0
    n = len(data)
    pos_of_flux = []                         # stream position of each flux (for the index)
    while i < n:
        b = data[i]
        if b <= 0x07:                        # Flux2
            acc += (b << 8) | data[i + 1]
            flux.append(acc); pos_of_flux.append(i); acc = 0
            i += 2
        elif b == 0x08:                      # Nop1
            i += 1
        elif b == 0x09:
            i += 2
        elif b == 0x0A:
            i += 3
        elif b == 0x0B:                      # Ovl16
            acc += 0x10000
            i += 1
        elif b == 0x0C:                      # Flux3
            acc += (data[i + 1] << 8) | data[i + 2]
            flux.append(acc); pos_of_flux.append(i); acc = 0
            i += 3
        elif b == 0x0D:                      # OOB
            typ = data[i + 1]
            size = data[i + 2] | (data[i + 3] << 8)
            body = data[i + 4:i + 4 + size]
            if typ == 0x02 and size >= 12:   # Index: stream pos, sample counter, index counter
                spos, scnt, icnt = struct.unpack("<III", body[:12])
                index_stream_pos.append(spos)
            elif typ == 0x04:                # KFInfo text
                txt = body.split(b"\x00")[0].decode("ascii", "replace")
                for part in txt.split(","):
                    part = part.strip()
                    if part.startswith("sck="):
                        sck = float(part[4:])
            elif typ == 0x0D:                # EOF
                break
            i += 4 + size
        else:                                # Flux1
            acc += b
            flux.append(acc); pos_of_flux.append(i); acc = 0
            i += 1
    # index -> the first flux whose stream position is >= the index position
    idx = []
    k = 0
    for spos in index_stream_pos:
        while k < len(pos_of_flux) and pos_of_flux[k] < spos:
            k += 1
        idx.append(k)
    return flux, idx, sck


# ---- real flux: SuperCard Pro track blocks -----------------------------------

def scp_track_block(path, header_path=None):
    """One SCP 'TRK' block (as cut out of an .scp file) to (flux intervals in
    sample ticks, index positions as flux indexes, sample clock in Hz, the
    per-revolution (index time ticks, flux count) list).  The sample period is
    25 ns * (resolution + 1) from the file header (25 ns without it)."""
    blk = open(path, "rb").read()
    assert blk[:3] == b"TRK", "not an SCP track block"
    res = 0
    revs = 5
    if header_path and os.path.exists(header_path):
        hdr = open(header_path, "rb").read()
        revs = hdr[5]
        res = hdr[11]
    period = 25e-9 * (res + 1)
    entries = [struct.unpack("<III", blk[4 + 12 * r:16 + 12 * r]) for r in range(revs)]
    flux = []
    idx = []
    for (itime, count, off) in entries:
        idx.append(len(flux))
        vals = struct.unpack(">%dH" % count, blk[off:off + 2 * count])
        acc = 0
        for v in vals:
            if v == 0:
                acc += 0x10000
            else:
                flux.append(acc + v)
                acc = 0
    return flux, idx, 1.0 / period, entries


def scp_mini_image(header_path, block_path, track_no, out_path):
    """Write a one-track SCP image (the original header, the block at offset
    0x2B0) so other SCP readers can decode the same track."""
    hdr = bytearray(open(header_path, "rb").read()[:0x2B0])
    blk = open(block_path, "rb").read()
    for t in range(168):
        struct.pack_into("<I", hdr, 16 + 4 * t, 0)
    struct.pack_into("<I", hdr, 16 + 4 * track_no, 0x2B0)
    hdr[6] = track_no                        # start track
    hdr[7] = track_no                        # end track
    # flags: bit 0 index-aligned (keep), bit 2 footer absent; no checksum check (bit 3? leave as is)
    data = bytes(hdr) + blk
    chk = sum(data[0x10:]) & 0xFFFFFFFF
    struct.pack_into("<I", hdr, 12, chk)
    open(out_path, "wb").write(bytes(hdr) + blk)
    return out_path


# ---- real flux to the chroma's clocks ---------------------------------------

def flux_to_clocks(flux_ticks, sample_hz, clk_hz=CLK_HZ):
    """Flux intervals in sample ticks to integer PRISM clocks, cumulative
    rounding (no drift)."""
    scale = clk_hz / sample_hz
    t = 0.0
    last = 0
    out = []
    for f in flux_ticks:
        t += f * scale
        r = int(round(t))
        out.append(r - last)
        last = r
    return out


def index_slice(clocks, idx, rev=1, length_clocks=None, n_flux=None):
    """The flux intervals of revolution `rev` from its index: the first
    `length_clocks` of it (or `n_flux` intervals, or the whole revolution)."""
    start = idx[rev]
    end = idx[rev + 1] if rev + 1 < len(idx) else len(clocks)
    seg = clocks[start:end]
    if n_flux is not None:
        seg = seg[:n_flux]
    if length_clocks is not None:
        acc = 0
        for k, t in enumerate(seg):
            acc += t
            if acc > length_clocks:
                seg = seg[:k]
                break
    return seg


def load_real_track(kind, path, header_path=None):
    """(clocks, index positions, sample clock) of a real track file in PRISM clocks."""
    if kind == "kryoflux":
        flux, idx, sck = kryoflux_track(path)
    elif kind == "scp":
        flux, idx, sck, _ = scp_track_block(path, header_path)
    else:
        raise ValueError(kind)
    return flux_to_clocks(flux, sck), idx, sck


def guess_cell_clocks(clocks):
    """CELL_HD or CELL_DD from the shortest interval peak (one cell)."""
    sample = sorted(clocks[:20000])
    p10 = sample[len(sample) // 10]
    return CELL_HD if p10 < (CELL_HD + CELL_DD) // 2 else CELL_DD


def summarize_records(recs):
    lines = []
    for r in recs:
        if r["kind"] == "id":
            lines.append("ID   C%d H%d R%2d N%d crc %04x %s" % (r["c"], r["h"], r["r"], r["n"], r["crc"], "ok" if r["crc_ok"] else "BAD"))
        elif r["kind"] == "data":
            lines.append("DATA mark %02x %4d bytes crc %s %s" % (r["mark"], len(r["data"]),
                         "%04x" % r["crc"] if r["crc"] is not None else "----", "ok" if r["crc_ok"] else "BAD"))
        else:
            lines.append("?    first bytes %s (%d A1s)" % (" ".join("%02x" % b for b in r["first"]), r["a1s"]))
    return lines


if __name__ == "__main__":
    # python3 -I mfm_model.py kryoflux <track.raw> | scp <track.trk> [header]
    kind, path = sys.argv[1], sys.argv[2]
    header = sys.argv[3] if len(sys.argv) > 3 else None
    clocks, idx, sck = load_real_track(kind, path, header)
    cell = guess_cell_clocks(clocks)
    print("%s: %d flux, %d index marks, sample clock %.3f MHz, cell %d clocks (%s)" %
          (os.path.basename(path), len(clocks), len(idx), sck / 1e6, cell, "HD" if cell == CELL_HD else "DD"))
    for r in range(min(3, len(idx) - 1)):
        span = sum(clocks[idx[r]:idx[r + 1]])
        print("  revolution %d: %d flux, %.3f ms" % (r, idx[r + 1] - idx[r], span / CLK_HZ * 1e3))
    rev = clocks[idx[0]:idx[1]] if len(idx) > 1 else clocks
    counts, peaks = histogram(rev, cell)
    for name, (c, w, frac) in zip(("1.0", "1.5", "2.0"), peaks):
        if c is not None:
            print("  peak %s cells: centre %.1f clocks (%.0f ns), FWHM %.1f clocks (%.0f ns), %.1f %% of flux" %
                  (name, c, c / CLK_HZ * 1e9, w, w / CLK_HZ * 1e9, 100 * frac))
    recs = parse_stream(decode_intervals(rev, cell))
    for line in summarize_records(recs):
        print("  " + line)


# ---- slicing a real track for the bench -----------------------------------------

def flux_raw_positions(clocks, cell_clocks):
    """For each flux interval, the raw bit position of the flux that ends it
    (the first flux is raw bit 0)."""
    t1, t2 = thresholds(cell_clocks)
    pos = [0]
    for t in clocks:
        pos.append(pos[-1] + classify(t, t1, t2))
    return pos


def flux_count_to_sector_end(clocks, cell_clocks, n_sectors, margin_bytes=4):
    """How many flux intervals from the start of `clocks` cover the first
    `n_sectors` data records (ID + data, CRCs included) plus a few gap
    bytes.  Returns (count, records seen)."""
    raw = decode_intervals(clocks, cell_clocks)
    recs = parse_stream(raw)
    data_recs = [r for r in recs if r["kind"] == "data" and r.get("crc") is not None]
    if len(data_recs) < n_sectors:
        return len(clocks), recs
    r = data_recs[n_sectors - 1]
    end_raw = r["pos"] + 16 * (1 + len(r["data"]) + 2 + margin_bytes)
    pos = flux_raw_positions(clocks, cell_clocks)
    for k, p in enumerate(pos):
        if p >= end_raw:
            return k, recs
    return len(clocks), recs


def sector_cut(clocks, cell_clocks, sector_index=0, lead_bytes=14, tail_bytes=4):
    """The flux intervals of one sector (its ID record, the gap, its data
    record) cut out of a track: from `lead_bytes` before the ID's first A1
    to `tail_bytes` after the data CRC.  Returns (clocks, first flux index)."""
    raw = decode_intervals(clocks, cell_clocks)
    recs = parse_stream(raw)
    ids = [i for i, r in enumerate(recs) if r["kind"] == "id"]
    i = ids[sector_index]
    id_rec = recs[i]
    data_rec = next(r for r in recs[i + 1:] if r["kind"] == "data")
    start_raw = id_rec["pos"] - 16 * id_rec["a1s"] - 16 * lead_bytes
    end_raw = data_rec["pos"] + 16 * (1 + len(data_rec["data"]) + 2 + tail_bytes)
    pos = flux_raw_positions(clocks, cell_clocks)
    first = next(k for k, p in enumerate(pos) if p >= start_raw)
    last = next(k for k, p in enumerate(pos) if p >= end_raw)
    return clocks[first:last], first
