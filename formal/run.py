#!/usr/bin/env python3
# Run the PRISM formal suite (SymbiYosys + yosys-smtbmc / z3) and print a
# summary table.  Meant to run INSIDE the LibreLane nix dev shell, which is
# where sby and yosys live: `make` in this directory does that wrapping.
#
#   python3 run.py            everything: bmc + prove + cover per property,
#                             every mutant, the finding job
#   python3 run.py --quick    bmc only (plus mutants)
#   python3 run.py --only p1  jobs whose name contains "p1"
#   python3 run.py -j 6       parallel sby processes (default 4)
#
# Exit status: 0 when every property passes its bound, every cover is
# reached, every mutant FAILS and the finding job FAILS.  A proof that does
# not close by induction is reported as "bounded", not an error.
import argparse
import concurrent.futures
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))

# (sby file, task or None, expected status, what it is)
PROPERTIES = [
    ("p1_fifo_bounds",    "P1 flop FIFO: occupancy / flags contract"),
    ("p2_fifo_order",     "P2 flop FIFO: n-th byte in = n-th byte out"),
    ("p3_crc_counter",    "P3 CRC unit counter mode: compare + step table"),
    ("p4_prism_halt",     "P4 core: a halted shard's SI and outputs freeze"),
    ("p5_prism_fracture", "P5 core: fracture isolation, bank-B addressing"),
    ("p6_sram_fifo",      "P6 SRAM FIFO: byte integrity across words, count, gap"),
]
MUTANTS = [
    ("m1_fifo_row_off_by_one",   "P2 on prism_fifo with the row decode off by one"),
    ("m2_fifo_full_never",       "P1 on prism_fifo whose `full` never asserts"),
    ("m3_crc_compare_gt",        "P3 on prism_crc comparing > instead of >="),
    ("m4_prism_halt_dropped",    "P4 on prism.v with the halt hold on next_si dropped"),
    ("m5_sram_fifo_lane3_lost",  "P6 on prism_sram_fifo writing 0 for the fourth lane"),
]
FINDINGS = [
    ("p4x_halt_outputs_finding", "P4.b unqualified: entry breakpoint on the halted state"),
]


def sby_depth(sbyfile, task):
    """depth of a task from the [options] section"""
    depth = None
    for line in open(sbyfile):
        m = re.match(r"\s*(?:(\w+):\s*)?depth\s+(\d+)", line)
        if m and (m.group(1) is None or m.group(1) == task):
            depth = int(m.group(2))
    return depth


def run_job(name, task):
    sbyfile = os.path.join(HERE, name + ".sby")
    workdir = os.path.join(HERE, name + ("_" + task if task else ""))
    cmd = ["sby", "-f", sbyfile] + ([task] if task else [])
    t0 = time.time()
    proc = subprocess.run(cmd, cwd=HERE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    dt = time.time() - t0
    status = "ERROR"
    try:
        status = open(os.path.join(workdir, "status")).read().split()[0]
    except OSError:
        pass
    # induction that did not close: sby says UNKNOWN in prove mode
    detail = ""
    if task == "prove":
        log = proc.stdout
        if status == "PASS":
            detail = "proven (k-induction closed)"
        elif status == "UNKNOWN" or "Induction failed" in log:
            detail = "basecase ok, induction did not close: BOUNDED only"
        elif status == "FAIL":
            detail = "basecase FAILED"
    elif task == "cover":
        unreached = re.findall(r"Unreached cover statement", proc.stdout)
        reached = re.findall(r"Reached cover statement", proc.stdout)
        detail = f"{len(reached)} reached" + (f", {len(unreached)} UNREACHED" if unreached else "")
    failed = re.findall(r"Assert failed in ([^\s]+): ([^\s]+)", proc.stdout)
    if failed:
        detail = (detail + "; " if detail else "") + "failed: " + failed[0][1]
    return dict(name=name, task=task or "bmc", status=status, rc=proc.returncode,
                secs=dt, depth=sby_depth(sbyfile, task or "bmc"), detail=detail,
                workdir=os.path.relpath(workdir, HERE))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", "--jobs", type=int, default=4)
    ap.add_argument("--quick", action="store_true", help="bmc only")
    ap.add_argument("--only", default=None)
    args = ap.parse_args()

    tasks = ["bmc"] if args.quick else ["bmc", "prove", "cover"]
    jobs = []
    for name, _ in PROPERTIES:
        for t in tasks:
            jobs.append((name, t, "PASS"))
    for name, _ in MUTANTS:
        jobs.append((name, None, "FAIL"))
    for name, _ in FINDINGS:
        jobs.append((name, None, "FAIL"))
    if args.only:
        jobs = [j for j in jobs if args.only in j[0]]

    # The tasks of one job run in sequence, different jobs in parallel: sby
    # 0.62 keeps a job's status database in <name>/status.sqlite and every
    # task process removes and recreates it on start (-f), so two tasks of
    # the same job launched together kill each other (FileNotFoundError in
    # sby_status.remove_db, no status file, "ERROR 0 s" here).
    groups = {}
    for n, t, exp in jobs:
        groups.setdefault(n, []).append((t, exp))

    def run_group(n, task_list):
        out = []
        for t, exp in task_list:
            r = run_job(n, t)
            r["expect"] = exp
            r["key_task"] = t                     # None for mutants / findings, as in jobs
            out.append(r)
            print(f"[{r['status']:7s}] {n:28s} {r['task']:5s} {r['secs']:7.1f} s  {r['detail']}", flush=True)
        return out

    results = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        futs = [ex.submit(run_group, n, tl) for n, tl in groups.items()]
        for f in concurrent.futures.as_completed(futs):
            for r in f.result():
                results[(r["name"], r["key_task"])] = r

    descr = dict(PROPERTIES + MUTANTS + FINDINGS)
    ok = True
    lines = []
    lines.append("| job | mode | depth | result | time | notes |")
    lines.append("|---|---|---|---|---|---|")
    for n, t, exp in jobs:
        r = results[(n, t)]
        st = r["status"]
        if exp == "PASS":
            if t == "prove":
                verdict = "PROVEN" if st == "PASS" else ("BOUNDED (induction open)" if st in ("UNKNOWN",) else st)
                if st == "FAIL":
                    ok = False
            elif t == "cover":
                verdict = "all reached" if st == "PASS" else st
                if st != "PASS":
                    ok = False
            else:
                verdict = st
                if st != "PASS":
                    ok = False
        else:
            verdict = "FAIL as required" if st == "FAIL" else f"{st} - UNEXPECTED"
            if st != "FAIL":
                ok = False
        lines.append(f"| {n} | {r['task']} | {r['depth']} | {verdict} | {r['secs']:.0f} s | {descr[n]}"
                     + (f"; {r['detail']}" if r["detail"] and exp == 'PASS' and t != 'prove' else "")
                     + (f"; trace in {r['workdir']}/engine_0/" if exp == 'FAIL' and st == 'FAIL' else "")
                     + " |")
    table = "\n".join(lines)
    print("\n" + table)
    print("\nSUITE:", "OK" if ok else "PROBLEMS")
    with open(os.path.join(HERE, "results.md"), "w") as f:
        f.write(f"# Formal suite results ({time.strftime('%Y-%m-%d %H:%M')})\n\n{table}\n\nSUITE: {'OK' if ok else 'PROBLEMS'}\n")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
