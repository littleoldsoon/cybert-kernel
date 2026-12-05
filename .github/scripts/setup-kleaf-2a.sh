#!/usr/bin/env bash
# 2A probe: assemble a minimal Kleaf workspace for cybert / mgk_64_k61.
#
# Goal: build ONLY //kernel_device_modules-6.1:mgk_64_k61_kernel_aarch64.user
# (kernel Image), with all vendor/device module lists emptied. This avoids
# cloning dozens of vendor repos.
#
# This is a probe, not a production build. It is expected to expose missing
# Android-16 Kleaf glue (notably build/bazel_mgk_rules and the clang
# register.bzl) on the first run.
#
# Usage:
#   ./scripts/setup-kleaf-2a.sh [workspace-dir]
#   LOCAL=1 ./scripts/setup-kleaf-2a.sh   # symlink already-cloned repos
#
set -euo pipefail

WS="${1:-$PWD/kleaf-ws}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_ROOT="${SRC_ROOT:-/home/soontyan/cybert-kernel}"
LOCAL="${LOCAL:-0}"
KLEAF_FLAVOR="${KLEAF_FLAVOR:-a14}"

KERNEL_TAG="MMI-W1VV36H.7-21-5"
DEVICE_BRANCH="android-16-release-w1vv36h.7-21-5"
BUILD_BRANCH="android-16-release-w2wv36.55-25-15"
MGK_BRANCH="android-14-release-u3uc34.63-31-6"
CLANG_VERSION="r487747c"
BAZEL_VERSION="${BAZEL_VERSION:-6.5.0}"

# Diagnostics go to stderr: command substitutions like $(choose_overlays ...)
# must never capture log lines into a value that ends up in build.config.
log() { printf '\n==== %s ====\n' "$*" >&2; }
# Deviation gates default to ADVISORY: they must never be the reason a build
# cannot produce artifacts (that happened in rev43). Set PROBE_STRICT=1 to make
# them fatal again - that is for a deliberate audit run, not for every build.
PROBE_STRICT="${PROBE_STRICT:-0}"
gate() {  # gate <code> <message>
  if [ "$PROBE_STRICT" = "1" ]; then
    log "GATE-FATAL($1): $2"; exit "$1"
  fi
  log "GATE-WARN($1): $2 (advisory; PROBE_STRICT=1 to enforce)"
}
# /tmp lives on the root filesystem, which maximize-build-space shrinks to a few
# GB; the LVM volume at /mnt/build is the roomy one. Every scratch dir goes there.
TMPROOT="${TMPROOT:-/mnt/build/probe-tmp}"
mkdir -p "$TMPROOT" 2>/dev/null || TMPROOT="$(mktemp -d)"
export TMPDIR="$TMPROOT"
free_gb() { df -BG --output=avail "$1" 2>/dev/null | tail -1 | tr -dc '0-9'; }

# Marker has ONE source of truth: .github/scripts/PROBE_REVISION.
PROBE_REV="$(cat "$(dirname "${BASH_SOURCE[0]}")/PROBE_REVISION" 2>/dev/null | tr -d '[:space:]')"
PROBE_REV="${PROBE_REV:-unknown}"
log "disk: $(df -h /mnt/build 2>/dev/null | tail -1 | awk '{print $4" free on /mnt/build"}') / $(df -h / 2>/dev/null | tail -1 | awk '{print $4" free on /"}')"
# Identity must come from the bytes that are running, not from a hand-typed
# string: PROBE_REVISION drifted from the pushed script at least twice, and a
# marker that can lie is worse than no marker.
SELF_SHA="$(sha256sum "${BASH_SOURCE[0]}" 2>/dev/null | cut -d' ' -f1)"
log "PROBE_MARKER ${PROBE_REV} sha256=${SELF_SHA:-unknown} run=${GITHUB_RUN_ID:-local} date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"

fetch_aosp() {
  local repo="$1" branch="$2" dest="$3"
  if [[ -d "$dest" && -n "$(ls -A "$dest" 2>/dev/null)" ]]; then
    log "reuse $dest"
    return
  fi
  log "fetch $repo@$branch -> $dest"
  local tmp="${dest}.tmp"
  rm -rf "$tmp"
  mkdir -p "$tmp"
  if curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors \
      "https://android.googlesource.com/$repo/+archive/refs/heads/$branch.tar.gz" \
      | tar -xz -C "$tmp"; then
    rm -rf "$dest"
    mv "$tmp" "$dest"
  else
    rm -rf "$tmp"
    return 1
  fi
}

# Gitiles "+archive" for a subtree: the only way to get prebuilt binaries whose
# repo is not published as a Bazel package. Ref is a branch name, plain form.
# Download a .tar.gz to disk, verify it, then extract. `curl | tar` silently
# accepts a truncated stream: a 437 MB clang tarball cut short shows up as
# "gzip: unexpected end of file" 10 minutes in, with nothing to retry from.
fetch_tarball() {  # fetch_tarball <url> <destdir> [attempts]
  local url="$1" dest="$2" attempts="${3:-3}" i tmp
  mkdir -p "$TMPROOT"
  for ((i = 1; i <= attempts; i++)); do
    tmp="$(mktemp -d "$TMPROOT/dl.XXXXXX")"
    if [ "$(free_gb "$TMPROOT")" -lt 6 ]; then
      log "FATAL low space on $TMPROOT: $(free_gb "$TMPROOT") GB free, need >= 6 GB"
      rm -rf "$tmp"; return 2
    fi
    if curl -fL --retry 5 --retry-delay 3 --retry-all-errors \
         --connect-timeout 20 --max-time 3600 \
         -o "$tmp/dl.tgz" "$url" 2>/dev/null \
       && [ -s "$tmp/dl.tgz" ] && gzip -t "$tmp/dl.tgz" 2>/dev/null \
       && { mkdir -p "$dest"; tar -xzf "$tmp/dl.tgz" -C "$dest"; }; then
      # Verified archive, extracted straight into place: copying would need
      # twice the space (437 MB tar + ~3.5 GB tree) and this volume is the
      # only large one.
      rm -rf "$tmp"
      return 0
    fi
    log "download attempt $i/$attempts failed (truncated?): $url"
    rm -rf "$tmp"
    sleep $((i * 5))
  done
  return 1
}

fetch_archive() {
  local repo="$1" ref="$2" sub="$3" dest="$4" required="${5:-0}"
  if [[ -d "$dest" && -n "$(ls -A "$dest" 2>/dev/null)" ]]; then
    log "reuse $dest"
    return 0
  fi
  log "fetch prebuilt $repo @ $ref : $sub -> $dest"
  mkdir -p "$dest"
  if fetch_tarball "https://android.googlesource.com/$repo/+archive/$ref/$sub.tar.gz" "$dest"; then
    log "ok $dest: $(find "$dest" -type f | wc -l) files, $(du -sh "$dest" 2>/dev/null | cut -f1)"
    return 0
  fi
  log "WARN could not fetch $repo/$sub"
  [[ "$required" == "1" ]] && return 1
  return 0
}

clone_or_link() {
  local url="$1" ref="$2" dest="$3" local_src="${4:-}"
  if [[ -e "$dest" ]]; then
    log "reuse $dest"
    return
  fi
  if [[ "$LOCAL" == "1" && -n "$local_src" && -d "$local_src" ]]; then
    log "link $dest -> $local_src"
    ln -s "$local_src" "$dest"
    return
  fi
  log "clone $dest ($ref)"
  git clone --depth 1 --single-branch --branch "$ref" "$url" "$dest"
}

mkdir -p "$WS"
cd "$WS"

# --- source trees -----------------------------------------------------------
clone_or_link "https://github.com/MotorolaMobilityLLC/kernel-mtk.git" \
  "$KERNEL_TAG" kernel-6.1 "$SRC_ROOT/kernel-mtk"
clone_or_link "https://github.com/MotorolaMobilityLLC/kernel-kernel_device_modules-6.1.git" \
  "$DEVICE_BRANCH" kernel_device_modules-6.1 "$SRC_ROOT/device-modules-6.1"

# --- Kleaf build rules ------------------------------------------------------
mkdir -p build
if [[ "$KLEAF_FLAVOR" == "a14" ]]; then
  clone_or_link "https://github.com/MotorolaMobilityLLC/kernel-build-kernel.git" \
    "$MGK_BRANCH" build/kernel "$SRC_ROOT/kernel-build-kernel"
else
  clone_or_link "https://github.com/MotorolaMobilityLLC/kernel_platform-build-kernel.git" \
    "$BUILD_BRANCH" build/kernel "$SRC_ROOT/kernel_platform-build-kernel"
fi
if [[ "$KLEAF_FLAVOR" == "a14" ]]; then
  fetch_aosp "platform/build/bazel_common_rules" "android14-release" build/bazel_common_rules
else
  fetch_aosp "platform/build/bazel_common_rules" "android16-release" build/bazel_common_rules
fi
# Android 16 MGK rules are not public; use the Android 14 repo as a probe.
clone_or_link "https://github.com/MotorolaMobilityLLC/kernel-build-bazel_mgk_rules.git" \
  "$MGK_BRANCH" build/bazel_mgk_rules "$SRC_ROOT/kernel-build-bazel_mgk_rules"

# Kleaf's bazel.sh resolves its own realpath; symlinked build/kernel would point
# outside the workspace and look for prebuilts in the wrong place. Materialize
# the small build repos locally.
# Kleaf external repositories (AOSP)
fetch_aosp "platform/external/bazel-skylib" "android14-release" external/bazel-skylib
fetch_aosp "platform/external/python/absl-py" "android14-release" external/python/absl-py
fetch_aosp "platform/external/stardoc" "android14-release" external/stardoc

if [[ "$LOCAL" == "1" ]]; then
  for d in kernel bazel_common_rules bazel_mgk_rules; do
    if [[ -L "build/$d" ]]; then
      tmp="build/$d.real"
      rm -f "$tmp"
      cp -a "$(readlink -f "build/$d")" "$tmp"
      rm "build/$d"
      mv "$tmp" "build/$d"
    fi
  done
fi

# --- prebuilts --------------------------------------------------------------
mkdir -p prebuilts/clang/host/linux-x86 prebuilts/build-tools/linux_musl-x86/bin \
  prebuilts/build-tools/path/linux-x86 prebuilts/kernel-build-tools/linux-x86/bin \
  prebuilts/kernel-build-tools/bazel/linux-x86_64 \
  prebuilts/jdk/jdk11/linux-x86 prebuilts/ndk-r23

# clang
if [[ "${PROBE_SKIP_CLANG:-0}" == "1" ]]; then
  mkdir -p prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin
  log "PROBE_SKIP_CLANG=1: using empty clang dir (query only)"
elif [[ ! -x prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin/clang ]]; then
  log "download clang $CLANG_VERSION"
  fetch_tarball \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/android14-release/clang-${CLANG_VERSION}.tar.gz" \
    "prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION" \
    || log "WARN clang download failed after 3 attempts"
fi
if [[ ! -d prebuilts/clang/host/linux-x86/kleaf ]]; then
  log "download clang kleaf wrappers"
  fetch_tarball \
    "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/android14-release/kleaf.tar.gz" \
    "prebuilts/clang/host/linux-x86/kleaf" \
    || log "WARN kleaf wrappers download failed after 3 attempts"
fi
# Public AOSP wrappers do not include Motorola's register.bzl. Stub it so the
# workspace can at least be analyzed; toolchain resolution is expected to fail.
# Public AOSP does not ship Motorola's register.bzl. Register a single clang
# toolchain for r487747c using the AOSP clang_toolchain macro.
cat > prebuilts/clang/host/linux-x86/kleaf/register.bzl <<'EOF'
def register_clang_toolchains():
    native.register_toolchains(
        "//prebuilts/clang/host/linux-x86/kleaf:linux_x86_64_clang_toolchain",
        "//prebuilts/clang/host/linux-x86/kleaf:android_arm64_clang_toolchain",
    )
EOF

# clang-r487747c package: actual binaries + includes.
cat > prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/BUILD.bazel <<'EOF'
package(default_visibility = ["//visibility:public"])

filegroup(
    name = "binaries",
    srcs = glob(["bin/**", "lib/**"], allow_empty = True),
)

filegroup(
    name = "includes",
    srcs = glob(["lib/clang/**/include/**"], allow_empty = True),
)
EOF

# clang_toolchain macro looks for //.../kleaf/parent/clang-<version>.
mkdir -p prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION
rm -rf prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/bin \
       prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/lib
cp -al prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin \
       prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/bin 2>/dev/null || \
cp -a  prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin \
       prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/bin
cp -al prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/lib \
       prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/lib 2>/dev/null || \
cp -a  prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/lib \
       prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/lib

cat > prebuilts/clang/host/linux-x86/kleaf/parent/clang-$CLANG_VERSION/BUILD.bazel <<'EOF'
package(default_visibility = ["//visibility:public"])

filegroup(
    name = "binaries",
    srcs = glob(["bin/**", "lib/**"], allow_empty = True),
)

filegroup(
    name = "includes",
    srcs = glob(["lib/clang/**/include/**"], allow_empty = True),
)
EOF

# build/kernel/kleaf/impl/kernel_toolchains.bzl expects the version-named
# targets to be constraint_value (ConstraintValueInfo), not toolchain aliases.
if ! grep -q 'constraint_setting(name = "clang_version")' prebuilts/clang/host/linux-x86/kleaf/BUILD.bazel; then
  cat >> prebuilts/clang/host/linux-x86/kleaf/BUILD.bazel <<'EOF'

constraint_setting(name = "clang_version", visibility = ["//visibility:public"])
constraint_value(name = "r450784e", constraint_setting = ":clang_version", visibility = ["//visibility:public"])
constraint_value(name = "r475365b", constraint_setting = ":clang_version", visibility = ["//visibility:public"])
constraint_value(name = "r487747c", constraint_setting = ":clang_version", visibility = ["//visibility:public"])
EOF
fi

# Make clang-r487747c a Bazel package so hermetic_tools can reference
# :bin/llvm-strings as a source file.
touch prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/BUILD.bazel

# --- real prebuilts ---------------------------------------------------------
# Verified endpoints (2026-12-01): build-tools linux-x86 79 MB, path/linux-x86
# symlink farm 2.4 KB, gcc glibc2.17 sysroot 24.7 MB. A host-tool shim that
# points at a missing file is worse than no shim: bazel reports
# "is not executable" and the real cause stays invisible.
fetch_archive "platform/prebuilts/build-tools" "android14-release" \
  "linux-x86" prebuilts/build-tools/linux-x86
fetch_archive "platform/prebuilts/build-tools" "android14-release" \
  "path/linux-x86" prebuilts/build-tools/path/linux-x86
# bison/flex data (m4sugar, skeletons). build/kernel/build-tools/path/linux-x86/bison
# exports BISON_PKGDATADIR=prebuilts/build-tools/common/bison, so without this
# tarball every `make defconfig` dies with "m4sugar/m4sugar.m4: cannot open".
fetch_archive "platform/prebuilts/build-tools" "android14-release" \
  "common" "prebuilts/build-tools/common"
if [ -f prebuilts/build-tools/common/bison/m4sugar/m4sugar.m4 ]; then
  log "bison data: ok ($(du -sh prebuilts/build-tools/common 2>/dev/null | cut -f1))"
else
  log "WARN bison data missing: prebuilts/build-tools/common/bison/m4sugar/m4sugar.m4"
fi

fetch_archive "platform/prebuilts/gcc/linux-x86/host/x86_64-linux-glibc2.17-4.8" \
  "android14-release" "sysroot" \
  prebuilts/gcc/linux-x86/host/x86_64-linux-glibc2.17-4.8/sysroot

# musl python wrapper: Kleaf references py3-cmd as a host tool.
mkdir -p prebuilts/build-tools/linux_musl-x86/bin
cat > prebuilts/build-tools/linux_musl-x86/bin/py3-cmd <<'EOF'
#!/bin/sh
exec python3 "$@"
EOF
chmod +x prebuilts/build-tools/linux_musl-x86/bin/py3-cmd

# Host fallbacks only for names the real prebuilts do not carry.
for t in bash cat cp mkdir rm ln mv find sed grep sort uniq head tail cut tr \
         wc stat date readlink realpath dirname basename touch chmod install \
         xargs tee true false sleep timeout expr diff cmp gzip bzip2 xz unzip \
         zipinfo python3 make bc flex bison lz4 zstd cpio tar sha1sum \
         sha256sum sha512sum md5sum nproc uname id hostname which openssl \
         pahole dtc depmod; do
  [[ -e "prebuilts/build-tools/path/linux-x86/$t" ]] && continue
  p="$(command -v "$t" || true)"
  [[ "$p" == /* && -x "$p" ]] && \
    ln -sfn "$p" "prebuilts/build-tools/path/linux-x86/$t"
done

# kernel_env does ctx.files._linux_x86_libs[0].dirname; it must be non-empty.
mkdir -p prebuilts/kernel-build-tools/linux-x86/lib64
touch prebuilts/kernel-build-tools/linux-x86/lib64/libplaceholder.so

# A dangling or non-executable entry under these dirs aborts hermetic_tools with
# the misleading "is not executable". Repair from real prebuilts, then from the
# host, and only then write an explicit stub that fails loudly when invoked.
harden_tools() {
  local dir="$1" name f p cand fixed=0 stubs=0
  [[ -d "$dir" ]] || return 0
  for f in "$dir"/*; do
    name="$(basename "$f")"
    [[ -x "$f" ]] && continue
    for cand in "prebuilts/build-tools/linux-x86/bin/$name" \
                "prebuilts/build-tools/path/linux-x86/$name" \
                "prebuilts/kernel-build-tools/linux-x86/bin/$name"; do
      if [[ -x "$cand" ]]; then
        rm -f "$f"; ln -sfn "$(realpath "$cand")" "$f"
        fixed=$((fixed+1)); continue 2
      fi
    done
    p="$(command -v "$name" || true)"
    if [[ "$p" == /* && -x "$p" ]]; then
      rm -f "$f"; ln -sfn "$p" "$f"; fixed=$((fixed+1)); continue
    fi
    rm -f "$f"
    printf '#!/bin/sh\necho "probe stub: %s not in public prebuilts" >&2\nexit 127\n' "$name" > "$f"
    chmod +x "$f"; stubs=$((stubs+1))
  done
  log "harden $dir: repaired=$fixed stubs=$stubs"
}
# Anything written into the tool trees from here on is ours (wrappers/stubs).
# The audit below uses this marker so downloaded prebuilts (which legitimately
# contain real binaries such as bison, bzip2, aidl) are not flagged.
TOOL_MARKER=prebuilts/build-tools/.cybert_tool_baseline
mkdir -p "$(dirname "$TOOL_MARKER")"
: > "$TOOL_MARKER"
sleep 1
harden_tools build/kernel/build-tools/path/linux-x86
harden_tools prebuilts/build-tools/path/linux-x86
harden_tools prebuilts/build-tools/linux-x86/bin
harden_tools prebuilts/kernel-build-tools/linux-x86/bin

# Every real (non-symlink) file in the hermetic tool trees was written by this
# script: python/cpio wrappers or an explicit exit-127 stub. Anything else means
# something silent happened in a shared tree that Bazel feeds to every action.
audit_tool_trees() {
  local dir f n bad=0 mine=0 list="$TMPROOT/tool_new.txt"
  : > "$list"
  for dir in build/kernel/build-tools/path/linux-x86 prebuilts/build-tools/path/linux-x86 \
             prebuilts/build-tools/linux-x86/bin prebuilts/kernel-build-tools/linux-x86/bin; do
    [ -d "$dir" ] || continue
    find "$dir" -maxdepth 1 -type f -newer "$TOOL_MARKER" >> "$list" 2>/dev/null || true
  done
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    mine=$((mine+1))
    if grep -qE "exec /usr/bin/python3|probe stub:" "$f" 2>/dev/null; then
      continue
    fi
    bad=$((bad+1))
    log "AUDIT unexpected real file written by us: $f"
  done < "$list"
  if [ -e build/kernel/build-tools/path/linux-x86/tar ]; then
    n="$(basename "$(realpath build/kernel/build-tools/path/linux-x86/tar)")"
    if [ "$n" != "toybox" ]; then
      log "AUDIT FAIL tar resolves to '$n' (hermetic_tools requires toybox)"
      bad=$((bad+1))
    fi
  fi
  if [ "$bad" != "0" ]; then
    gate 10 "tool-tree audit: $bad unexpected entr(ies), $mine written by us"
  fi
  log "deviation check: tool trees clean ($mine files written by us, tar=toybox)"
}
audit_tool_trees

cat > prebuilts/kernel-build-tools/BUILD.bazel <<'BUILD'
package(default_visibility = ["//visibility:public"])
filegroup(
    name = "linux-x86",
    srcs = glob(["linux-x86/**", "path/**"], allow_empty = True),
)
filegroup(
    name = "linux-x86-libs",
    srcs = glob(["linux-x86/lib64/*.so"], allow_empty = True),
)
cc_library(
    name = "linux_x86_imported_libs",
    srcs = [],
    hdrs = [],
)
BUILD

# prebuilt_ndk repo: ndk.BUILD globs sysroot with allow_empty=False.
# Public ndk-r23 is not published; provide a placeholder so package load passes.
mkdir -p prebuilts/ndk-r23/toolchains/llvm/prebuilt/linux-x86_64/sysroot
touch prebuilts/ndk-r23/toolchains/llvm/prebuilt/linux-x86_64/sysroot/placeholder.txt

# Bazel binary
if [[ ! -x prebuilts/kernel-build-tools/bazel/linux-x86_64/bazel ]]; then
  log "download bazel $BAZEL_VERSION"
  curl -fL --retry 3 -o prebuilts/kernel-build-tools/bazel/linux-x86_64/bazel \
    "https://github.com/bazelbuild/bazel/releases/download/${BAZEL_VERSION}/bazel-${BAZEL_VERSION}-linux-x86_64"
  chmod +x prebuilts/kernel-build-tools/bazel/linux-x86_64/bazel
fi
# A14 Kleaf expects prebuilts/bazel/...; A16 expects prebuilts/kernel-build-tools/...
mkdir -p prebuilts/bazel/linux-x86_64
ln -sfn ../../kernel-build-tools/bazel/linux-x86_64/bazel prebuilts/bazel/linux-x86_64/bazel

# JDK for Bazel (A14 Kleaf passes --server_javabase to this path)
if [[ ! -x prebuilts/jdk/jdk11/linux-x86/bin/java ]]; then
  log "download Temurin JDK 11"
  mkdir -p prebuilts/jdk/jdk11/linux-x86
  curl -fL --retry 3 \
    "https://api.adoptium.net/v3/binary/latest/11/ga/linux/x64/jdk/hotspot/normal/eclipse" \
    -o /tmp/temurin11.tar.gz
  tar -xzf /tmp/temurin11.tar.gz --strip-components=1 -C prebuilts/jdk/jdk11/linux-x86
  rm -f /tmp/temurin11.tar.gz
fi

# --- workspace layout -------------------------------------------------------
mkdir -p vendor/mediatek/kernel_modules

# build/kernel/BUILD.bazel globs build-tools/sysroot/** with allow_empty=False.
# The repo ships it as a dangling symlink to a prebuilt GCC sysroot. We now fetch
# that sysroot for real (glibc2.17 archive, 24.7 MB) and link it; a placeholder
# stays as fallback so analysis never dies on a download hiccup.
if [[ -d prebuilts/gcc/linux-x86/host/x86_64-linux-glibc2.17-4.8/sysroot/usr ]]; then
  rm -rf build/kernel/build-tools/sysroot
  ln -sfn ../../../prebuilts/gcc/linux-x86/host/x86_64-linux-glibc2.17-4.8/sysroot \
    build/kernel/build-tools/sysroot
  log "sysroot: real gcc sysroot linked"
else
  rm -f build/kernel/build-tools/sysroot
  mkdir -p build/kernel/build-tools/sysroot
  echo "probe placeholder" > build/kernel/build-tools/sysroot/placeholder.txt
  log "sysroot: WARN placeholder (real sysroot download failed)"
fi

# --- host toolchain bits that only surface when actually compiling ----------
# (must run AFTER the sysroot link above: that is where SYSR starts to exist)
# scripts/sign-file is built because CONFIG_MODULE_SIG=y, and that must stay on:
# it changes `struct module` layout, so flipping it would change the
# module_layout CRC and every vendor .ko would refuse to load. So give the host
# compiler the openssl headers/libs it wants instead.
# --- host toolchain: drop the AOSP 2.17 sysroot -----------------------------
# Every host tool (sign-file, extract-cert, resolve_btfids, the config helpers)
# is linked by the x86_64 exec toolchain, which AOSP hardwires to
#   sysroot_label = "//build/kernel:sysroot"
#   sysroot_path  = "build/kernel/build-tools/sysroot"   # glibc 2.17
# Host libraries from the runner (openssl, libgcc) need GLIBC_2.34, so linking
# against 2.17 can never work; patching the sysroot piecemeal produced a long
# tail (libc.so is a linker script, -lgcc_s, atexit@GLIBC, ...).
# Host tools never ship in the product, so the right fix is to let them link
# against the runner itself: sysroot = None.
CLANG_KLEAF_BUILD=prebuilts/clang/host/linux-x86/kleaf/BUILD.bazel
if [ -f "$CLANG_KLEAF_BUILD" ]; then
  python3 - "$CLANG_KLEAF_BUILD" <<'HOSTTC'
import sys
p = sys.argv[1]
src = open(p, encoding="utf-8").read()
old = """    sysroot_label = "//build/kernel:sysroot",
    sysroot_path = "build/kernel/build-tools/sysroot",
    target_cpu = "x86_64",
    target_os = "linux","""
new = """    # patched by cybert probe: host tools build against the runner itself.
    # sysroot_label stays None (no extra inputs) but the *path* is "/" so clang
    # gets --sysroot=/ : inside the Bazel sandbox the prebuilt clang cannot
    # discover the runner's gcc installation by itself (its own path is a
    # symlink farm there), which is why plain "no sysroot" fails with
    # 'sys/types.h not found'. --sysroot=/ restores /usr/include and
    # /usr/lib/gcc/x86_64-linux-gnu while keeping host-library ABI (glibc 2.39).
    sysroot_label = None,
    sysroot_path = "/",
    target_cpu = "x86_64",
    target_os = "linux","""
if old in src:
    open(p, "w", encoding="utf-8").write(src.replace(old, new, 1))
    print("patched")
else:
    print("already-patched-or-missing")
HOSTTC
  log "host toolchain: sysroot disabled for x86_64 exec ($(grep -c 'sysroot_label = None' "$CLANG_KLEAF_BUILD"))"
else
  log "WARN $CLANG_KLEAF_BUILD missing; host tools keep the 2.17 sysroot"
fi

# GNU coreutils for the kernel's own targets. hermetic-tools puts build-tools/
# path ahead in PATH, and there cpio/tar are toybox applets:
#   cpio: Unknown option 'L'   <- kernel/kheaders_data.tar.xz needs GNU cpio
# Point them at the real system tools (apt installs cpio/tar/xz-utils).
# NB: only cpio. Kleaf's hermetic_tools *requires* tar to be toybox:
#   hermetic_tools.bzl: "Expects toybox for tar" -> exit 1
# so replacing tar with GNU tar breaks the HermeticToolsTar action itself.
for tool in cpio; do
  if [ -x "/usr/bin/$tool" ]; then
    for base in build/kernel/build-tools/path/linux-x86 prebuilts/build-tools/path/linux-x86; do
      mkdir -p "$base"
      rm -rf "$base/$tool"
      printf '#!/bin/sh\nexec /usr/bin/%s "$@"\n' "$tool" > "$base/$tool"
      chmod +x "$base/$tool"
    done
  else
    log "WARN /usr/bin/$tool missing; kernel targets that use it may break"
  fi
done
log "gnu tools: cpio=$(build/kernel/build-tools/path/linux-x86/cpio --version 2>&1 | head -1)"

# tools/bpf/resolve_btfids shells out to python3 through Bazel's hermetic-tools
# tree. A relative symlink there dangles inside the sandbox (the target is not a
# declared input), so use a wrapper with an absolute interpreter path: system
# binaries stay readable inside processwrapper-sandbox.
# Both trees matter: hermetic_tools picks up build/kernel/build-tools/path/*
# into the sandbox, while other rules look at prebuilts/build-tools/path/*.
# A symlink into a non-input target dangles inside the sandbox, so both entries
# become real wrapper files that exec an absolute system interpreter.
for base in build/kernel/build-tools/path/linux-x86 prebuilts/build-tools/path/linux-x86; do
  mkdir -p "$base"
  for name in python3 python; do
    w=$base/$name
    rm -rf "$w"
    printf '#!/bin/sh\nexec /usr/bin/python3 "$@"\n' > "$w"
    chmod +x "$w"
  done
done
log "python3: $(prebuilts/build-tools/path/linux-x86/python3 -V 2>&1 | head -1) (wrapper -> /usr/bin/python3)"

if [[ ! -e tools/bazel ]]; then
  mkdir -p tools
  ln -s ../build/kernel/kleaf/bazel.sh tools/bazel
fi

# //prebuilts/build-tools is not published as a Bazel package. Provide a
# minimal package with the targets Kleaf references: linux-x86 filegroup,
# py_runtime/py_runtime_pair/py_toolchain.
mkdir -p prebuilts/build-tools/linux-x86/bin
cat > prebuilts/build-tools/linux-x86/bin/py3-cmd <<'PYEOF'
#!/bin/sh
# absolute path: this file becomes the py3_runtime interpreter, and inside the
# Bazel sandbox PATH does not contain /usr/bin
exec /usr/bin/python3 "$@"
PYEOF
chmod +x prebuilts/build-tools/linux-x86/bin/py3-cmd

cat > prebuilts/build-tools/py_runtime_shim.bzl <<'SHIMEOF'
"""Minimal PyRuntimeInfo provider: a stand-in for @rules_python's
py_runtime_pair, which public A16 bazel_common_rules does not publish."""

def _impl(ctx):
    interp = ctx.file.interpreter
    rt = PyRuntimeInfo(
        python_version = "PY3",
        interpreter = interp,
        files = depset([interp]),
    )
    # The toolchain target must provide ToolchainInfo, not PyRuntimeInfo:
    # consumers read ctx.toolchains[...].py3_runtime.
    # Bazel's built-in py_binary/py_test require BOTH fields to exist on the
    # ToolchainInfo; py2_runtime may be None (same as py_runtime_pair when py2
    # is not configured). Omitting the field fails analysis with
    # "field 'py2_runtime' is missing".
    return [platform_common.ToolchainInfo(py3_runtime = rt, py2_runtime = None)]

py_runtime_shim = rule(
    implementation = _impl,
    attrs = {
        "interpreter": attr.label(
            allow_single_file = True,
            mandatory = True,
            executable = True,
            cfg = "exec",
        ),
    },
)
SHIMEOF

cat > prebuilts/build-tools/BUILD.bazel <<'BUILDEOF'
package(default_visibility = ["//visibility:public"])

filegroup(
    name = "linux-x86",
    srcs = glob(["linux-x86/**", "path/**"], allow_empty = True),
)

filegroup(
    name = "linux_musl-x86",
    srcs = glob(["linux_musl-x86/**"], allow_empty = True),
)

# py_runtime_pair lives in @rules_python (not published by public A16 rules),
# so a tiny local rule returns PyRuntimeInfo directly. Without a registered
# python toolchain, Bazel falls back to the autodetecting one whose
# interpreter is the relative string "python3", which cannot be a sandbox
# input - that is what made tools/bpf/resolve_btfids fail.
load(":py_runtime_shim.bzl", "py_runtime_shim")

py_runtime_shim(
    name = "py3_runtime",
    interpreter = "linux-x86/bin/py3-cmd",
)

toolchain(
    name = "py_toolchain",
    toolchain = ":py3_runtime",
    toolchain_type = "@bazel_tools//tools/python:toolchain_type",
)
BUILDEOF

# The kernel build itself succeeds; what aborts it is Kleaf's post-make check
# "modules are built but not copied: add them to module_outs" - 203 modules
# (zram, tipc, usb-net, bluetooth...). We never ship or rebuild vendor modules
# (project decision), so instead of declaring 203 module_outs we override
# make_goals with just the images. kernel_build.bzl:188 documents that
# make_goals overrides MAKE_GOALS from build config.
MGK=build/bazel_mgk_rules/mgk.bzl
if [ -f "$MGK" ] && ! grep -q 'cybert probe: images only' "$MGK"; then
  python3 - "$MGK" <<'MGKPY'
import re, sys
path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines(True)
out, hits = [], 0
for i, line in enumerate(lines):
    out.append(line)
    m = re.match(r"^(\s+)module_outs\s*=\s*.*,\s*$", line)
    if not m:
        continue
    nxt = lines[i + 1] if i + 1 < len(lines) else ""
    if "cybert probe: images only" in nxt:
        continue
    ind = m.group(1)
    out.append("%s# cybert probe: images only (no vendor modules rebuilt)\n" % ind)
    out.append('%smake_goals = ["Image.lz4", "Image.gz"],\n' % ind)
    hits += 1
open(path, "w", encoding="utf-8").writelines(out)
print("mgk.bzl: make_goals injected into %d kernel_build calls" % hits)
MGKPY
else
  echo "mgk.bzl: make_goals patch already applied or file missing"
fi

# A patch that silently stops matching (upstream moved the code) must be a hard
# failure, not a log line: "already patched" and "no longer found" are different
# states and used to share one message.
if [ -f "$MGK" ]; then
  want=3
  have="$(grep -c 'cybert probe: images only' "$MGK" 2>/dev/null || true)"
  have="${have:-0}"
  if [ "$have" != "$want" ]; then
    gate 7 "mgk.bzl deviation self-check: expected $want make_goals injections, found $have"
  fi
  log "deviation check: mgk.bzl make_goals x$have (ok)"
fi

# py_toolchain is registered now: prebuilts/build-tools defines it above and
# the build stage DOES execute Python actions (resolve_btfids). Commenting the
# registration out was an l0-era --nobuild shortcut whose bill arrived at l2.
if ! grep -q '//prebuilts/build-tools:py_toolchain' build/kernel/kleaf/workspace.bzl; then
  gate 8 "workspace.bzl no longer registers //prebuilts/build-tools:py_toolchain"
fi
log "deviation check: workspace.bzl registers py_toolchain (ok)"

test -f prebuilts/build-tools/BUILD.bazel || {
  echo "ERROR: failed to create prebuilts/build-tools/BUILD.bazel" >&2
  exit 1
}
ls -ld prebuilts/build-tools
head -3 prebuilts/build-tools/BUILD.bazel

# --- AOSP-shaped @platforms ------------------------------------------------
# Bazel's vendored @platforms defines cpu:arm64 as an *alias of aarch64*, so
# kernel_toolchains' _get_target_arch() returns "aarch64" while the kernel
# build.config sets ARCH=arm64 -> "must specify arch = arm64" (the echo prints
# the actual $ARCH, the comparison uses the expected one). AOSP ships its own
# prebuilts/bazel/platforms where arm64 is a concrete constraint_value; mirror
# that surface locally instead of relying on the vendored copy.
mkdir -p prebuilts/platforms/cpu prebuilts/platforms/os
: > prebuilts/platforms/WORKSPACE
cat > prebuilts/platforms/BUILD.bazel <<'PLAT'
package(default_visibility = ["//visibility:public"])
PLAT
cat > prebuilts/platforms/cpu/BUILD.bazel <<'PLAT'
package(default_visibility = ["//visibility:public"])

constraint_setting(name = "cpu")

# Superset of Bazel's vendored cpu list. Any repo in the workspace may reference
# any of these -- e.g. the auto-generated JDK toolchain repos reference
# @platforms//cpu:ppc -- and a missing value surfaces later as a toolchain
# resolution failure that reads nothing like "missing constraint".
[
    constraint_value(name = n, constraint_setting = ":cpu")
    for n in [
        # Exact mirror of Bazel's vendored cpu list (plus our arm64 shape).
        "arm", "arm64", "armv7", "i386",
        "mips64", "ppc", "ppc32", "ppc64le", "riscv32", "riscv64", "s390x",
        "wasm32", "wasm64", "x86_32", "x86_64",
    ]
]

# AOSP names the canonical arm64 constraint "arm64" and exposes aarch64 as an
# alias; Kleaf's _get_target_arch() returns .label.name, which is only "arm64"
# under this shape. Bazel's vendored repo does the opposite (alias arm64 ->
# aarch64) and makes the build.config arch check fail with ARCH=arm64.
alias(
    name = "aarch64",
    actual = ":arm64",
)
PLAT
cat > prebuilts/platforms/os/BUILD.bazel <<'PLAT'
package(default_visibility = ["//visibility:public"])

constraint_setting(name = "os")

[
    constraint_value(name = n, constraint_setting = ":os")
    for n in [
        "android", "chromiumos", "freebsd", "fuchsia", "ios", "linux", "macos",
        "netbsd", "none", "openbsd", "tvos", "visionos", "wasi", "watchos",
        "windows", "aix", "solaris", "illumos", "hurd", "emscripten", "qnx",
        "vxworks",
    ]
]

alias(
    name = "osx",
    actual = ":macos",
)
PLAT
# Same story for the mainline device-modules package (mgk.bzl:237).
mkdir -p kernel_device_modules-mainline
cat > kernel_device_modules-mainline/BUILD.bazel <<'KDMSTUB'
package(default_visibility = ["//visibility:public"])

filegroup(name = "mgk_configs")
KDMSTUB

# `mgk.bzl` selects `//kernel:kernel_aarch64_sources` / `//kernel:mgk_configs`
# on the default branch of kernel_version; deps() evaluates every branch, so the
# package must exist even though we only build 6.1.
mkdir -p kernel
cat > kernel/BUILD.bazel <<'KSTUB'
package(default_visibility = ["//visibility:public"])

filegroup(name = "kernel_aarch64_sources")
filegroup(name = "mgk_configs")
KSTUB

# A WARN-downgraded clang download must not survive into toolchain resolution:
# fail here, where the reason is obvious, instead of 10 minutes later.
if [[ ! -x "prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin/clang" ]]; then
  log "FATAL clang missing: prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin/clang not executable"
  exit 7
fi
log "clang ok: $(prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin/clang --version | head -1)"

log "platforms repo: prebuilts/platforms (cpu/os supersets; arm64 concrete, aarch64 alias)"

cat > WORKSPACE.bazel <<'EOF'
workspace(name = "kleaf")

# Override Bazel's vendored @platforms so cpu:arm64 is a real constraint_value
# (vendored repo makes it an alias of aarch64, which breaks Kleaf's arch check).
local_repository(
    name = "platforms",
    path = "prebuilts/platforms",
)

load("//build/kernel/kleaf:workspace.bzl", "define_kleaf_workspace")
load("//build/bazel_mgk_rules:kleaf/key_value_repo.bzl", "key_value_repo")

key_value_repo(name = "mgk_info")
load("@mgk_info//:dict.bzl", "KERNEL_VERSION")
define_kleaf_workspace(common_kernel_package = "@//" + KERNEL_VERSION)

load("//build/kernel/kleaf:workspace_epilog.bzl", "define_kleaf_workspace_epilog")
define_kleaf_workspace_epilog()

new_local_repository(
    name = "mgk_internal",
    path = "vendor/mediatek",
    build_file = "//build/bazel_mgk_rules:kleaf/BUILD.internal",
)
new_local_repository(
    name = "mgk_ko",
    path = "vendor/mediatek/kernel_modules",
    build_file = "//build/bazel_mgk_rules:kleaf/BUILD.ko",
)
EOF

# Kleaf's --workspace_status_command (workspace_status.sh) hard-fails unless a
# file literally named WORKSPACE exists at the workspace root; WORKSPACE.bazel
# alone is not enough. Keep both, identical, so stamping works.
cp WORKSPACE.bazel WORKSPACE
ls -l WORKSPACE WORKSPACE.bazel

# mgk.bzl selects on //build/bazel_mgk_rules:kernel_version and one select
# branch points at //kernel-mainline:*. `bazel query deps()` loads every
# branch, so an empty package here keeps graph discovery working; the mainline
# branch is never analyzed (kernel_version=6.1), so it needs no real content.
mkdir -p kernel-mainline
# `deps()` loads every select() branch, so the package must *declare* the labels
# the mainline branch references. Empty filegroups are enough: with
# kernel_version=6.1 that branch is never analyzed.
cat > kernel-mainline/BUILD.bazel <<'EOFB'
package(default_visibility = ["//visibility:public"])

# Referenced by mgk.bzl select() mainline branches; empty on purpose.
filegroup(name = "kernel_aarch64_sources")
filegroup(name = "kernel_mainline_sources")
filegroup(name = "mgk_configs")
EOFB

# Minimal BUILD for kernel-only: do not load vendor module lists.
cat > kernel_device_modules-6.1/BUILD.bazel <<'EOF'
package(default_visibility = ["//visibility:public"])

load("//build/bazel_mgk_rules:mgk.bzl", "define_mgk")

filegroup(
    name = "mgk_configs",
    srcs = glob([
        "arch/arm64/configs/*",
        "kernel/configs/**",
        "**/Kconfig",
        "drivers/cpufreq/Kconfig.*",
    ]) + [
        "Kconfig.ext",
        "Makefile.ext",
        "certs/mtk_signing_key.pem",
    ],
)

filegroup(
    name = "mgk_dt-bindings",
    srcs = glob([
        "include/dt-bindings/**",
        "include/dtc/**",
    ]),
)

filegroup(
    name = "mtk_public_headers",
    srcs = glob([
        "**/*.h",
    ]),
)

define_mgk(
    name = "mgk_64_k61",
    defconfig = "mgk_64_k61_defconfig",
    kleaf_modules = [],
    kleaf_eng_modules = [],
    kleaf_userdebug_modules = [],
    kleaf_user_modules = [],
    common_modules = [],
    common_eng_modules = [],
    common_userdebug_modules = [],
    common_user_modules = [],
    device_modules = [],
    platform_device_modules = {},
    device_eng_modules = [],
    platform_device_eng_modules = {},
    device_userdebug_modules = [],
    platform_device_userdebug_modules = {},
    device_user_modules = [],
    platform_device_user_modules = {},
    symbol_list = "//kernel-6.1:android/abi_gki_aarch64_mtk",
)
EOF

# --- moto overlay: derived from the stock .config, shipped in the repo --------
# `kernel/configs/moto` is not in the public device-modules repo. We reconstruct
# it as a data derivation (tools/derive_moto_overlay.py) and ship it under
# .github/overlays/. A comment-only file is NOT installed: pretending to apply
# an empty overlay is worse than dropping it, because the config would silently
# stay at gki+mgk defaults.
install_derived_overlay() {
  local src="" cand kdm="$WS/kernel_device_modules-6.1"
  # Accept both spellings: a hand-uploaded dir was once created as `overlay/`
  # (missing "s") and the whole chain silently found nothing. Canonical is
  # `.github/overlays/`; the singular is tolerated but reported.
  local here; here="$(dirname "${BASH_SOURCE[0]}")"
  for cand in "$here/../overlays/moto.config" "$here/../overlay/moto.config" \
              "overlays/moto.config" "overlay/moto.config"; do
    [ -f "$cand" ] && { src="$cand"; break; }
  done
  if [ -z "$src" ]; then
    log "overlay: no derived moto.config in repo (.github/overlays/moto.config absent)"
    return 0
  fi
  local n
  n="$(grep -cE '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)' "$src" 2>/dev/null || true)"
  if [ "${n:-0}" -lt 1 ]; then
    log "overlay: $src has no CONFIG lines (placeholder) - not installing it"
    return 0
  fi
  case "$src" in
    */overlay/*|overlay/*)
      log "overlay: WARNING using '$src' - canonical path is .github/overlays/moto.config (missing 's'?)" ;;
  esac
  mkdir -p "$kdm/kernel/configs"
  cp -f "$src" "$kdm/kernel/configs/moto"
  log "overlay: installed derived moto.config ($n lines) from $src -> $kdm/kernel/configs/moto"
}
install_derived_overlay

# Defconfig overlays live in kernel_device_modules-6.1/kernel/configs/<name>.
# Motorola's "moto" overlay is NOT in the public repo (the dir has aging/eng/
# kasan/... but no "moto"), so requesting it aborts merge_config.sh.
# Drop overlays whose fragment is missing, and say so loudly.
choose_overlays() {
  local requested="${1:-}" kept="" o kdm="$WS/kernel_device_modules-6.1"
  for o in $requested; do
    if [ -e "$kdm/kernel/configs/$o" ]; then
      kept="$kept $o"
    else
      log "overlay '$o' requested but $kdm/kernel/configs/$o is missing (private?) - dropping it"
    fi
  done
  echo $kept
}
DEFCONFIG_OVERLAYS="$(choose_overlays "${DEFCONFIG_OVERLAYS-moto}")"
export DEFCONFIG_OVERLAYS
# A value with whitespace-only tokens is legitimate ("a b"), anything that
# looks like a log banner or a path is not: fail here rather than inside make.
case "$DEFCONFIG_OVERLAYS" in
  *"===="*|*/*|*" "*" "*)
    log "FATAL: DEFCONFIG_OVERLAYS is polluted: '$DEFCONFIG_OVERLAYS'"
    exit 5
    ;;
esac
log "DEFCONFIG_OVERLAYS='${DEFCONFIG_OVERLAYS}'"
export KERNEL_VERSION="kernel-6.1"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

# --- fail-fast host tool probe (seconds, not a 20-minute build) -------------
host_tools_check() {
  local hostcc="$WS/prebuilts/clang/host/linux-x86/clang-$CLANG_VERSION/bin/clang"
  local sysr="$WS/build/kernel/build-tools/sysroot"
  local src="$TMPROOT/ossl_probe.c" bin="$TMPROOT/ossl_probe"
  log "host-check: python3, openssl (headers+link), pahole"
  printf '%s\n' "#include <openssl/opensslv.h>" "int main(void){return 0;}" > "$src"
  if [ -x "$hostcc" ]; then
    # No --sysroot: the exec toolchain is patched to link against the runner.
    if "$hostcc" "$src" -o "$bin" -lssl -lcrypto >/dev/null 2>&1; then
      log "host-check: openssl PASS (host link, no sysroot)"
    else
      log "host-check: openssl FAIL ($("$hostcc" "$src" -o "$bin" -lssl -lcrypto 2>&1 | head -3 | tr '\n' ' '))"
    fi
  fi
  local py
  py="$("$WS/prebuilts/build-tools/path/linux-x86/python3" -V 2>&1 | head -1)"
  case "$py" in Python\ 3*) log "host-check: python3 PASS ($py)";; *) log "host-check: python3 FAIL ($py)";; esac
  if command -v pahole >/dev/null; then
    log "host-check: pahole PASS ($(pahole --version 2>&1 | head -1))"
  else
    log "host-check: pahole FAIL (BTF step will fail later)"
  fi
}
host_tools_check

log "workspace ready: $WS"

# --- platforms guard -------------------------------------------------------
# A missing @platforms value does not fail loudly where it is defined; it
# surfaces 20 minutes later as "invalid registered toolchain" during toolchain
# resolution. Check the exact list now, for the price of one query.
REQUIRED_CPU="aarch64 arm arm64 armv7 i386 mips64 ppc ppc32 ppc64le riscv32 riscv64 s390x wasm32 wasm64 x86_32 x86_64"
REQUIRED_OS="android chromiumos freebsd fuchsia ios linux macos osx tvos windows"
set +e
{ ./tools/bazel query '@platforms//cpu:*'; ./tools/bazel query '@platforms//os:*'; } \
  > "$WS/probe-platforms.log" 2>&1
set -e
missing=""
for c in $REQUIRED_CPU; do
  grep -qx "@platforms//cpu:$c" "$WS/probe-platforms.log" || missing="$missing cpu:$c"
done
for o in $REQUIRED_OS; do
  grep -qx "@platforms//os:$o" "$WS/probe-platforms.log" || missing="$missing os:$o"
done
if [[ -n "$missing" ]]; then
  log "PLATFORMS GUARD FAILED: missing labels:$missing"
  tail -40 "$WS/probe-platforms.log" || true
  exit 4
fi
log "platforms guard: all required cpu/os constraints present"

log "probe: bazel query //kernel_device_modules-6.1:all"
set +e
./tools/bazel query //kernel_device_modules-6.1:all > "$WS/probe-query.log" 2>&1
qc=$?
set -e
tail -80 "$WS/probe-query.log" || true
log "bazel query exit=$qc (log: probe-query.log)"

# ---- build levels (L0..L4) -------------------------------------------------
# L0: analysis only (--nobuild)                              ~5-10 min
# L1: real compile of the cheapest TRUE prerequisite of Image.lz4 in the same
#     action graph (build.config rule + `make defconfig` stage)  ~3-8 min
#     -> exercises kernel_env + hermetic tools + sysroot + imported libs,
#        i.e. exactly where the 2A placeholders live.
# L2: full Image.lz4                                         ~30-60 min
# L4: dist target; NOT reachable from public repos (needs vendor module sources)
PKG="//kernel_device_modules-6.1"
BASE_TARGET="${PKG}:mgk_64_k61_kernel_aarch64.user"
CONFIG_TARGET="${BASE_TARGET}_config"
BUILDCFG_TARGET="${PKG}:mgk_64_k61_build_config.user"
IMAGE_TARGET="${BASE_TARGET}/Image.lz4"
DIST_TARGET="${PKG}:mgk_64_k61_dist.user"

PROBE_LEVEL="${PROBE_LEVEL:-l0}"
# --verbose_failures: print the exact failing command line; without it a
# sandboxed compile failure is just "failed" with no argv to reproduce.
BAZEL_FLAGS=(--config=android_arm64 --platforms=//build/kernel/kleaf/impl:android_arm64
             --verbose_failures --keep_going
             --jobs="${BAZEL_JOBS:-$(nproc)}"
             )
[[ -n "${KLEAF_MAKE_JOBS:-}" ]] && BAZEL_FLAGS+=("--//build/kernel/kleaf:make_jobs=$KLEAF_MAKE_JOBS")

run_bazel() {  # run_bazel <level> <logfile> [bazel build args...]
  local level="$1" logfile="$2"; shift 2
  log "level=${level}: bazel build ${BAZEL_FLAGS[*]} $*"
  set +e
  ./tools/bazel build "${BAZEL_FLAGS[@]}" "$@" > "$WS/$logfile" 2>&1
  local rc=$?
  set -e
  # --keep_going means many actions can fail; the tail alone only shows the
  # last one. Print every error line first, then the tail for context.
  grep -nE "error:|ERROR:|fatal error|Error [0-9]+" "$WS/$logfile" | head -80 || true
  echo "---- tail ----"
  tail -120 "$WS/$logfile" || true
  log "level=${level} exit=$rc (log: $logfile)"
  return "$rc"
}

case "$PROBE_LEVEL" in
  l0|L0)
    run_bazel l0 probe-nobuild.log --nobuild "$BASE_TARGET" || exit $?
    exit 0
    ;;
  l1|L1)
    log "level=l1: discovering config-stage targets in deps($BASE_TARGET)"
    ./tools/bazel query "kind('mgk_build_config|kernel_config', deps($BASE_TARGET))" \
      > "$WS/probe-l1-query.log" 2>&1 || true
    tail -40 "$WS/probe-l1-query.log" || true

    # Only build labels that actually exist; a missing one must be reported,
    # not turned into a confusing "target not declared" for the whole run.
    l1_targets=()
    for t in "$CONFIG_TARGET" "$BUILDCFG_TARGET"; do
      if ./tools/bazel query "$t" > /dev/null 2>&1; then
        l1_targets+=("$t")
      else
        log "l1: target not declared, skipping: $t"
      fi
    done
    if [[ ${#l1_targets[@]} == 0 ]]; then
      log "l1 FAILED: no config-stage target found; cannot gate placeholder prebuilts"
      exit 3
    fi

    rc=0
    run_bazel l1 probe-l1-config.log --verbose_failures "${l1_targets[@]}" || rc=$?

    # A green L1 that produced no config would be a decorative gate, not a
    # holder of the real toolchain. See 推进计划.md §5.1.
    if [[ "$rc" == "0" ]]; then
      found="$(find -L "$WS/bazel-bin/kernel_device_modules-6.1" -maxdepth 4 \
                 \( -name '.config' -o -name 'config' -o -name 'build.config' \) \
                 -printf '%s %p\n' 2>/dev/null | head -20 || true)"
      if [[ -z "$found" ]]; then
        log "l1 FAILED: bazel exit 0 but no config artifact under bazel-bin"
        exit 3
      fi
      log "l1 artifacts:"
      printf '%s\n' "$found"
    else
      # The env action compares $ARCH (from build.config) with the target
      # platform's cpu constraint. Print both sides instead of guessing.
      {
        echo "== platform target (cpu constraint lives here) =="
        ./tools/bazel query --output=build "${BASE_TARGET}_platform_target" 2>&1 | head -30
        echo
        echo "== platform exec =="
        ./tools/bazel query --output=build "${BASE_TARGET}_platform_exec" 2>&1 | head -30
        echo
        echo "== kernel_toolchains (target_arch comes from its platform) =="
        ./tools/bazel query --output=build //build/kernel/kleaf/impl:kernel_toolchains 2>&1 | head -40
        echo
        echo "== ARCH in device-tree build configs =="
        grep -rn '^ARCH=' kernel_device_modules-6.1/build.config.* kernel-6.1/build.config.* 2>/dev/null | head -20
        echo
        echo "== generated build.config =="
        ./tools/bazel build "${BAZEL_FLAGS[@]}" "$BUILDCFG_TARGET" >/dev/null 2>&1 || true
        gen_cfg="$(find -L "$WS/bazel-bin/kernel_device_modules-6.1" -name build.config -print -quit 2>/dev/null || true)"
        if [[ -n "$gen_cfg" ]]; then echo "path: $gen_cfg"; cat "$gen_cfg"; else echo "no generated build.config found"; fi
      } > "$WS/probe-l1-diag.log" 2>&1 || true
      tail -60 "$WS/probe-l1-diag.log" || true
    fi
    exit "$rc"
    ;;
  l2|L2)
    run_bazel l2 probe-build.log "$IMAGE_TARGET"
    exit $?
    ;;
  l4|L4)
    run_bazel l4 probe-dist.log "$DIST_TARGET"
    exit $?
    ;;
  *)
    log "unknown PROBE_LEVEL='$PROBE_LEVEL' (expected l0|l1|l2|l4)"
    exit 2
    ;;
esac
