# cybert / MT6897 — Phase 2A probe (Kleaf workspace assembly + bazel --nobuild)
#
# Goal: run the 2A probe in a clean GitHub runner, not on the local WSL disk.
# It assembles a minimal Kleaf workspace from public Motorola/AOSP repos and
# attempts:
#   bazel query //kernel_device_modules-6.1:all
#   bazel build --nobuild //...:mgk_64_k61_kernel_aarch64.user
#
# Levels (input `level`):
#   l0  bazel build --nobuild (analysis only)              ~5-10 min
#   l1  real compile of the cheapest TRUE prerequisite in the same action
#       graph: build.config rule + `make defconfig` stage  ~3-8 min
#       (exercises kernel_env / hermetic tools / sysroot / imported libs,
#        i.e. exactly where the 2A placeholders are)
#   l2  full Image.lz4                                     ~30-60 min
#   l4  dist target - NOT reachable from public repos
#
# L1 exists so a cheap failure points at placeholder prebuilts (fixable from
# public repos) instead of costing an hour first. See 推进计划.md §5.1.
# The logs are the deliverable.
#
# IMPORTANT: do not flash anything produced by this workflow.

name: cybert phase2a probe

on:
  workflow_dispatch:
    inputs:
      flavor:
        description: "Kleaf flavor"
        type: choice
        options:
          - a14
          - a16
        default: a14
      skip_clang:
        description: "Skip clang download (l0 only; l1/l2 need real clang)"
        type: boolean
        default: false
      level:
        description: "Build level: l0=analysis only, l1=config stage (cheap real compile), l2=full Image.lz4, l4=dist (needs vendor sources)"
        type: choice
        options:
          - l0
          - l1
          - l2
          - l4
        default: l1

permissions:
  contents: read

concurrency:
  group: cybert-phase2a-${{ github.ref }}-${{ inputs.flavor }}
  cancel-in-progress: true

env:
  WORKDIR: /mnt/build
  WS: /mnt/build/kleaf-ws

jobs:
  probe:
    name: probe-${{ inputs.flavor }}
    runs-on: ubuntu-24.04
    timeout-minutes: 360

    steps:
      - name: Checkout repo
        uses: actions/checkout@v4
        with:
          fetch-depth: 1

      - name: Free disk space
        uses: easimon/maximize-build-space@master
        with:
          root-reserve-mb: 4096
          temp-reserve-mb: 1024
          swap-size-mb: 4096
          build-mount-path: /mnt/build
          build-mount-path-ownership: runner:runner
          remove-dotnet: true
          remove-android: true
          remove-haskell: true
          remove-codeql: true
          remove-docker-images: true

      - name: Fix build root ownership
        run: |
          sudo mkdir -p "$WORKDIR"
          sudo chown -R "$(id -u):$(id -g)" "$WORKDIR" || sudo chmod -R 0777 "$WORKDIR"
          df -h /mnt/build
          nproc
          free -h

      - name: Install dependencies
        run: |
          # Ubuntu mirrors on the runner are occasionally unreachable for the
          # security pocket; a single flaky .deb must not kill a 40-min run.
          sudo apt-get update -o Acquire::Retries=5 -o Acquire::ForceIPv4=true \
            || sudo apt-get update -o Acquire::Retries=5 -o Acquire::ForceIPv4=true

          BASE="git curl ca-certificates openjdk-17-jdk-headless bc bison flex
                libssl-dev libelf-dev lz4 xz-utils zstd cpio rsync python3
                python3-pip binutils-aarch64-linux-gnu gcc-aarch64-linux-gnu
                device-tree-compiler"
          base_ok=0
          for i in 1 2 3; do
            # shellcheck disable=SC2086
            if sudo apt-get install -y --no-install-recommends \
                 -o Acquire::Retries=5 -o Acquire::ForceIPv4=true $BASE; then
              base_ok=1; break
            fi
            echo "apt base attempt $i failed; retrying in 15s"
            sleep 15
          done
          if [ "$base_ok" != 1 ]; then
            echo "::error::base apt install failed after 3 attempts"
            exit 1
          fi

          # dwarves/pahole only feeds BTF (CONFIG_DEBUG_INFO_BTF). Optional here:
          # warn instead of failing the whole probe if the mirror is down.
          pahole_ok=0
          for i in 1 2 3; do
            if sudo apt-get install -y --no-install-recommends \
                 -o Acquire::Retries=5 -o Acquire::ForceIPv4=true dwarves; then
              pahole_ok=1; break
            fi
            echo "apt dwarves attempt $i failed; retrying in 15s"
            sleep 15
          done
          if [ "$pahole_ok" != 1 ] || ! command -v pahole >/dev/null; then
            echo "::warning::pahole/dwarves unavailable; BTF generation will fail later (L2)"
          else
            pahole --version || true
          fi
          java -version
          python3 --version

      - name: Verify probe script revision
        # Non-blocking on purpose: a stale checkout must not kill the run, it must be visible.
        # The real gate is the marker line at the top of probe-all.log (and the summary below).
        run: |
          REVFILE="$GITHUB_WORKSPACE/.github/scripts/PROBE_REVISION"
          ACTUAL=$(cat "$REVFILE" 2>/dev/null | tr -d '[:space:]')
          SCRIPT_READS_REV=$(grep -c 'PROBE_REVISION' "$GITHUB_WORKSPACE/.github/scripts/setup-kleaf-2a.sh" || true)
          echo "repo PROBE_REVISION: ${ACTUAL:-<missing>}"
          echo "script reads PROBE_REVISION: ${SCRIPT_READS_REV} occurrence(s) (want >=1)"
          # No hardcoded expected value: a second copy of "truth" is exactly how the
          # previous run got blocked. The revision is whatever the checkout says; the
          # run's own first log line (marker) is the evidence of what actually ran.
          if [ ! -f "$REVFILE" ]; then
            echo "::warning::PROBE_REVISION missing in checkout — the script will log PROBE_MARKER unknown"
          fi
          if [ "${SCRIPT_READS_REV:-0}" -lt 1 ]; then
            echo "::warning::setup-kleaf-2a.sh does not read PROBE_REVISION — this checkout predates the single-source-of-truth fix"
          fi
          echo "revision: ${ACTUAL:-<missing>}"
          # hard requirement: the marker must be produced by the run, so grep the script for the log line
          grep -q 'PROBE_MARKER' "$GITHUB_WORKSPACE/.github/scripts/setup-kleaf-2a.sh" || {
            echo "FATAL: the script never logs a PROBE_MARKER line; refusing to run a blind probe."
            exit 1
          }

      - name: Run 2A probe
        id: probe
        continue-on-error: true
        env:
          LOCAL: "0"
          KLEAF_FLAVOR: ${{ inputs.flavor }}
          PROBE_SKIP_CLANG: ${{ inputs.skip_clang && '1' || '0' }}
          PROBE_LEVEL: ${{ inputs.level }}
        run: |
          # pipefail: without it, `| tee` makes the step exit 0 even when the
          # probe fails, which is how a failed L1 reported outcome=success.
          set -o pipefail
          bash "$GITHUB_WORKSPACE/.github/scripts/setup-kleaf-2a.sh" "$WS" 2>&1 | tee /mnt/build/probe-all.log

      - name: Derive overlay delta from the stock .config
        if: always()
        continue-on-error: true
        run: |
          # Data derivation, not guesswork: diff the resolved .config we built
          # against the stock .config extracted from the factory boot.img.
          CFG="$(find -L /mnt/build/kleaf-ws/bazel-bin -name '.config' 2>/dev/null | head -1 || true)"
          STOCK=""
          for c in "$GITHUB_WORKSPACE/baseline/stock-config-6.1.115.txt" \
                   "$GITHUB_WORKSPACE/.github/baseline/stock-config-6.1.115.txt"; do
            [ -f "$c" ] && { STOCK="$c"; break; }
          done
          TOOL=""
          for t in "$GITHUB_WORKSPACE/.github/scripts/derive_moto_overlay.py" \
                   "$GITHUB_WORKSPACE/tools/derive_moto_overlay.py"; do
            [ -f "$t" ] && { TOOL="$t"; break; }
          done
          if [ -z "$CFG" ];    then echo "::warning::no .config produced; cannot derive overlay delta"; exit 0; fi
          if [ -z "$STOCK" ];  then echo "::warning::stock config not found in checkout"; exit 0; fi
          if [ -z "$TOOL" ]; then echo "::warning::derive_moto_overlay.py not in checkout (.github/scripts or tools/)"; exit 0; fi
          echo "tool        : $TOOL"
          mkdir -p /mnt/build/derive
          echo "our config : $CFG"
          echo "stock config: $STOCK"
          python3 "$TOOL" --stock "$STOCK" --ours "$CFG" \
            --out /mnt/build/derive/moto.config \
            --report /mnt/build/derive/moto-report.json \
            --kernel-tree /mnt/build/kleaf-ws/kernel-6.1 \
            | tee /mnt/build/derive/derive.log

      - name: Collect outputs into .github/output
        if: always()
        run: |
          OUT="$GITHUB_WORKSPACE/.github/output"
          mkdir -p "$OUT"
          for f in \
            /mnt/build/probe-all.log \
            /mnt/build/kleaf-ws/probe-query.log \
            /mnt/build/kleaf-ws/probe-nobuild.log \
            /mnt/build/kleaf-ws/probe-l1-query.log \
            /mnt/build/kleaf-ws/probe-l1-config.log \
            /mnt/build/kleaf-ws/probe-l1-diag.log \
            /mnt/build/kleaf-ws/probe-platforms.log \
            /mnt/build/kleaf-ws/probe-build.log \
            /mnt/build/kleaf-ws/probe-dist.log \
            /mnt/build/derive/moto.config \
            /mnt/build/derive/moto-report.json \
            /mnt/build/derive/derive.log \
            "$GITHUB_WORKSPACE/.github/scripts/PROBE_REVISION" ; do
            if [ -f "$f" ]; then cp -f "$f" "$OUT/$(basename "$f")"; fi
          done
          # bazel-bin is a symlink: without -L find refuses to descend and the
          # .config silently never reaches the artifact (this happened in rev17).
          find -L /mnt/build/kleaf-ws/bazel-bin \( -name '.config' -o -name 'build.config' \) 2>/dev/null \
            | head -5 | while read -r f; do
                case "$(basename "$f")" in
                  .config) cp -f "$f" "$OUT/our.config" 2>/dev/null || true ;;
                  *)       cp -f "$f" "$OUT/$(basename "$f")" 2>/dev/null || true ;;
                esac
              done
          ls -la "$OUT"

      - name: Upload probe outputs
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: cybert-phase2a-${{ inputs.flavor }}-${{ inputs.level }}
          # Primary: the flattened copy. Fallbacks: raw logs on the runner, so a
          # broken copy step can never cost us a run's evidence again.
          path: |
            .github/output/
            /mnt/build/probe-all.log
            /mnt/build/kleaf-ws/*.log
            /mnt/build/derive/*
          if-no-files-found: warn
          retention-days: 14

      - name: Summary
        if: always()
        run: |
          {
            echo "## cybert phase2a probe: ${{ inputs.flavor }}"
            echo ""
            echo "- level: \`${{ inputs.level }}\`"
            echo "- probe exit (outcome): `${{ steps.probe.outcome }}`"
            echo "- logs: artifact \`cybert-phase2a-${{ inputs.flavor }}-${{ inputs.level }}\`"
            echo "- revision: \`$(tr -d '[:space:]' < "$GITHUB_WORKSPACE/.github/scripts/PROBE_REVISION" 2>/dev/null || echo missing)\`"
            echo ""
            echo "This is a probe; do not flash any output."
            df -h /mnt/build || true
          } >> "$GITHUB_STEP_SUMMARY"
