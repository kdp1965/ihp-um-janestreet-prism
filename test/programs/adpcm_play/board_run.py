#!/usr/bin/env python3
"""Run adpcm_play on the Arty and capture its PDM output with the Saleae.

    board_run.py [--hex test/adpcm_play.hex] [--ctrl MODE CLIP_HEX TONE_SECS [RATE [DSP]]]
                 [--clip FILE HEX_ADDR]... [--capture OUTDIR SECONDS [RATE]]
                 [--tags tone1000,clip] [--seconds 60] [--port /dev/cu.usbserial-...]
                 [--no-flash] [--quiet] [--analog]

--analog: the capture is channel 0's analog input at 50 MS/s instead of the
digital channel (OUTDIR/<tag>_analog/analog_0.bin).

Opens the USB-UART first (that resets the board), writes the clips given
with --clip and the control block ("PCTL", mode, clip address, seconds per
tone) at 0xF0000 over the Ethernet bridge, flashes the program image at 0
(unless --no-flash), restarts TinyQV with the debug UART on the USB-UART
(uo_out[6], 4 Mbaud) and prints what it says for --seconds.  Every
"CAPTURE <tag>" line whose tag is in --tags (default: all, each once)
starts a Saleae capture of channel 0 (SECONDS at RATE samples/s, default
the device's 500 MS/s) exported as OUTDIR/<tag>/digital_0.bin (the Logic 2
binary transition format pdm_analyse.py reads).

Modes: 0 tones (1 kHz, 440 Hz, 100 Hz for TONE_SECS each) then idle; 1 the
clip decoded by chroma_adpcm into PSRAM, then played by chroma_sddac2 in a
loop; 2 tones then the clip; 3 decode only; 4 the tones with the PDM on
uo_out[2] as well (diagnostic).  RATE 8000 (default) plays the samples as
they are; 48000 steps the tone table at 48 kS/s and up-samples the clip 6x
(3x for a 16 kS/s clip) by linear interpolation, PRELOAD2 = 1249.
"""
import itertools
import os
import struct
import sys
import threading
import time

import serial

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "fpga", "arty_a7"))
from prism_eth import PrismEth, load_image   # noqa: E402

MHZ = 60


def arg(argv, name, n=1, default=None):
    if name not in argv:
        return default
    i = argv.index(name)
    v = argv[i + 1:i + 1 + n]
    return v if n > 1 else v[0]


def saleae_capture(outdir, seconds, rate, tag, log, analog=False):
    """ digital channel 0 at `rate` (default 500 MS/s), or with analog=True the analog input of
        channel 0 at 50 MS/s (12-bit, ~5 MHz bandwidth: the node's waveform, an independent
        reconstruction of the audio) """
    from saleae import automation
    os.makedirs(outdir, exist_ok=True)
    t0 = time.time()
    with automation.Manager.connect(port=10430) as m:
        dev = [d for d in m.get_devices() if not d.is_simulation][0]
        if analog:
            cfg = automation.LogicDeviceConfiguration(enabled_analog_channels=[0], analog_sample_rate=50_000_000)
        else:
            cfg = automation.LogicDeviceConfiguration(enabled_digital_channels=[0], digital_sample_rate=rate,
                                                      digital_threshold_volts=3.3)
        cap = m.start_capture(device_id=dev.device_id, device_configuration=cfg,
                              capture_configuration=automation.CaptureConfiguration(
                                  capture_mode=automation.TimedCaptureMode(duration_seconds=seconds)))
        log(f"[saleae] {tag}: {'analog' if analog else 'digital'} capture started {time.time() - t0:.2f} s after the tag, "
            f"{(50e6 if analog else rate) / 1e6:.0f} MS/s, {seconds} s")
        cap.wait()
        if analog:
            cap.export_raw_data_binary(directory=outdir, analog_channels=[0])
        else:
            cap.export_raw_data_binary(directory=outdir, digital_channels=[0])
        cap.close()
    f = os.path.join(outdir, "analog_0.bin" if analog else "digital_0.bin")
    log(f"[saleae] {tag}: exported {f} ({os.path.getsize(f) / 1e6:.1f} MB) {time.time() - t0:.1f} s after the tag")


def main(argv):
    hexfile = arg(argv, "--hex", default=os.path.join(ROOT, "test", "adpcm_play.hex"))
    port = arg(argv, "--port", default="/dev/cu.usbserial-210319A288761")
    secs = float(arg(argv, "--seconds", default=60))
    ctrl = arg(argv, "--ctrl", 5)
    if ctrl:
        ctrl = list(itertools.takewhile(lambda c: not c.startswith("--"), ctrl))
        ctrl += ["8000", "1"][len(ctrl) - 3:]                 # defaults: rate 8000, dsp 1 (sinc, rounded)
    cap = arg(argv, "--capture", 3) or arg(argv, "--capture", 2)
    if cap and len(cap) == 3 and not cap[2].replace("_", "").isdigit():
        cap = cap[:2]
    analog = "--analog" in argv
    tags = arg(argv, "--tags")
    tags = set(tags.split(",")) if tags else None
    clips = []
    a = list(argv)
    while "--clip" in a:
        i = a.index("--clip")
        clips.append((a[i + 1], int(a[i + 2], 16)))
        del a[i:i + 3]
    quiet = "--quiet" in argv
    log = print

    ser = serial.Serial(port, int(MHZ * 1e6 / 15), timeout=0.05)      # the debug UART: clock / 15
    time.sleep(1.5)
    io = PrismEth()
    for f, addr in clips:
        log(f"writing {f} at 0x{addr:x}")
        io.flash_write(addr, load_image(f), log=log)
    if ctrl:
        mode, clip, tsec, rate, dsp = int(ctrl[0]), int(ctrl[1], 16), int(ctrl[2]), int(ctrl[3]), int(ctrl[4])
        blk = b"PCTL" + struct.pack("<IIIII", mode, clip, tsec, rate, dsp)
        log(f"control block: mode {mode} clip 0x{clip:x} tone seconds {tsec} rate {rate} dsp {dsp}")
        io.flash_write(0xF0000, blk, log=log)
    if "--no-flash" not in argv:
        io.flash_write(0, load_image(hexfile), log=log)
    io.debug_uart(True)
    io.eth_loopback(False)
    ser.reset_input_buffer()
    io.run(1)
    t_start = time.time()
    end, buf, done = t_start + secs, b"", set()
    threads = []
    while time.time() < end:
        chunk = ser.read(4096)
        if not chunk:
            continue
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            text = line.decode("latin1").rstrip("\r")
            if not quiet or not text.startswith("  "):
                log(f"{time.time() - t_start:7.2f}  {text}")
            if text.startswith("CAPTURE ") and cap:
                tag = text.split()[1]
                if tag not in done and (tags is None or tag in tags):
                    done.add(tag)
                    rate = int(cap[2]) if len(cap) > 2 else 500_000_000
                    th = threading.Thread(target=saleae_capture,
                                          args=(os.path.join(cap[0], tag + ("_analog" if analog else "")), float(cap[1]), rate, tag, log, analog),
                                          daemon=True)
                    th.start()
                    threads.append(th)
            if text.endswith(" END"):
                end = min(end, time.time() + 1)
    for th in threads:
        th.join(timeout=300)
    ser.close()


if __name__ == "__main__":
    main(sys.argv[1:])
