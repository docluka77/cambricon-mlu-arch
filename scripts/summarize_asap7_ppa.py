#!/usr/bin/env python3
"""Parse ASAP7 7nm OpenROAD PnR, OpenRCX SPEF, and 3-Corner OpenSTA logs."""

import pathlib
import re
import sys


def parse_block(d: pathlib.Path):
    ylog = (d / "yosys.log").read_text(errors="replace") if (d / "yosys.log").exists() else ""
    olog = (d / "openroad.log").read_text(errors="replace") if (d / "openroad.log").exists() else ""
    slog = (d / "sta_3corner.log").read_text(errors="replace") if (d / "sta_3corner.log").exists() else ""

    cells_m = re.findall(r"Number of cells:\s+(\d+)", ylog)
    yarea_m = re.findall(r"Chip area for top module [^:]+:\s+([0-9.]+)", ylog)
    if not yarea_m:
        yarea_m = re.findall(r"Chip area for module [^:]+:\s+([0-9.]+)", ylog)
    area_m = re.findall(r"Design area\s+([0-9.]+)\s+u\^2\s+([0-9.]+)%", olog)
    wl_m = re.findall(r"Total wire length = (\d+) um", olog)
    vias_m = re.findall(r"Total number of vias = (\d+)", olog)
    drc_f = d / "drc.rpt"
    drc = drc_f.read_text(errors="replace").count("violation type:") if drc_f.exists() else -1
    spef_list = list(d.glob("*.spef"))
    spef_sz = f"{spef_list[0].stat().st_size / 1e6:.2f}MB" if spef_list else "NONE"
    mode_m = re.findall(r"STA_MODE:\s+(\S+)", slog)
    mode = mode_m[-1] if mode_m else "PRE_PNR"

    # Extract clock period from sdc
    sdc_list = list(d.glob("*.sdc"))
    clk_ps = 0.0
    if sdc_list:
        m = re.search(r"-period\s+([0-9.]+)", sdc_list[0].read_text(errors="replace"))
        if m:
            clk_ps = float(m.group(1))

    # Macro count in mapped verilog
    v_list = list(d.glob("*_asap7.v"))
    macros = 0
    aldff = 0
    if v_list:
        vt = v_list[0].read_text(errors="replace")
        macros = len(re.findall(r"\bfakeram7_2048x39\s+", vt))
        aldff = vt.count("ALDFF")

    print(
        f"=== {d.name} | mode={mode} | clk={clk_ps:.0f}ps | ycells={cells_m[-1] if cells_m else '?'} "
        f"| yarea={yarea_m[-1] if yarea_m else '?'}u2 | macros={macros} | aldff={aldff} "
        f"| pnr_area={area_m[-1] if area_m else 'N/A'} | wl={wl_m[-1] if wl_m else 'N/A'}um "
        f"| vias={vias_m[-1] if vias_m else 'N/A'} | drc={drc} | spef={spef_sz} ==="
    )

    parts = re.split(r"=== CORNER_STA:\s+(\w+)\s+===", slog)
    for i in range(1, len(parts), 2):
        corner = parts[i]
        body = parts[i + 1]
        ws = re.findall(r"worst slack\s+([-\d.]+)", body)
        # Extract per-path group arrival/required/slack
        wns_max = float(ws[0]) if ws else None
        hold_min = float(ws[1]) if len(ws) > 1 else None
        crit_ps = (clk_ps - wns_max) if (clk_ps > 0 and wns_max is not None) else None
        fmax_ghz = (1000.0 / crit_ps) if (crit_ps and crit_ps > 0) else None
        pwr_m = re.findall(r"^Total\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)", body, re.M)
        pwr_mw = float(pwr_m[-1][3]) * 1000.0 if pwr_m else None
        leak_uw = float(pwr_m[-1][2]) * 1e6 if pwr_m else None
        sp = re.findall(r"Startpoint:\s+([^\n]+)", body)
        ep = re.findall(r"Endpoint:\s+([^\n]+)", body)
        crit_str = f"{crit_ps:.1f}ps ({fmax_ghz:.3f} GHz)" if crit_ps else "N/A"
        pwr_str = f"{pwr_mw:.3f}mW (leak {leak_uw:.2f}uW)" if pwr_mw is not None else "N/A"
        print(
            f"  {corner}: wns={wns_max}ps hold={hold_min}ps | Crit={crit_str} | Pwr={pwr_str}"
            f" | Path={sp[-1] if sp else '?'} -> {ep[-1] if ep else '?'}"
        )


def main():
    diag = "--diag" in sys.argv
    args = [a for a in sys.argv[1:] if a != "--diag"]
    root = pathlib.Path(args[0])
    for sub in sorted(root.iterdir()):
        if sub.is_dir() and ((sub / "yosys.log").exists() or (sub / "sta_3corner.log").exists()):
            parse_block(sub)
            if diag and (sub / "openroad.log").exists():
                lines = (sub / "openroad.log").read_text(errors="replace").splitlines()
                hits = [l for l in lines if any(k in l for k in ("RSZ-", "CTS-0019", "GRT-0018", "DRT-0194", "DRT-0195", "DRT-0199", "violations"))]
                for h in hits[-12:]:
                    print("    [DIAG]", h)


if __name__ == "__main__":
    main()
