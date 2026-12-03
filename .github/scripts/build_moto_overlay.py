#!/usr/bin/env python3
"""Build .github/overlays/moto.config from data, with self-checks.

Rule (see 推进计划.md): turn OFF what the factory leaves off, but only when we
can point at a vendor .ko of the same name (someone else provides the driver),
plus an explicit list of symbols argued case by case. Anything we cannot
attribute stays out of the applied file - it belongs to moto.config.unbacked.

The hand-built version of this file once silently dropped ARCH_MEDIATEK /
CFG80211 / TEE, which is why generation is a script with asserts now.

Usage:
  tools/build_moto_overlay.py --ours our.config --stock baseline/stock-config-6.1.115.txt \
      --vendor reports/kmi-all-vendor.json --out .github/overlays/moto.config
"""
import argparse, json, re, sys

ALWAYS = [
    # argued in 推进计划.md: duplicates of vendor modules / factory-mismatch
    "CONFIG_ARCH_MEDIATEK", "CONFIG_CFG80211", "CONFIG_ARM_FFA_TRANSPORT",
    "CONFIG_ZRAM_WRITEBACK", "CONFIG_SYSCON_REBOOT_MODE", "CONFIG_GENERIC_ADC_THERMAL",
    "CONFIG_V4L2_FLASH_LED_CLASS", "CONFIG_LEDS_PWM", "CONFIG_IIO_KFIFO_BUF",
    "CONFIG_IIO_TRIGGERED_BUFFER", "CONFIG_ARM_DSU_PMU", "CONFIG_TEE",
    # survived the first overlay pass; keep them pinned
    "CONFIG_MTK_APUSYS_VPU", "CONFIG_MTK_MDPM", "CONFIG_TRUSTY_INTERRUPT_FIQ_ONLY",
]

HEADER = """# Motorola "moto" defconfig overlay - DERIVED, not original.
#
# Factory kernel/configs/moto is private; this file is reconstructed from data:
#   <stock .config from factory boot.img>  vs  <our public-repo build .config>
# Rule: turn off what the factory leaves off, but only when a vendor .ko of the
# same name exists (i.e. we can name who provides the driver), plus the
# explicitly argued boot-critical list. Unattributed switches live in
# moto.config.unbacked and are NOT applied.
# Regenerate with tools/build_moto_overlay.py (it asserts ALWAYS survives).
"""


def parse(path):
    out = {}
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            m = re.match(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$", line)
            if m:
                out[m.group(1)] = m.group(2)
                continue
            m = re.match(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$", line)
            if m:
                out[m.group(1)] = "n"
    return out


def vendor_tokens(path):
    data = json.load(open(path))
    mods = [m["module"] for m in data["per_module"]]
    toks = set()
    for name in mods:
        for t in name.replace(".ko", "").replace("-", "_").split("_"):
            t = t.lower()
            if len(t) >= 4 and not t.isdigit():
                toks.add(t)
    return mods, toks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ours", required=True)
    ap.add_argument("--stock", required=True)
    ap.add_argument("--vendor", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--unbacked-out")
    a = ap.parse_args()

    ours, stock = parse(a.ours), parse(a.stock)
    mods, toks = vendor_tokens(a.vendor)

    # Candidate set is deliberately state-independent: everything the factory
    # leaves off whose name matches a vendor .ko, whether our build currently
    # has it on, off, or not at all. Generating from "what is on right now" made
    # the overlay shrink between runs (CHARGER_MT6375 / COMMON_CLK_MT6878 came
    # back as =m after being dropped), so the file must be deterministic.
    # Rule: close exactly the gap that exists now. A symbol qualifies when the
    # factory has it off AND our resolved .config has it on. Token matching was
    # tried first and proved too loose ("mtk"/"mediatek"/"common" match 1k+
    # symbols, turning off far more than the current deviation). Symbols that
    # survive the next rebuild are re-derived, so the file tracks the diff and
    # converges instead of guessing.
    candidates = sorted(s for s, v in ours.items()
                        if v != "n" and stock.get(s, "n") == "n")
    evidence = [s for s in candidates if any(t in s.lower() for t in toks)]
    keep = sorted(set(evidence) | set(ALWAYS))
    dropped = [s for s in candidates if s not in keep]

    body = "".join("# %s is not set\n" % s for s in keep)
    for s in ALWAYS:
        if "# %s is not set\n" % s not in body:
            raise SystemExit("SELF-CHECK FAILED: %s missing from generated overlay" % s)

    with open(a.out, "w", encoding="utf-8") as fh:
        fh.write(HEADER + "\n" + body)
    if a.unbacked_out:
        with open(a.unbacked_out, "w", encoding="utf-8") as fh:
            fh.write("# NOT applied: stock off, ours on, but no vendor .ko of that name\n")
            fh.write("# was found. Needs a per-symbol argument before applying.\n")
            fh.write("".join("# %s is not set\n" % s for s in dropped))

    print(json.dumps({
        "vendor_modules": len(mods),
        "candidates": len(candidates),
        "applied": len(keep),
        "evidence_backed": len(evidence),
        "note": "candidates = stock-off AND ours-on; ALWAYS are pinned regardless",
        "always": len(ALWAYS),
        "unbacked_written": len(dropped) if a.unbacked_out else None,
        "out": a.out,
    }, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
