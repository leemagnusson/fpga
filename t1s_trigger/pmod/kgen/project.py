"""Project file, ERC/DRC runners and report summaries."""
import json, os, subprocess, collections

def write_pro(outdir, project, root_uuid, sheets, rules, classes, patterns=()):
    """rules: board minimums (mm). classes: list of net class dicts. patterns: [(class, pattern)]."""
    base = {"bus_width": 12, "line_style": 0, "microvia_diameter": 0.3, "microvia_drill": 0.1, "wire_width": 6,
            "pcb_color": "rgba(0, 0, 0, 0.000)", "schematic_color": "rgba(0, 0, 0, 0.000)", "diff_pair_gap": 0.2,
            "diff_pair_via_gap": 0.25, "diff_pair_width": 0.2, "priority": 0}
    cl = []
    for i, c in enumerate(classes):
        e = dict(base); e.update(c)
        if e["name"] == "Default": e["priority"] = 2147483647
        else: e["priority"] = i
        cl.append(e)
    pro = {
        "board": {"design_settings": {"defaults": {"board_outline_line_width": 0.1, "copper_line_width": 0.2,
                  "silk_line_width": 0.12, "silk_text_size_h": 0.8, "silk_text_size_v": 0.8, "silk_text_thickness": 0.12},
                  "rules": rules, "track_widths": [0.0], "via_dimensions": [{"diameter": 0.0, "drill": 0.0}],
                  "zones_allow_external_fillets": False,
                  "rule_severities": {"lib_footprint_issues": "ignore", "lib_footprint_mismatch": "ignore",
                                      "silk_overlap": "ignore", "silk_over_copper": "ignore", "silk_edge_clearance": "ignore",
                                      "text_height": "ignore", "text_thickness": "ignore"}},
                  "layer_presets": [], "viewports": []},
        "boards": [], "cvpcb": {"equivalence_files": []},
        "erc": {"rule_severities": {"lib_symbol_issues": "ignore", "lib_symbol_mismatch": "ignore", "footprint_link_issues": "ignore",
                                    "global_label_dangling": "error", "unconnected_wire_endpoint": "ignore"}},
        "libraries": {"pinned_footprint_libs": [], "pinned_symbol_libs": []},
        "meta": {"filename": project + ".kicad_pro", "version": 3},
        "net_settings": {"classes": cl, "meta": {"version": 4},
                         "netclass_patterns": [{"netclass": c, "pattern": p} for c, p in patterns]},
        "pcbnew": {"last_paths": {}, "page_layout_descr_file": ""},
        "schematic": {"legacy_lib_dir": "", "legacy_lib_list": []},
        "sheets": [[root_uuid, "Root"]] + [[s[2], s[1]] for s in sheets], "text_variables": {}}
    json.dump(pro, open(os.path.join(outdir, project + ".kicad_pro"), "w"), indent=2)

def erc(outdir, project, show=12):
    out = os.path.join(outdir, "out"); os.makedirs(out, exist_ok=True)
    rep = os.path.join(out, "erc.json")
    subprocess.run(["kicad-cli", "sch", "erc", "--severity-all", "--format", "json", "-o", rep,
                    os.path.join(outdir, project + ".kicad_sch")], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    j = json.load(open(rep))
    cnt = collections.Counter(); ex = collections.defaultdict(list)
    for sh in j.get("sheets", []):
        for v in sh.get("violations", []):
            if v.get("excluded"): continue
            key = (v["severity"], v["type"]); cnt[key] += 1
            if len(ex[key]) < show:
                ex[key].append(v["description"] + " :: " + " | ".join(i.get("description", "") for i in v.get("items", [])))
    print(f"ERC {project}: {sum(cnt.values())} violations")
    for key, n in sorted(cnt.items()):
        print(f"  {key[0]:8} {key[1]:32} {n}")
        for e in ex[key][:show]: print("      ", e[:230])
    return cnt

def drc(outdir, project, show=10, parity=True, board=None, regions=None, offset=(50.0, 50.0)):
    """Run KiCad's DRC and print a summary. board: check this board file (name without extension) with the
    project's rules. regions: [(x0, y0, x1, y1)] in board mm; only what lies inside one of them is counted."""
    out = os.path.join(outdir, "out"); os.makedirs(out, exist_ok=True)
    name = board or project
    if board and board != project and not os.path.exists(os.path.join(outdir, board + ".kicad_pro")):
        import shutil                                    # (saving the board normally writes its project file with the board's rules)
        shutil.copy(os.path.join(outdir, project + ".kicad_pro"), os.path.join(outdir, board + ".kicad_pro"))
    rep = os.path.join(out, "drc.json" if name == project else f"drc_{name}.json")
    cmd = ["kicad-cli", "pcb", "drc", "--severity-all", "--format", "json", "-o", rep]
    if parity: cmd.append("--schematic-parity")
    subprocess.run(cmd + [os.path.join(outdir, name + ".kicad_pcb")], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    j = json.load(open(rep))
    def inside(v):
        if not regions: return True
        for it in v.get("items", []):
            p = it.get("pos", {}); x, y = p.get("x", 0) - offset[0], p.get("y", 0) - offset[1]
            if any(r[0] <= x <= r[2] and r[1] <= y <= r[3] for r in regions): return True
        return False
    total = {}
    for sect in ("violations", "unconnected_items", "schematic_parity"):
        cnt = collections.Counter(); ex = collections.defaultdict(list)
        for v in j.get(sect, []):
            if v.get("excluded") or v["type"].startswith(("silk_", "lib_footprint", "text_")): continue
            if not inside(v): continue
            key = (v["severity"], v["type"]); cnt[key] += 1
            if len(ex[key]) < show:
                its = v.get("items", [])
                pos = its[0].get("pos", {}) if its else {}
                ex[key].append(f'({pos.get("x", 0):.2f},{pos.get("y", 0):.2f}) ' + v["description"][:60] + " :: " + " | ".join(i.get("description", "")[:70] for i in its))
        print(f"DRC {project} {sect}: {sum(cnt.values())}")
        for key, n in sorted(cnt.items()):
            print(f"  {key[0]:8} {key[1]:30} {n}")
            for e in ex[key][:show]: print("      ", e[:260])
        total[sect] = sum(cnt.values())
    return total
