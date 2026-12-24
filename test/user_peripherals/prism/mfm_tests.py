# MFM floppy chromas (2026-12-23): flux capture, flux playback, hardware decoder.
#
#   MfmFluxTest  chroma_mfm_flux alone: a generated HD sector as READ DATA pulses,
#                every FIFO push compared bit-exact with mfm_model.capture_bytes,
#                INDEX markers, a DD slice with speed error + jitter
#   MfmLoopTest  fractured: chroma_mfm_play (shard 1, WRITE DATA on uo_out[1])
#                wired back to chroma_mfm_flux (shard 0, READ DATA ui_in[2]):
#                a generated sector played from FIFO B and captured into FIFO A,
#                then a sector cut from a REAL disk (Atari ST DD, SCP)
#   MfmDecTest   chroma_mfm_dec alone: a generated HD sector decoded in hardware
#                (bytes + crc_ok), then the real HD disk (PC 1.44 MB, KryoFlux):
#                index to the end of sector 2
#   MfmRealTest  chroma_mfm_flux on the real disks: HD index -> end of sector 2
#                and DD index -> end of sector 1, decoded in Python from the
#                captured bytes
#
# The pushes are watched white-box (SH[s].fifo_op / push_src / crc_ok): a host
# read costs ~300 clocks, a flux byte arrives every 120-480; on silicon the
# SRAM FIFO + the RX DMA take the stream.  The real-flux files are data: the
# parsers in mfm_model only use struct.

import os
import cocotb
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles

from user_peripherals.prism.regs import *
from user_peripherals.prism.bench import PrismTest
from user_peripherals.prism import mfm_model as mfm
from user_peripherals.prism.chroma_mfm_flux import *
from user_peripherals.prism.chroma_mfm_play import *
from user_peripherals.prism.chroma_mfm_dec import *

FLUX_DIR = os.path.normpath(os.path.join(os.path.dirname(__file__), "..", "..", "mfm_flux"))
REAL_HD = ("kryoflux", os.path.join(FLUX_DIR, "pc_wolf3d_hd_kryoflux", "track00.0.raw"), None)
REAL_DD = ("scp", os.path.join(FLUX_DIR, "atarist_barbarian_scp", "track00.0.trk"),
           os.path.join(FLUX_DIR, "atarist_barbarian_scp", "scp_header.bin"))
REAL_DD2 = ("kryoflux", os.path.join(FLUX_DIR, "pc_outrun_dd_kryoflux", "track00.0.raw"), None)

PULSE = 18                 # clocks READ DATA is low per flux (300 ns)
INDEX_LEN = 2400           # clocks INDEX is low (40 us; a drive gives 1-4 ms)
BUS_CLOCKS = 300           # about one TinyQV register access


class PushMon:
    """ White-box: every FIFO push of a shard as (clock, byte, crc_ok at the push, crc_ok one clock later) """
    def __init__(self, dut, shard=0):
        prism = dut.user_project.i_peripherals.i_prism
        sh = prism.SH[shard]
        self.clk = dut.clk
        self.push = sh.fifo_op
        self.data = sh.push_src
        self.crc_ok = sh.crc_ok
        self.si = prism.i_prism.trace_si if shard == 0 else prism.i_prism.trace_si_1
        self.pushes = []
        self.n = 0
        self.states = {}
    async def _run(self):
        pend = None
        while True:
            await FallingEdge(self.clk)
            self.n += 1
            try:
                ok = int(self.crc_ok.value)
                si = int(self.si.value)
            except ValueError:
                ok, si = 0, -1
            self.states[si] = self.states.get(si, 0) + 1
            if pend is not None:
                pend[3] = ok
                pend = None
            if int(self.push.value):
                pend = [self.n, int(self.data.value), ok, None]
                self.pushes.append(pend)
    def start(self):
        self.task = cocotb.start_soon(self._run())
    def stop(self):
        self.task.kill()
    def bytes(self, first=0):
        return [p[1] for p in self.pushes[first:]]


class FluxSource:
    """ Drives READ DATA (ui_in[pin], low PULSE clocks per flux) with the given
        intervals in clocks, and INDEX (ui_in[3]) low for INDEX_LEN clocks at
        the flux indexes in `index_at` (-1: before the first flux). """
    def __init__(self, dut, clocks, index_at=(), pin=2, lead=400, index_pin=3):
        self.dut, self.clocks, self.index_at, self.pin, self.lead, self.ipin = dut, clocks, set(index_at), pin, lead, index_pin
        self.done = False
    async def _index(self):
        self.dut.ui_in[self.ipin].value = 0
        await ClockCycles(self.dut.clk, INDEX_LEN)
        self.dut.ui_in[self.ipin].value = 1
    async def _run(self):
        dut, clk = self.dut, self.dut.clk
        dut.ui_in[self.pin].value = 1
        dut.ui_in[self.ipin].value = 1
        await ClockCycles(clk, self.lead)
        if -1 in self.index_at:
            cocotb.start_soon(self._index())
            await ClockCycles(clk, INDEX_LEN + 200)
        for k, t in enumerate(self.clocks):
            dut.ui_in[self.pin].value = 0
            if k in self.index_at:
                cocotb.start_soon(self._index())
            await ClockCycles(clk, PULSE)
            dut.ui_in[self.pin].value = 1
            await ClockCycles(clk, t - PULSE)
        dut.ui_in[self.pin].value = 0                    # the last flux
        await ClockCycles(clk, PULSE)
        dut.ui_in[self.pin].value = 1
        await ClockCycles(clk, 600)
        self.done = True
    def start(self):
        self.task = cocotb.start_soon(self._run())
    def stop(self):
        self.task.kill()
    async def wait(self):
        while not self.done:
            await ClockCycles(self.dut.clk, 500)


class Mirror:
    """ The loopback wire: READ DATA (ui_in[2]) follows WRITE DATA's pull-low (uo_out[1]) inverted;
        records the clock of every pulse start (falls) and the gate's pull """
    def __init__(self, dut, out_pin=1, in_pin=2, gate_pin=2):
        self.dut, self.out_pin, self.in_pin, self.gate_pin = dut, out_pin, in_pin, gate_pin
        self.falls, self.gate_on, self.gate_off, self.n = [], [], [], 0
    async def _run(self):
        dut = self.dut
        last, lastg = 0, 0
        while True:
            v = int(dut.uo_out.value)
            low = (v >> self.out_pin) & 1
            gate = (v >> self.gate_pin) & 1
            dut.ui_in[self.in_pin].value = 1 - low
            if low and not last:
                self.falls.append(self.n)
            if gate != lastg:
                (self.gate_on if gate else self.gate_off).append(self.n)
            last, lastg = low, gate
            self.n += 1
            await RisingEdge(dut.clk)
    def intervals(self):
        return [b - a for a, b in zip(self.falls, self.falls[1:])]
    def start(self):
        self.task = cocotb.start_soon(self._run())
    def stop(self):
        self.task.kill()
        self.dut.ui_in[self.in_pin].value = 1


def generated_sector(cell, c=0, h=0, r=1, n=2, data=None, speed=1.0, jitter=0.0, seed=1, **kw):
    """ (track bytes, marks, flux clocks, data) of one generated sector """
    if data is None:
        data = [(i * 37 + 11 * r + 5) & 0xFF for i in range(128 << n)]
    bs, marks = mfm.ibm_track_slice(c, h, r, data=data, n=n, **kw)
    raw = mfm.mfm_encode(bs, marks)
    hc, _ = mfm.raw_to_intervals(raw)
    clocks = mfm.intervals_to_clocks(hc, cell, speed, jitter, seed)
    return bs, marks, clocks, data


def check_sector(log, recs, data=None, c=0, h=0, r=1, label=""):
    ids = [x for x in recs if x["kind"] == "id"]
    ds = [x for x in recs if x["kind"] == "data"]
    assert ids and ds, f"{label}: records {[x['kind'] for x in recs]}"
    i, d = ids[0], ds[0]
    log(f"{label}: ID C{i['c']} H{i['h']} R{i['r']} N{i['n']} crc {i['crc']:04x} {'ok' if i['crc_ok'] else 'BAD'}; "
        f"DATA {len(d['data'])} bytes crc {d['crc']:04x} {'ok' if d['crc_ok'] else 'BAD'}")
    assert (i["c"], i["h"], i["r"]) == (c, h, r), f"{label}: ID fields"
    assert i["crc_ok"] and d["crc_ok"], f"{label}: CRC"
    if data is not None:
        assert d["data"] == list(data), f"{label}: data bytes differ"
    return i, d


def have_real(spec):
    ''' The real flux captures are not in the repository (dumps of copyrighted
        disks; the READMEs under test/mfm_flux say where each came from), so
        the parts of the tests that use them run only where they are present. '''
    kind, path, hdr = spec
    return os.path.exists(path) and (hdr is None or os.path.exists(hdr))

HAVE_REAL = have_real(REAL_HD) and have_real(REAL_DD)
NO_REAL = "skipped: the real flux captures are not present under test/mfm_flux (not in the repository)"

def load_real(spec):
    kind, path, hdr = spec
    clocks, idx, sck = mfm.load_real_track(kind, path, hdr)
    return clocks, idx, mfm.guess_cell_clocks(clocks)


# ---- host set-up of the three chromas -----------------------------------------------

async def setup_flux(tqv, base=0):
    await tqv.write_word_reg(REG_CFG3 + base, CFG3_CNT_EN | CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_FALL)
    await tqv.write_word_reg(REG_CFG2 + base, 15 << 4)              # input 17 = edge pending
    await tqv.write_word_reg(REG_PRELOAD + base, 1)                 # count1 wraps at 1: a tick every 2 clocks
    await tqv.write_word_reg(REG_CRC_EXP + base, 255)               # saturation
    await tqv.write_word_reg(REG_CRC + base, 0)
    await tqv.write_word_reg(REG_CONST + base, (1 << 8) | 0)        # K0 = 0 (INDEX fell), K1 = 1 (rose)
    await tqv.write_word_reg(REG_COUNT3 + base, (1 << 8) | 0)       # count3 = 0, limit 1


async def setup_play(tqv, base=SHARD1, skip_index=True):
    await tqv.write_word_reg(REG_CFG1 + base, 8)                    # in_prev0 <- host_in[0]
    await tqv.write_word_reg(REG_CFG2 + base, 15 << 4)              # input 17 = edge pending (INDEX)
    await tqv.write_word_reg(REG_CFG3 + base, CFG3_SMP_EN | CFG3_SMP_SRC(3) | CFG3_SMP_FALL)
    await tqv.write_word_reg(REG_PRELOAD2 + base, 1 | T2_RELOAD | T2_STATE(6))   # ST_PULSE = 6
    await tqv.write_byte_reg(REG_COMPARE + base, 16)                # pulse width 18 clocks
    await tqv.write_byte_reg(REG_HOST + base, 0x02 if skip_index else 0x00)


async def setup_dec(tqv, base=0, cell=mfm.CELL_HD):
    t1, t2 = mfm.thresholds(cell)
    assert t1 < 256, "count2 / COMPARE are 8 bits: HD only"
    await tqv.write_word_reg(REG_CFG2 + base, 15 << 4)
    await tqv.write_word_reg(REG_CFG3 + base, CFG3_SMP_EN | CFG3_SMP_SRC(2) | CFG3_SMP_FALL)
    await tqv.write_byte_reg(REG_COMPARE + base, t1)
    await tqv.write_word_reg(REG_PRELOAD + base, t2)
    await tqv.write_word_reg(REG_CONST + base, (8 << 24) | (2 << 16) | 0x28)
    await tqv.write_word_reg(REG_CRC_POLY + base, 0x1021)
    await tqv.write_word_reg(REG_CRC_EXP + base, 0)


def drop_lead(bytes_):
    """ the capture starts with a marker and the time since enable: from the first INDEX-fell marker on """
    k = bytes_.index(mfm.MARK_INDEX_FALL)
    return bytes_[k:]


class MfmFluxTest(PrismTest):
    name = "MFM flux capture: READ DATA intervals to bytes (bit-exact), INDEX markers, saturation"

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        await setup_flux(tqv)
        await bench.load_chroma(chroma_mfm_flux, chroma_mfm_flux_ctrlReg | CFG_FIFO_SRAM, chroma_mfm_flux_pinmuxReg)
        mon = self.start(PushMon(dut, 0))
        await self.clocks(50)

        # 1. a whole HD sector (512 bytes), INDEX before the first flux and at flux 100
        bs, marks, clocks, data = generated_sector(mfm.CELL_HD, r=1)
        self.log(f"HD sector: {len(bs)} track bytes, {len(clocks)} flux, {sum(clocks)/60e3:.2f} ms")
        src = self.start(FluxSource(dut, clocks, index_at=(-1, 100)))
        await src.wait()
        got = drop_lead(mon.bytes())
        exp = [mfm.MARK_INDEX_FALL]                              # before the first flux
        exp_units = mfm.capture_bytes(clocks)
        # the first flux after the index: the interval since the index marker is whatever
        exp += [None]
        exp += exp_units[:100]
        exp += [mfm.MARK_INDEX_FALL]                             # at flux 100 (falls as the flux arrives)
        exp += exp_units[100:]
        # INDEX rises INDEX_LEN later: a 1 marker somewhere inside; strip it from got for the compare
        rises = [k for k, b in enumerate(got) if b == mfm.MARK_INDEX_RISE]
        self.log(f"captured {len(got)} bytes incl. {len(rises)} INDEX-rose markers at {rises}")
        assert len(rises) == 2, "two INDEX pulses, two rise markers"
        # the intervals next to a marker lose the ticks of the EXP / MARK / MPUSH clocks (up to 2 units,
        # 67 ns; see the chroma's header): compare those with a tolerance, every other byte bit-exact
        near = set()
        for k, b in enumerate(got):
            if b in (mfm.MARK_INDEX_RISE, mfm.MARK_INDEX_FALL):
                near.update((k - 1, k + 1))
        got_s, near_s = [], set()
        for k, b in enumerate(got):
            if b != mfm.MARK_INDEX_RISE:
                if k in near:
                    near_s.add(len(got_s))
                got_s.append(b)
        assert len(got_s) == len(exp), f"{len(got_s)} bytes, expected {len(exp)}"
        bad = [(k, g, e) for k, (g, e) in enumerate(zip(got_s, exp)) if e is not None and g != e and k not in near_s]
        assert not bad, f"{len(bad)} bytes differ, first {bad[:5]}"
        short = [(k, g, e) for k, (g, e) in enumerate(zip(got_s, exp)) if e is not None and g != e]
        assert all(0 < e - g <= 2 for _, g, e in short), f"next to a marker: {short}"
        self.log(f"all {len(exp_units)} interval bytes bit-exact (floor(T / 2) - 1) except {len(short)} next to a "
                 f"marker, short by 1-2 units: {short}; markers in place")
        recs = mfm.decode_capture(got_s, mfm.CELL_HD)
        check_sector(self.log, recs, data, r=1, label="decoded from the capture")
        # the SRAM FIFO holds the head of the stream: read a few bytes back through the bus
        st = await tqv.read_word_reg(REG_FIFO_ST)
        head = [await tqv.read_byte_reg(REG_FIFO) for _ in range(8)]
        self.log(f"FIFO count {fifo_count(st)} (SRAM FIFO, 2048 bytes); first bytes {head} = {mon.bytes()[:8]}")
        assert head == mon.bytes()[:8]
        mon.pushes.clear()
        await tqv.write_word_reg(REG_FIFO_ST, 0)                 # flush

        # 2. a DD ID field + gap at +2 % speed with 4 clocks (67 ns) rms jitter, and a long gap (saturation)
        bs, marks = mfm.ibm_track_slice(c=3, h=1, r=5, data=[0] * 512, lead=6, tail=0)
        cut = bs.index(mfm.GAP_BYTE, 20) + 6                     # through the gap after the ID CRC
        bs, marks = bs[:cut], [m for m in marks if m < cut]
        raw = mfm.mfm_encode(bs, marks)
        hc, _ = mfm.raw_to_intervals(raw)
        clocks = mfm.intervals_to_clocks(hc, mfm.CELL_DD, 1.02, 4.0, seed=7) + [700, 300]
        src = self.start(FluxSource(dut, clocks, index_at=(-1,)))
        await src.wait()
        got = [b for b in drop_lead(mon.bytes()) if b != mfm.MARK_INDEX_RISE][2:]
        exp = mfm.capture_bytes(clocks)
        assert got == exp, f"DD jittered: {sum(1 for g, e in zip(got, exp) if g != e)} of {len(exp)} differ; lengths {len(got)} / {len(exp)}"
        assert got[-2] == 255, f"a 700-clock gap saturates to 255, got {got[-2]}"
        self.log(f"DD ID field at +2 % with jitter: {len(exp)} bytes bit-exact, 700-clock gap -> 255")
        recs = mfm.decode_capture(got[:-2], mfm.CELL_DD)
        ids = [x for x in recs if x["kind"] == "id"]
        assert ids and ids[0]["crc_ok"] and (ids[0]["c"], ids[0]["h"], ids[0]["r"]) == (3, 1, 5)
        self.log(f"ID C3 H1 R5 recovered, crc ok; states visited {sorted(mon.states)}")
        await bench.disable()


class MfmLoopTest(PrismTest):
    name = "MFM loopback: chroma_mfm_play (shard 1) -> WRITE DATA -> READ DATA -> chroma_mfm_flux (shard 0)"

    async def play(self, stream, mon, label, bus_budget=None):
        """ push `stream` into FIFO B (SRAM, 2048 bytes; the rest while it plays), toggle, wait for the
            interrupt; returns the captured bytes after the index marker """
        tqv, bench, dut = self.tqv, self.bench, self.dut
        dut.ui_in[3].value = 1
        mon.pushes.clear()
        pre = min(len(stream), 2000)
        n_pre = mon.n
        for b in stream[:pre]:
            await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
        self.push_clocks = (mon.n - n_pre) / max(1, pre)
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        self.log(f"{label}: {pre} bytes pre-filled at {self.push_clocks:.0f} clocks per host push, FIFO B count {fifo_count(st)}")
        assert fifo_count(st) == pre, f"FIFO B count {fifo_count(st)} after {pre} pushes"
        n0 = mon.n
        # INDEX pulse: a marker in the capture right before the stream
        async def index():
            dut.ui_in[3].value = 0
            await ClockCycles(dut.clk, INDEX_LEN)
            dut.ui_in[3].value = 1
        cocotb.start_soon(index())
        await self.clocks(INDEX_LEN + 100)
        await tqv.write_byte_reg(REG_TOGGLE + SHARD1, 0)
        t_start = mon.n
        k = pre                                                  # the top-up, by the FIFO's room: the host
        while k < len(stream):                                   # (124 clocks a byte) outruns the drive
            st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
            room = 2048 - fifo_count(st) - 16
            if room < 32:
                await self.clocks(3000)
                continue
            for b in stream[k:k + min(room, 64)]:
                await tqv.write_byte_reg(REG_FIFO + SHARD1, b)
            k += min(room, 64)
        while not await bench.irq(IRQ1_MASK):
            await self.clocks(2000)
        t_end = mon.n
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        self.log(f"{label}: done after {t_end - t_start} clocks, {len(self.wire.falls)} pulses for {len(stream)} bytes, "
                 f"FIFO B count {fifo_count(st)} left")
        await tqv.write_byte_reg(REG_INT_CLR1, 0x80)
        st = await tqv.read_word_reg(REG_FIFO_ST + SHARD1)
        assert fifo_count(st) == 0, f"FIFO B not drained: {fifo_count(st)}"
        got = drop_lead(mon.bytes())
        played = self.wire.intervals()[-len(stream):]
        err = [t - mfm.interval_from_byte(b) for t, b in zip(played, stream)]
        self.log(f"{label}: {len(stream)} bytes played; pulse-to-pulse error vs 2 m + 2 clocks: "
                 f"min {min(err)} max {max(err)} (counts {dict((e, err.count(e)) for e in set(err))}, "
                 f"at {[(k, stream[k], e) for k, e in enumerate(err) if e][:6]}); "
                 f"gate {len(self.wire.gate_on)} on / {len(self.wire.gate_off)} off; {len(got)} bytes captured")
        self.wire.falls.clear()
        assert min(err) >= 0 and max(err) <= 1, "playback timing"
        return got

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        await setup_flux(tqv, 0)
        await setup_play(tqv, SHARD1, skip_index=True)
        await bench.load_fractured(chroma_mfm_flux, chroma_mfm_flux_ctrlReg | CFG_FIFO_SRAM, chroma_mfm_flux_pinmuxReg,
                                   chroma_mfm_play, chroma_mfm_play_ctrlReg | CFG_FIFO_SRAM, chroma_mfm_play_pinmuxReg)
        mon = self.start(PushMon(dut, 0))
        wire = self.wire = self.start(Mirror(dut))
        await self.clocks(50)
        # the gate pin idles released
        assert (int(dut.uo_out.value) >> 2) & 1 == 0, "WRITE GATE pulled before the start"

        # 1. a generated HD sector with 128-byte data (fits the FIFO prefill: no top-up race)
        bs, marks, clocks, data = generated_sector(mfm.CELL_HD, c=2, h=0, r=7, n=0, lead=4, tail=4)
        stream = mfm.capture_bytes(clocks)
        self.log(f"generated HD sector N0: {len(bs)} track bytes -> {len(stream)} interval bytes")
        got = await self.play(stream, mon, "HD N0 sector")
        body = [b for b in got[1:] if b != mfm.MARK_INDEX_RISE]      # after the index marker
        # the first captured interval is the time from the marker to the first pulse: arbitrary;
        # then the stream itself, every byte reproduced (T' = 2 m + 2 = the byte's interval)
        assert body[1:1 + len(stream)] == stream, \
            f"captured intervals differ: {sum(1 for g, e in zip(body[1:], stream) if g != e)} of {len(stream)}" \
            f" (first mismatch {next(((k, g, e) for k, (g, e) in enumerate(zip(body[1:], stream)) if g != e), None)})"
        assert len(body) == 1 + len(stream), f"{len(body)} bytes captured, expected {1 + len(stream)}"
        self.log(f"all {len(stream)} intervals reproduced bit-exact through the wire")
        recs = mfm.decode_capture(body[1:], mfm.CELL_HD)
        check_sector(self.log, recs, data, c=2, h=0, r=7, label="decoded from the loopback capture")
        assert (int(dut.uo_out.value) >> 2) & 1 == 0, "WRITE GATE still pulled after DONE"

        if os.environ.get("MFM_LOOP_SHORT", "0") == "1":
            await bench.disable()
            return
        # 2. a sector cut from a real DD disk (Atari ST, SCP), the host topping the FIFO up while it plays
        if not have_real(REAL_DD):
            self.log("real DD sector: " + NO_REAL)
            await bench.disable()
            return
        clocks_all, idx, cell = load_real(REAL_DD)
        rev = clocks_all[idx[1]:idx[2]]
        cut, first = mfm.sector_cut(rev, cell, 0)
        stream = mfm.capture_bytes(cut)
        self.log(f"real DD sector cut: {len(cut)} flux from flux {first} of revolution 1, {sum(cut)/60e3:.2f} ms")
        got = await self.play(stream, mon, "real DD sector")
        body = [b for b in got[1:] if b != mfm.MARK_INDEX_RISE]
        assert body[1:1 + len(stream)] == stream, \
            f"real sector: {sum(1 for g, e in zip(body[1:], stream) if g != e)} of {len(stream)} differ"
        assert len(body) == 1 + len(stream)
        self.log(f"real sector: all {len(stream)} intervals reproduced bit-exact")
        recs = mfm.decode_capture(body[1:], cell)
        i, d = check_sector(self.log, recs, None, c=0, h=0, r=1, label="decoded from the loopback capture")
        ref = mfm.parse_stream(mfm.decode_intervals(cut, cell))
        dref = [x for x in ref if x["kind"] == "data"][0]
        assert d["data"] == dref["data"], "data differs from the direct Python decode of the same flux"
        self.log("512 data bytes identical to the Python decode of the source flux")
        await bench.disable()


class MfmDecTest(PrismTest):
    name = "MFM hardware decoder: A1 hunt, data bits, bytes to the FIFO, CRC-16 in the CRC unit"

    async def rearm(self):
        """ the host re-arms the hunter for the next field (an FDC's READ ID / READ DATA do the same):
            the debugger loads H0 as the state (halt + new SI, then run) """
        await self.tqv.write_word_reg(REG_DBG_CTRL[0], DBG_HALT_REQ)
        await self.tqv.write_word_reg(REG_DBG_CTRL[0], DBG_HALT_REQ | DBG_NEW_SI(0))
        await self.tqv.write_word_reg(REG_DBG_CTRL[0], 0)
        self.rearms += 1

    async def field_watch(self, mon):
        """ after each complete ID (10 bytes) or data (4 + size + 2) record re-arm the hunter, in the gap """
        seen, n = 0, 2
        while True:
            await ClockCycles(self.dut.clk, 40)
            bs = [p[1] for p in mon.pushes]
            while len(bs) >= seen + 4:
                if bs[seen:seen + 3] == [mfm.A1] * 3 and bs[seen + 3] in (mfm.IDAM, mfm.DAM, 0xF8):
                    size = 10 if bs[seen + 3] == mfm.IDAM else 4 + (128 << n) + 2
                    if len(bs) < seen + size:
                        break
                    if bs[seen + 3] == mfm.IDAM:
                        n = bs[seen + 7]
                    seen += size
                    await self.rearm()
                else:
                    seen += 1

    async def decode(self, clocks, mon, label, cell=mfm.CELL_HD, index_at=(-1,)):
        tqv = self.tqv
        mon.pushes.clear()
        self.rearms = 0
        await self.rearm()                                          # (re-)start the hunt: state 0
        self.rearms = 0
        await self.clocks(20)
        watch = cocotb.start_soon(self.field_watch(mon))
        src = self.start(FluxSource(self.dut, clocks, index_at=index_at))
        await src.wait()
        watch.kill()
        pushes = list(mon.pushes)
        self.log(f"{label}: {len(clocks)} flux, {sum(clocks)/60e3:.2f} ms -> {len(pushes)} bytes, {self.rearms} re-arms")
        return pushes

    @staticmethod
    def records(pushes):
        """ the byte stream to records as the host would read it: A1 A1 A1 <mark> ... """
        bs = [p[1] for p in pushes]
        recs = []
        k = 0
        while k < len(bs) - 3:
            if bs[k] == bs[k + 1] == bs[k + 2] == mfm.A1 and bs[k + 3] in (mfm.IDAM, mfm.DAM, 0xF8):
                mark = bs[k + 3]
                if mark == mfm.IDAM:
                    body = bs[k:k + 10]
                    recs.append(dict(kind="id", pos=k, c=body[4], h=body[5], r=body[6], n=body[7],
                                     crc=(body[8] << 8) | body[9], crc_ok=mfm.crc16(body) == 0,
                                     hw_ok=pushes[k + 9][3], hw_ok_at=pushes[k + 9][2]))
                    k += 10
                else:
                    n = recs[-1]["n"] if recs and recs[-1]["kind"] == "id" else 2
                    size = 128 << n
                    body = bs[k:k + 4 + size + 2]
                    if len(body) < 4 + size + 2:
                        break
                    recs.append(dict(kind="data", pos=k, mark=mark, data=body[4:4 + size],
                                     crc=(body[-2] << 8) | body[-1], crc_ok=mfm.crc16(body) == 0,
                                     hw_ok=pushes[k + 4 + size + 1][3], hw_ok_at=pushes[k + 4 + size + 1][2]))
                    k += 4 + size + 2
            else:
                k += 1
        return recs

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        await setup_dec(tqv, 0, mfm.CELL_HD)
        await bench.load_chroma(chroma_mfm_dec, chroma_mfm_dec_ctrlReg | CFG_FIFO_SRAM, chroma_mfm_dec_pinmuxReg)
        mon = self.start(PushMon(dut, 0))
        await self.clocks(50)

        if os.environ.get("MFM_DBG", "0") == "1":
            bs, marks = mfm.ibm_track_slice(c=1, h=1, r=9, data=[0x5A] * 128, n=0, lead=4, gap3=22, tail=4)
            raw = mfm.mfm_encode(bs, marks)
            hc, _ = mfm.raw_to_intervals(raw)
            clocks = mfm.intervals_to_clocks(hc, mfm.CELL_HD)
            trail = []
            async def trace():
                last = None
                while True:
                    await FallingEdge(dut.clk)
                    try:
                        si = int(mon.si.value)
                    except ValueError:
                        si = -1
                    if si != last:
                        trail.append((mon.n, si))
                        last = si
            tt = cocotb.start_soon(trace())
            pushes = await self.decode(clocks, mon, "DEBUG: ID field only")
            tt.kill()
            self.log("expected " + " ".join("%02x" % b for b in bs[16:]))
            self.log("got      " + " ".join("%02x" % p[1] for p in pushes))
            self.log("pushes at " + " ".join(str(p[0]) for p in pushes[:14]))
            self.log("state trail " + " ".join(f"{n}:{si}" for n, si in trail if si < 8))
            return

        # 1. a generated HD sector
        bs, marks, clocks, data = generated_sector(mfm.CELL_HD, c=1, h=1, r=9, n=2)
        pushes = await self.decode(clocks, mon, "generated HD sector")
        recs = self.records(pushes)
        i, d = check_sector(self.log, recs, data, c=1, h=1, r=9, label="hardware bytes")
        self.log(f"crc_ok at the last CRC byte's push: ID {i['hw_ok_at']}/{i['hw_ok']}, data {d['hw_ok_at']}/{d['hw_ok']} (at push / one clock later)")
        assert i["hw_ok"] and d["hw_ok"], "hardware CRC did not see zero after the CRC bytes"
        # the byte stream as the host reads it: A1 A1 A1 FE C H R N CRC CRC, (re-arm: no gap bytes), A1 A1 A1 FB ...
        head = [p[1] for p in pushes[:18]]
        self.log(f"first bytes {' '.join('%02x' % b for b in head)}")
        assert pushes[0][1] == mfm.A1, "the first byte after the hunt is the A1 itself"
        assert head[10:14] == [mfm.A1] * 3 + [mfm.DAM], "the data field follows the ID field directly (re-armed in the gap)"

        # 2. a sector at -2 % with jitter: thresholds have 30 clocks of margin each way
        bs, marks, clocks, data = generated_sector(mfm.CELL_HD, c=1, h=1, r=10, n=2, speed=0.98, jitter=3.0, seed=5)
        pushes = await self.decode(clocks, mon, "HD sector at -2 %, 50 ns rms jitter")
        recs = self.records(pushes)
        check_sector(self.log, recs, data, c=1, h=1, r=10, label="hardware bytes")

        # 3. the real HD disk: index to the end of sector 2
        if not have_real(REAL_HD):
            self.log("real HD disk: " + NO_REAL)
            await bench.disable()
            return
        clocks_all, idx, cell = load_real(REAL_HD)
        assert cell == mfm.CELL_HD
        rev = clocks_all[idx[1]:idx[2]]
        n2, ref = mfm.flux_count_to_sector_end(rev, cell, 2)
        slice_ = rev[:n2]
        pushes = await self.decode(slice_, mon, "real HD disk (PC 1.44 MB, KryoFlux), index to the end of sector 2")
        recs = self.records(pushes)
        for x in recs:
            if x["kind"] == "id":
                self.log(f"  ID   C{x['c']} H{x['h']} R{x['r']} N{x['n']} crc {x['crc']:04x} {'ok' if x['crc_ok'] else 'BAD'} hw {x['hw_ok']}")
            else:
                self.log(f"  DATA mark {x['mark']:02x} {len(x['data'])} bytes crc {x['crc']:04x} {'ok' if x['crc_ok'] else 'BAD'} hw {x['hw_ok']}")
        ids = [x for x in recs if x["kind"] == "id"]
        ds = [x for x in recs if x["kind"] == "data"]
        assert [x["r"] for x in ids] == [1, 2], f"sectors {[x['r'] for x in ids]}"
        assert len(ds) == 2 and all(x["crc_ok"] and x["hw_ok"] for x in ids + ds), "real disk CRCs"
        refd = [x for x in ref if x["kind"] == "data"]
        assert [x["data"] for x in ds] == [x["data"] for x in refd[:2]], "data differs from the Python decode"
        self.log("real HD sectors 1 and 2: ID + data CRCs ok in hardware, bytes identical to the Python decode")
        await bench.disable()


class MfmRealTest(PrismTest):
    name = "MFM flux capture of real disks: HD (PC 1.44 MB) index to sector 2, DD (Atari ST) index to sector 1"

    async def capture(self, slice_, mon, label):
        mon.pushes.clear()
        src = self.start(FluxSource(self.dut, slice_, index_at=(-1,)))
        await src.wait()
        got = drop_lead(mon.bytes())
        got = [b for b in got if b != mfm.MARK_INDEX_RISE]
        # marker, then the time since the index (arbitrary), then the intervals
        body = got[2:]
        exp = mfm.capture_bytes(slice_)
        self.log(f"{label}: {len(slice_)} flux, {sum(slice_)/60e3:.2f} ms -> {len(got)} bytes")
        assert body == exp, f"{label}: {sum(1 for g, e in zip(body, exp) if g != e)} of {len(exp)} bytes differ (lengths {len(body)} / {len(exp)})"
        return body

    async def run(self):
        tqv, bench, dut = self.tqv, self.bench, self.dut
        if not HAVE_REAL:                       # (TESTCASE= runs a test even when its skip= is set)
            self.log("real disks: " + NO_REAL)
            return
        await setup_flux(tqv)
        await bench.load_chroma(chroma_mfm_flux, chroma_mfm_flux_ctrlReg | CFG_FIFO_SRAM, chroma_mfm_flux_pinmuxReg)
        mon = self.start(PushMon(dut, 0))
        await self.clocks(50)

        for spec, nsec, label in ((REAL_HD, 2, "HD PC 1.44 MB (KryoFlux stream)"), (REAL_DD, 1, "DD Atari ST (SCP)")):
            clocks_all, idx, cell = load_real(spec)
            rev = clocks_all[idx[1]:idx[2]]
            n, ref = mfm.flux_count_to_sector_end(rev, cell, nsec)
            body = await self.capture(rev[:n], mon, label)
            self.log(f"  all {len(body)} interval bytes bit-exact against the model")
            recs = mfm.decode_capture(body, cell)
            for line in mfm.summarize_records(recs):
                self.log("  " + line)
            ids = [x for x in recs if x["kind"] == "id"]
            ds = [x for x in recs if x["kind"] == "data"]
            assert [x["r"] for x in ids] == list(range(1, nsec + 1)), f"sectors {[x['r'] for x in ids]}"
            assert len(ds) == nsec and all(x["crc_ok"] for x in ids + ds), "CRCs"
            refd = [x["data"] for x in ref if x["kind"] == "data"][:nsec]
            assert [x["data"] for x in ds] == refd, "data differs from the Python decode of the source flux"
            counts, peaks = mfm.histogram(rev[:n], cell)
            self.log("  interval peaks (clocks: centre / FWHM / share): " +
                     ", ".join(f"{c:.1f} / {w:.1f} / {100*f:.1f} %" for c, w, f in peaks))
            await tqv.write_word_reg(REG_FIFO_ST, 0)
        await bench.disable()
