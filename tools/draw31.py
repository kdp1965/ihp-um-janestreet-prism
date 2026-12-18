"""draw31.py RUN_DIR...: one line per draw (tools/draw31.sh): placement, routing plan, repairs, timing going into the router."""
import glob, json, os, re, sys

def grep(pattern, paths, last=True):
    hits = []
    for p in paths:
        try:
            hits += re.findall(pattern, open(p, errors="replace").read())
        except OSError:
            pass
    return (hits[-1] if hits else None) if last else hits

for run in sys.argv[1:]:
    run = run.rstrip("/"); out = [os.path.basename(run)]
    gpl = [p for p in glob.glob(f"{run}/*globalplacement*/*.log") if "skipio" not in p]
    if gpl:
        out.append("GPL density %s HPWL %s cong %s" % (
            grep(r"New Target Density:\s+([0-9.]+)", gpl) or grep(r"Placement target density:\s+([0-9.]+)", gpl),
            grep(r"Final HPWL \(um\):\s+([0-9.]+)", gpl), grep(r"final weighted congestion:\s*([0-9.]+)", gpl)))
    for step, name in (("*-openroad-globalrouting", "GRT"), ("*-openroad-resizertimingpostgrt", "post-RSZ GRT")):
        logs = glob.glob(f"{run}/{step}/*.log")
        # rows: Layer Resource Demand Usage(%) MaxH / MaxV / Total
        m3 = grep(r"Metal3\s+\d+\s+\d+\s+([0-9.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", logs)
        tot = grep(r"Total\s+\d+\s+\d+\s+([0-9.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", logs)
        if m3: out.append("%s Metal3 %s/%s total %s/%s" % (name, m3[0], m3[1], tot[0] if tot else "?", tot[1] if tot else "?"))
    rsz = glob.glob(f"{run}/*-openroad-resizertimingpostgrt/*.log")
    if rsz:
        out.append("RSZ setup-viol endpoints %s, hold buffers %s%s" % (
            grep(r"Found (\d+) endpoints with setup violations", rsz), grep(r"Inserted (\d+) hold buffers", rsz),
            ", UNREPAIRED setup" if grep(r"(Unable to repair all setup)", rsz) else ""))
    states = sorted(glob.glob(f"{run}/*/state_out.json"), key=os.path.getmtime)
    if states:
        m = json.load(open(states[-1])).get("metrics", {})
        def ws(kind, corner):
            v = m.get(f"timing__{kind}__ws__corner:{corner}"); return "%.3f" % v if v is not None else "?"
        # the mid-PNR STA of 3.1.0rc1 reports an implausible typ corner (-36 ns): slow and fast only
        out.append("after %s: setup slow %s fast %s | hold slow %s fast %s" % (
            os.path.basename(os.path.dirname(states[-1])).split("-", 1)[1],
            ws("setup", "nom_slow_1p08V_125C"), ws("setup", "nom_fast_1p32V_m40C"), ws("hold", "nom_slow_1p08V_125C"), ws("hold", "nom_fast_1p32V_m40C")))
    log = f"{run}.log"
    if os.path.exists(log):
        t = open(log, errors="replace").read()
        if "DRT-0218" in t: out.append("DRT-0218")
        err = re.findall(r"ERROR\s+(.{0,90})", t)
        if err and "RUN EXIT 0" not in t: out.append("ERROR: " + err[0].strip())
    print(" ; ".join(out))
