#!/usr/bin/env python3
"""Merge official OpenROAD-flow-scripts ASAP7 RVT TT NLDM .lib files into a
single Liberty file for Yosys/ABC mapping, while marking ORFS DONT_USE_CELLS.
OpenROAD PnR and 3-corner OpenSTA read the unmodified official SS/TT/FF libs."""

import fnmatch
import pathlib
import re
import sys

DONT_USE_PATTERNS = [
    "*x1p*_ASAP7*",
    "*xp*_ASAP7*",
    "SDF*",
    "ICG*",
    "TAPCELL*",
    "FILLER*",
    "DECAP*",
]


def extract_balanced_blocks(text: str, keyword: str):
    """Extract top-level keyword (name) { ... } blocks with brace matching."""
    pattern = re.compile(rf"(?m)^[ \t]*{keyword}\s*\(([^)]+)\)\s*\{{")
    blocks = []
    pos = 0
    while True:
        m = pattern.search(text, pos)
        if not m:
            break
        start = m.start()
        name = m.group(1).strip().strip('"')
        i = m.end() - 1
        depth = 0
        while i < len(text):
            ch = text[i]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    blocks.append((name, text[start : i + 1]))
                    pos = i + 1
                    break
            i += 1
        else:
            break
    return blocks


def should_dont_use(cell_name: str) -> bool:
    return any(fnmatch.fnmatch(cell_name, pat) for pat in DONT_USE_PATTERNS)


def mark_dont_use(cell_block: str, cell_name: str) -> str:
    if not should_dont_use(cell_name):
        return cell_block
    if re.search(r"\bdont_use\s*:", cell_block):
        return cell_block
    return re.sub(r"\{", "{\n    dont_use : true;", cell_block, count=1)


def main():
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <asap7_pdk_dir> <out_merged_lib>", file=sys.stderr)
        sys.exit(1)

    pdk = pathlib.Path(sys.argv[1])
    out_lib = pathlib.Path(sys.argv[2])
    nldm = pdk / "lib" / "NLDM"

    libs = [
        nldm / "asap7sc7p5t_SEQ_RVT_TT_nldm_220123.lib",
        nldm / "asap7sc7p5t_INVBUF_RVT_TT_nldm_220122.lib",
        nldm / "asap7sc7p5t_SIMPLE_RVT_TT_nldm_211120.lib",
        nldm / "asap7sc7p5t_AO_RVT_TT_nldm_211120.lib",
        nldm / "asap7sc7p5t_OA_RVT_TT_nldm_211120.lib",
    ]
    for lf in libs:
        if not lf.is_file():
            raise FileNotFoundError(f"Missing official ASAP7 Liberty file: {lf}")

    # Take header from first library up to first template/cell block
    first_txt = libs[0].read_text(encoding="utf-8", errors="replace")
    m_first = re.search(
        r"(?m)^[ \t]*(?:lu_table_template|power_lut_template|normalized_driver_waveform|cell)\s*\(",
        first_txt,
    )
    if not m_first:
        raise RuntimeError("Could not locate Liberty header boundary")
    header = first_txt[: m_first.start()]
    header = re.sub(r"library\s*\([^)]+\)", "library (asap7sc7p5t_RVT_TT_merged)", header, count=1)

    seen_tmpls = {}
    seen_cells = {}
    dont_use_cnt = 0

    for lf in libs:
        txt = lf.read_text(encoding="utf-8", errors="replace")
        for kw in ("normalized_driver_waveform", "lu_table_template", "power_lut_template"):
            for name, blk in extract_balanced_blocks(txt, kw):
                key = (kw, name)
                if key not in seen_tmpls:
                    seen_tmpls[key] = blk
        for cname, blk in extract_balanced_blocks(txt, "cell"):
            if cname not in seen_cells:
                blk2 = mark_dont_use(blk, cname)
                if blk2 != blk:
                    dont_use_cnt += 1
                seen_cells[cname] = blk2

    out_lib.parent.mkdir(parents=True, exist_ok=True)
    with out_lib.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write(header)
        for blk in seen_tmpls.values():
            fh.write("\n" + blk + "\n")
        for blk in seen_cells.values():
            fh.write("\n" + blk + "\n")
        fh.write("\n}\n")

    print(
        f"Merged {len(libs)} ASAP7 RVT TT libs -> {out_lib} "
        f"(templates={len(seen_tmpls)}, cells={len(seen_cells)}, dont_use={dont_use_cnt})"
    )


if __name__ == "__main__":
    main()
