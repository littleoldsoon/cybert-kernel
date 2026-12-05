#!/usr/bin/env python3
"""Build .github/overlays/moto.config: make our config equal the factory config.

Why "equal", not "delta": the factory `kernel/configs/moto` fragment is private,
and the earlier delta-chasing approach was fragile - every new build produced a
different delta, so a fragment generated from build N silently un-did what build
N-1 had turned off (symbols "came back"). The factory resolved .config is a
stable target instead: emit every boolean/tristate it sets, plus switches for
every MediaTek driver it leaves out (it ships exactly ONE CONFIG_MTK_*: MTK_GZVM).

Auto-derived symbols (CC_VERSION_TEXT, LD_VERSION, ...) are never emitted: they
are computed by Kconfig and only produce noise.
"""
import argparse, json, re, sys

# never emit: computed by Kconfig from the toolchain / environment
AUTO = ("CONFIG_CC_VERSION_TEXT", "CONFIG_GCC_VERSION", "CONFIG_CC_IS_",
        "CONFIG_CLANG_VERSION", "CONFIG_AS_IS_", "CONFIG_AS_VERSION",
        "CONFIG_LD_IS_", "CONFIG_LD_VERSION", "CONFIG_PAHOLE_VERSION",
        "CONFIG_RUSTC_VERSION", "CONFIG_LLD_VERSION", "CONFIG_LOCALVERSION",
        "CONFIG_MODULE_SIG_KEY", "CONFIG_SYSTEM_TRUSTED_KEYS",
        "CONFIG_UNUSED_KSYMS_WHITELIST", "CONFIG_DEBUG_INFO_BTF_MODULES")

MTK_FAMILY = re.compile(
    r"CONFIG_(MTK|MEDIATEK|COMMON_CLK_MT|DRM_MEDIATEK|SND_SOC_MT|MMC_MTK|PINCTRL_MT|"
    r"MFD_MT|REGULATOR_MT|CHARGER_MT|BATTERY_MT|THERMAL_MT|RTC_MT|SERIAL_MT|I2C_MT|"
    r"SPI_MT|TYPEC_MT|MT6)")

ALWAYS = [
    "CONFIG_ARCH_MEDIATEK", "CONFIG_CFG80211", "CONFIG_ARM_FFA_TRANSPORT",
    "CONFIG_ZRAM_WRITEBACK", "CONFIG_SYSCON_REBOOT_MODE", "CONFIG_GENERIC_ADC_THERMAL",
    "CONFIG_V4L2_FLASH_LED_CLASS", "CONFIG_LEDS_PWM", "CONFIG_IIO_KFIFO_BUF",
    "CONFIG_IIO_TRIGGERED_BUFFER", "CONFIG_ARM_DSU_PMU", "CONFIG_TEE",
    "CONFIG_MTK_APUSYS_VPU", "CONFIG_MTK_MDPM", "CONFIG_TRUSTY_INTERRUPT_FIQ_ONLY",
]

# Stock values that must not be copied verbatim (they need private assets).
NEVER_COPY = {
    "CONFIG_TRIM_UNUSED_KSYMS": "n",
}

HEADER = """# Motorola "moto" defconfig overlay - DERIVED, not original.
#
# Factory kernel/configs/moto is private. This fragment reconstructs its effect
# from data: <stock .config extracted from the factory boot.img> is the target,
# and every MediaTek driver the factory leaves out is switched off explicitly
# (the factory ships no in-kernel MTK platform drivers at all).
# Regenerate: tools/build_moto_overlay.py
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stock", required=True)
    ap.add_argument("--ours", help="our last resolved config (only to find MTK extras)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--unbacked-out")
    ap.add_argument("--vendor", help="kmi report, accepted for compatibility")
    a = ap.parse_args()

    stock = parse(a.stock)
    ours = parse(a.ours) if a.ours else {}

    lines, skipped = [], 0
    for sym in sorted(stock):
        val = stock[sym]
        if sym.startswith(AUTO) or sym in AUTO:
            skipped += 1
            continue
        if val in ("y", "m", "n"):
            lines.append("# %s is not set\n" % sym if val == "n" else "%s=%s\n" % (sym, val))
        else:
            skipped += 1  # strings/ints: environment-specific, never copy

    # MediaTek drivers our build turns on although the factory has none of them.
    mtk_extra = sorted(s for s, v in ours.items()
                       if v != "n" and stock.get(s, "n") == "n" and MTK_FAMILY.search(s))
    have = {re.match(r"^#? ?(CONFIG_\w+)", l).group(1) for l in lines}
    for sym in mtk_extra + ALWAYS:
        if sym not in have:
            lines.append("# %s is not set\n" % sym)
            have.add(sym)

    # NEVER_COPY: stock values that are actively harmful without private assets.
    # Stock relies on UNUSED_KSYMS_WHITELIST=abi_symbollist.raw to keep the
    # symbols vendor modules import; copying TRIM_UNUSED_KSYMS=y with an empty
    # whitelist drops them (measured: KMI 496/496 -> thousands missing).
    for sym, val in NEVER_COPY.items():
        want = "# %s is not set\n" % sym if val == "n" else "%s=%s\n" % (sym, val)
        lines = [l for l in lines if not re.match(r"^#? ?%s[= ]" % sym, l)]
        lines.append(want)
    missing_nc = [s for s in NEVER_COPY if not any(l.startswith("# %s is not set" % s) or l.startswith("%s=" % s) for l in lines)]
    if missing_nc:
        raise SystemExit("SELF-CHECK FAILED: NEVER_COPY not applied: %s" % missing_nc)

    with open(a.out, "w", encoding="utf-8") as fh:
        fh.write(HEADER + "\n" + "".join(lines))

    report = {
        "stock_symbols": len(stock),
        "emitted": len(lines),
        "skipped_auto_or_string": skipped,
        "mtk_extras_disabled": len(mtk_extra),
        "out": a.out,
    }
    if a.unbacked_out:
        with open(a.unbacked_out, "w", encoding="utf-8") as fh:
            fh.write("# superseded by the stock-faithful fragment; kept for history\n")
            fh.write("".join("# %s is not set\n" % s for s in mtk_extra))
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
