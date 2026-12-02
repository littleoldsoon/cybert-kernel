#!/usr/bin/env python3
"""Derive a Moto defconfig overlay fragment from two resolved configs.

Input is the *resolved* .config pair (stock kernel vs our build), not the
defconfig fragments: only resolved configs separate "what Moto chose" from
"what Kconfig auto-derived" (CC_VERSION_TEXT, LD_VERSION, PAHOLE_VERSION ...).
Diffing defconfigs against stock would wrongly "restore" 5k auto symbols.

Usage:
  derive_moto_overlay.py --stock baseline/stock-config-6.1.115.txt \
                         --ours  probe-l1-config.logdir/.config \
                         --out   out/moto.config --report out/moto-report.json
"""
import argparse, json, os, re, sys

# Auto-derived / build-host specific symbols: never copy these into a fragment.
AUTO_PREFIX = ("CONFIG_CC_VERSION_TEXT", "CONFIG_GCC_VERSION", "CONFIG_CC_IS_",
               "CONFIG_CLANG_VERSION", "CONFIG_AS_IS_", "CONFIG_AS_VERSION",
               "CONFIG_LD_IS_", "CONFIG_LD_VERSION", "CONFIG_PAHOLE_VERSION",
               "CONFIG_RUSTC_VERSION", "CONFIG_LLD_VERSION", "CONFIG_BPF_PRELOAD_UMD")
AUTO_EXACT = {"CONFIG_LOCALVERSION", "CONFIG_LOCALVERSION_AUTO", "CONFIG_INIT_ENV_ARG_LIMIT"}
# Compiler-probe symbols: Kconfig derives them, a fragment cannot set them.
AUTO_PREFIX += ("CONFIG_CC_CAN_LINK", "CONFIG_CC_HAS_", "CONFIG_CC_IS_", "CONFIG_UAPI_HEADER_TEST")

# Symbols we deliberately do NOT copy from stock, with the reason we keep ours.
# Copying these looks "faithful" but breaks a KMI/module invariant.
NEVER_COPY = {
    "CONFIG_TRIM_UNUSED_KSYMS":
        "stock trims exports to UNUSED_KSYMS_WHITELIST; enabling it here without "
        "that whitelist would drop symbols the factory vendor modules import",
    "CONFIG_MODULE_SIG_ALL":
        "signing on our side needs Moto's private key; unsigned modules are a "
        "superset (loader stays permissive), signing is not required to boot",
    "CONFIG_MODULE_SIG_PROTECT":
        "same as MODULE_SIG_ALL: enforcing signatures needs the private key",
    "CONFIG_MODULE_SIG_KEY":
        "points at certs/mtk_signing_key.pem (private Moto build asset)",
}

# Subsystems whose absence likely breaks boot rather than merely a feature.
CRITICAL_PREFIX = ("CONFIG_MTK_", "CONFIG_DRM_MEDIATEK", "CONFIG_UFS", "CONFIG_MMC_MTK",
                   "CONFIG_PMIC", "CONFIG_REGULATOR_MT", "CONFIG_PINCTRL_MT",
                   "CONFIG_DM_", "CONFIG_FS_ENCRYPTION", "CONFIG_BLK_DEV_DM",
                   "CONFIG_CRYPTO_", "CONFIG_ARM_FFA")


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


def fmt(sym, val):
    return f"# {sym} is not set\n" if val == "n" else f"{sym}={val}\n"


def is_auto(sym):
    return sym in AUTO_EXACT or sym.startswith(AUTO_PREFIX)


def kconfig_index(tree):
    """symbol -> sorted list of files that define it (config SYM)."""
    idx = {}
    for root, _, files in os.walk(tree):
        for f in files:
            if not f.startswith("Kconfig"):
                continue
            path = os.path.join(root, f)
            try:
                text = open(path, encoding="utf-8", errors="replace").read()
            except OSError:
                continue
            for m in re.finditer(r"^config\s+(\w+)\s*$", text, re.M):
                idx.setdefault(m.group(1), []).append(os.path.relpath(path, tree))
    return idx


def classify(missing, idx):
    """Reachability: can Kconfig even produce this symbol in our tree?"""
    openable, absent, critical_absent = [], [], []
    for sym, val in missing:
        short = sym[len("CONFIG_"):]
        if idx.get(short):
            openable.append((sym, val, idx[short][:3]))
        else:
            absent.append((sym, val))
            if sym.startswith(CRITICAL_PREFIX):
                critical_absent.append(sym)
    return openable, absent, critical_absent


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stock", required=True)
    ap.add_argument("--ours", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--report", default=None)
    ap.add_argument("--include-auto", action="store_true")
    ap.add_argument("--kernel-tree", help="kernel source tree; enables reachability classification")
    ap.add_argument("--strict", action="store_true",
                    help="exit 6 if any boot-critical symbol is absent from the tree")
    a = ap.parse_args()

    stock, ours = parse(a.stock), parse(a.ours)
    missing_in_ours, changed, same = [], [], 0
    for sym, val in stock.items():
        if is_auto(sym) and not a.include_auto:
            continue
        if sym not in ours:
            missing_in_ours.append((sym, val))
        elif ours[sym] != val:
            changed.append((sym, val, ours[sym]))
        else:
            same += 1
    extra = [s for s in ours if s not in stock and not is_auto(s)]

    frag = []
    frag.append("# derived from baseline/stock-config-6.1.115.txt vs our build\n")
    frag.append("# regen: tools/derive_moto_overlay.py\n")
    review = [(s, v, o) for s, v, o in changed if s in NEVER_COPY]
    copy_changed = [(s, v, o) for s, v, o in changed if s not in NEVER_COPY]
    if copy_changed:
        frag.append("\n# --- value differs from our build: stock wins ---\n")
        frag += [fmt(s, v) for s, v, _ in copy_changed]
    if review:
        frag.append("\n# --- REVIEW: deliberately NOT copied (see moto-report.json) ---\n")
        frag += ["# %s: stock=%s ours=%s - %s\n" % (s, v, o, NEVER_COPY[s].split(";")[0])
                 for s, v, o in review]
    if missing_in_ours:
        frag.append("\n# --- absent from our build's config: ask Kconfig for it ---\n")
        frag += [fmt(s, v) for s, v in missing_in_ours]
    with open(a.out, "w", encoding="utf-8") as fh:
        fh.writelines(frag)

    openable = absent = critical_absent = []
    critical_changed = [sym for sym, sv, ov in changed if sym.startswith(CRITICAL_PREFIX)]
    if a.kernel_tree:
        idx = kconfig_index(a.kernel_tree)
        openable, absent, critical_absent = classify(missing_in_ours, idx)
        with open(a.out, "a", encoding="utf-8") as fh:
            fh.write("\n# --- absent from tree, cannot be enabled: reviewed boundary ---\n")
            fh.writelines(fmt(s_, v) for s_, v in absent)

    report = {
        "stock_symbols": len(stock),
        "our_symbols": len(ours),
        "identical": same,
        "changed": len(changed),
        "missing_in_ours": len(missing_in_ours),
        "extra_in_ours": len(extra),
        "fragment_lines": len(frag),
        "changed_sample": changed[:20],
        "review_never_copy": [{"symbol": s, "stock": v, "ours": o, "why": NEVER_COPY[s]}
                              for s, v, o in review],
        "missing_sample": [s for s, _ in missing_in_ours[:20]],
        "kconfig_classified": bool(a.kernel_tree),
        "openable": len(openable),
        "openable_sample": [s for s, _, _ in openable[:20]],
        "absent_from_tree": len(absent),
        "absent_from_tree_sample": [s for s, _ in absent[:40]],
        "critical_absent": critical_absent,
        "critical_changed": critical_changed,
        "verdict": ("BLOCKED: boot-critical symbol absent from tree" if critical_absent
                    else ("BLOCKED: boot-critical value differs (stock wins) - must be enabled"
                          if critical_changed else
                          ("PARTIAL: some symbols absent from tree" if absent else "OK"))),
    }
    if a.report:
        json.dump(report, open(a.report, "w"), indent=2)
    print(json.dumps(report, indent=2))
    if a.strict and (critical_absent or critical_changed):
        return 6
    return 0


if __name__ == "__main__":
    sys.exit(main())
