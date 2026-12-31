#!/usr/bin/env bash
# ZenitsuHD Pure Stock builder for POCO F7 (onyx).
# Written from scratch for this repository. No third-party builder code.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCK="${ROOT}/sources.lock"
WORK="${ROOT}/out/work"
DIST="${ROOT}/out/dist"
KERNEL_DIR="${WORK}/kernel"
CLANG_DIR="${WORK}/clang"
AK_DIR="${WORK}/anykernel"
LOG_DIR="${ROOT}/out/logs"

LTO="${LTO:-thin}"
KERNEL_NAME="${KERNEL_NAME:--ZenitsuHD}"
CLEAN_BASELINE="${CLEAN_BASELINE:-true}"
STEALTH_UNAME="${STEALTH_UNAME:-true}"
STOCK_SUBLEVEL="${STOCK_SUBLEVEL:-118}"
STOCK_LOCALVERSION="${STOCK_LOCALVERSION:--android15-8-g0908354dac1b-ab16143355-4k}"
STOCK_BUILD_USER="${STOCK_BUILD_USER:-kleaf}"
STOCK_BUILD_HOST="${STOCK_BUILD_HOST:-build-host}"
STOCK_BUILD_VERSION="${STOCK_BUILD_VERSION:-1}"
STOCK_BUILD_TIMESTAMP="${STOCK_BUILD_TIMESTAMP:-Thu Aug 20 09:40:32 UTC 2026}"
# Real identity timestamp for /proc/version. Captured before stealth overrides
# KBUILD_BUILD_TIMESTAMP with the stock Global value.
REAL_BUILD_TIMESTAMP="${ZENITSUHD_BUILD_TIMESTAMP:-${KBUILD_BUILD_TIMESTAMP:-$(LC_ALL=C date)}}"
REAL_BUILD_VERSION="${KBUILD_BUILD_VERSION:-1}"
REAL_KERNEL_VERSION=""
JOBS="${JOBS:-$(nproc)}"

log() { printf '[emc4] %s\n' "$*"; }
die() { printf '[emc4] ERROR: %s\n' "$*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

load_lock() {
  [[ -f "${LOCK}" ]] || die "sources.lock not found"
  # shellcheck disable=SC1090
  source "${LOCK}"
  [[ "${KERNEL_URL:-}" && "${KERNEL_SHA:-}" ]] || die "kernel pin missing in sources.lock"
  [[ "${CLANG_URL:-}" && "${CLANG_REVISION:-}" ]] || die "clang pin missing in sources.lock"
  [[ "${ANYKERNEL_URL:-}" && "${ANYKERNEL_SHA:-}" ]] || die "anykernel pin missing in sources.lock"
  [[ "${KERNEL_SHA}" =~ ^[0-9a-f]{40}$ ]] || die "KERNEL_SHA is not a full commit"
  [[ "${ANYKERNEL_SHA}" =~ ^[0-9a-f]{40}$ ]] || die "ANYKERNEL_SHA is not a full commit"
}

fetch_git_sha() {
  local url="$1" sha="$2" dest="$3"
  rm -rf "${dest}"
  mkdir -p "${dest}"
  git -C "${dest}" init -q
  git -C "${dest}" remote add origin "${url}"
  git -C "${dest}" fetch --depth 1 origin "${sha}"
  git -C "${dest}" checkout --detach FETCH_HEAD
  local got
  got="$(git -C "${dest}" rev-parse HEAD)"
  [[ "${got}" == "${sha}" ]] || die "checked out ${got}, expected ${sha} from ${url}"
  log "fetched ${url} @ ${got}"
}

fetch_clang() {
  local archive="${WORK}/clang-r510928.tar.gz"
  mkdir -p "${WORK}" "${CLANG_DIR}"
  log "downloading AOSP Clang ${CLANG_REVISION}"
  curl -fL --retry 3 --retry-delay 2 -o "${archive}" "${CLANG_URL}"
  # Gitiles +archive regenerates tar mtimes per request, so verify the extracted toolchain below.
  rm -rf "${CLANG_DIR}"
  mkdir -p "${CLANG_DIR}"
  tar -xzf "${archive}" -C "${CLANG_DIR}"
  [[ -x "${CLANG_DIR}/bin/clang" ]] || die "clang binary missing after extract"
  export PATH="${CLANG_DIR}/bin:${PATH}"
  export LD_LIBRARY_PATH="${CLANG_DIR}/lib/x86_64-unknown-linux-gnu${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
  clang --version | grep -F "${CLANG_REVISION}" >/dev/null \
    || die "downloaded compiler is not ${CLANG_REVISION}"
  clang --version | head -n 1
}

apply_patches() {
  local patchdir="${ROOT}/patches"
  local patch
  if [[ "${CLEAN_BASELINE}" == "true" ]]; then
    log "clean baseline: patches/ is not applied"
    return 0
  fi
  if [[ ! -d "${patchdir}" ]]; then
    log "no patches/ directory"
    return 0
  fi
  shopt -s nullglob
  local patches=( "${patchdir}"/*.patch )
  shopt -u nullglob
  if [[ "${#patches[@]}" -eq 0 ]]; then
    log "patches/ has no *.patch files"
    return 0
  fi
  # Lexical order. git apply rejects fuzz and offset mismatches.
  mapfile -t patches < <(printf '%s\n' "${patches[@]}" | LC_ALL=C sort)
  for patch in "${patches[@]}"; do
    log "checking ${patch#"${ROOT}"/}"
    git -C "${KERNEL_DIR}" apply --check "${patch}" \
      || die "patch does not apply cleanly: ${patch#"${ROOT}"/}"
    log "applying ${patch#"${ROOT}"/}"
    git -C "${KERNEL_DIR}" apply "${patch}" \
      || die "failed to apply ${patch#"${ROOT}"/}"
  done
}

configure_kernel() {
  local fragment="${ROOT}/configs/emc4_baseline.fragment"
  make -C "${KERNEL_DIR}" ARCH=arm64 LLVM=1 LLVM_IAS=1 gki_defconfig

  # Stage 1 fragment is comments only. Apply it only if it sets a symbol.
  if [[ -f "${fragment}" ]] && grep -Eq '^[[:space:]]*CONFIG_' "${fragment}"; then
    log "merging configs/emc4_baseline.fragment"
    "${KERNEL_DIR}/scripts/kconfig/merge_config.sh" -m -O "${KERNEL_DIR}" \
      "${KERNEL_DIR}/.config" "${fragment}"
  else
    log "baseline fragment has no CONFIG_* lines; gki_defconfig stays stock"
  fi

  # Custom fragment is skipped on the pure stock baseline.
  if [[ "${CLEAN_BASELINE}" == "false" ]]; then
    local custom="${ROOT}/configs/emc4_custom.fragment"
    if [[ -f "${custom}" ]] && grep -Eq '^[[:space:]]*CONFIG_' "${custom}"; then
      log "merging configs/emc4_custom.fragment"
      "${KERNEL_DIR}/scripts/kconfig/merge_config.sh" -m -O "${KERNEL_DIR}" \
        "${KERNEL_DIR}/.config" "${custom}"
    else
      log "custom fragment missing or has no CONFIG_* lines"
    fi
  else
    log "clean baseline: configs/emc4_custom.fragment is not applied"
  fi

  case "${LTO}" in
    thin)
      "${KERNEL_DIR}/scripts/config" --file "${KERNEL_DIR}/.config" \
        --disable LTO_CLANG_FULL \
        --enable LTO_CLANG_THIN
      ;;
    full)
      "${KERNEL_DIR}/scripts/config" --file "${KERNEL_DIR}/.config" \
        --disable LTO_CLANG_THIN \
        --enable LTO_CLANG_FULL
      ;;
    *)
      die "LTO must be thin or full, got: ${LTO}"
      ;;
  esac

  make -C "${KERNEL_DIR}" ARCH=arm64 LLVM=1 LLVM_IAS=1 olddefconfig

  if [[ "${LTO}" == "thin" ]]; then
    grep -q '^CONFIG_LTO_CLANG_THIN=y$' "${KERNEL_DIR}/.config" \
      || die "Thin LTO was requested but CONFIG_LTO_CLANG_THIN is not enabled"
    if grep -q '^CONFIG_LTO_CLANG_FULL=y$' "${KERNEL_DIR}/.config"; then
      die "Thin LTO was requested but CONFIG_LTO_CLANG_FULL is still enabled"
    fi
  else
    grep -q '^CONFIG_LTO_CLANG_FULL=y$' "${KERNEL_DIR}/.config" \
      || die "Full LTO was requested but CONFIG_LTO_CLANG_FULL is not enabled"
  fi
  grep -q '^CONFIG_MODVERSIONS=y$' "${KERNEL_DIR}/.config" \
    || die "CONFIG_MODVERSIONS is required for the GKI KMI check"
  if [[ "${CLEAN_BASELINE}" == "false" ]]; then
    grep -q '^CONFIG_REKERNEL=y$' "${KERNEL_DIR}/.config" \
      || die "CLEAN_BASELINE=false requires CONFIG_REKERNEL=y"
    if grep -q '^CONFIG_REKERNEL_NETWORK=y$' "${KERNEL_DIR}/.config"; then
      die "CONFIG_REKERNEL_NETWORK must stay disabled"
    fi
    for sym in CONFIG_KCOMPRESSD=y CONFIG_NTSYNC=y CONFIG_TCP_CONG_BBR3=y CONFIG_DEFAULT_BBR3=y CONFIG_ZRAM_DEF_COMP_LZ4=y CONFIG_ZENITSUHD_SYSFS=y CONFIG_ZENITSUHD_PROC_VERSION=y CONFIG_LRU_GEN_ENABLED=y CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y CONFIG_MQ_IOSCHED_ADIOS=y CONFIG_NET_SCH_FQ=y CONFIG_NET_SCH_CAKE=y; do
      grep -q "^${sym}$" "${KERNEL_DIR}/.config" \
        || die "CLEAN_BASELINE=false requires ${sym}"
    done
    if grep -q '^CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y$' "${KERNEL_DIR}/.config"; then
      die "CONFIG_MQ_IOSCHED_DEFAULT_ADIOS must stay disabled (ADIOS available, not default)"
    fi
    log "custom config: Build #5 options (REKERNEL, le9uo, KCOMPRESSD, NTSYNC, BBRv3, ZRAM LZ4, ZENITSUHD_SYSFS, ZENITSUHD_PROC_VERSION, MGLRU, THP madvise, ADIOS, FQ, CAKE) verified"
  elif grep -q '^CONFIG_REKERNEL=y$' "${KERNEL_DIR}/.config"; then
    die "clean baseline unexpectedly enabled CONFIG_REKERNEL"
  fi
  log "configured LTO=${LTO}"
}

limit_thinlto_jobs() {
  local marker="EMC-4 CI ThinLTO RAM limit"
  if [[ "${GITHUB_ACTIONS:-}" != "true" || "${LTO}" != "thin" ]]; then
    return 0
  fi
  if grep -Fq "${marker}" "${KERNEL_DIR}/Makefile"; then
    log "ThinLTO linker limit already present"
    return 0
  fi
  printf '\n# %s\noverride KBUILD_LDFLAGS += --thinlto-jobs=1 --threads=1\n' "${marker}" \
    >> "${KERNEL_DIR}/Makefile"
  # Keep the release string free of a -dirty suffix caused only by this CI flag.
  git -C "${KERNEL_DIR}" update-index --skip-worktree Makefile || true
  log "appended CI ThinLTO linker limit to kernel Makefile"
}

apply_stealth_uname() {
  if [[ "${CLEAN_BASELINE}" == "true" || "${STEALTH_UNAME}" != "true" ]]; then
    return 0
  fi
  # Match stock Global OS4.0.3.0.XOLMIXM kernel SUBLEVEL (6.6.118) without
  # triggering a -dirty suffix in scripts/setlocalversion.
  sed -i "s/^SUBLEVEL = .*/SUBLEVEL = ${STOCK_SUBLEVEL}/" "${KERNEL_DIR}/Makefile"
  git -C "${KERNEL_DIR}" update-index --skip-worktree Makefile || true
  log "stealth uname: SUBLEVEL=${STOCK_SUBLEVEL}, LOCALVERSION=${STOCK_LOCALVERSION}, ${STOCK_BUILD_USER}@${STOCK_BUILD_HOST} #${STOCK_BUILD_VERSION} ${STOCK_BUILD_TIMESTAMP}"
}

effective_localversion() {
  if [[ "${CLEAN_BASELINE}" == "false" && "${STEALTH_UNAME}" == "true" ]]; then
    printf '%s' "${STOCK_LOCALVERSION}"
  else
    printf '%s' "${KERNEL_NAME}"
  fi
}

zenitsuhd_identity_name() {
  local name="${KERNEL_NAME#-}"
  printf '%s' "${name:-ZenitsuHD}"
}

zenitsuhd_proc_release() {
  local version="${REAL_KERNEL_VERSION:-${KERNEL_VERSION:-6.6.165}}"
  case "${KERNEL_NAME}" in
    -*) printf '%s%s' "${version}" "${KERNEL_NAME}" ;;
    "") printf '%s-ZenitsuHD' "${version}" ;;
    *) printf '%s-%s' "${version}" "${KERNEL_NAME}" ;;
  esac
}

c_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

write_zenitsuhd_proc_version_header() {
  local header release host utsver smp preempt version
  if [[ "${CLEAN_BASELINE}" == "true" ]]; then
    return 0
  fi
  header="${KERNEL_DIR}/include/generated/zenitsuhd_proc_version.h"
  mkdir -p "${KERNEL_DIR}/include/generated"
  release="$(zenitsuhd_proc_release)"
  host="$(zenitsuhd_identity_name)"
  version="${REAL_BUILD_VERSION}"
  smp=""
  preempt=""
  if grep -q '^CONFIG_SMP=y$' "${KERNEL_DIR}/.config"; then
    smp=" SMP"
  fi
  if grep -q '^CONFIG_PREEMPT_RT=y$' "${KERNEL_DIR}/.config"; then
    preempt=" PREEMPT_RT"
  elif grep -q '^CONFIG_PREEMPT_DYNAMIC=y$' "${KERNEL_DIR}/.config"; then
    preempt=" PREEMPT_DYNAMIC"
  elif grep -q '^CONFIG_PREEMPT_BUILD=y$' "${KERNEL_DIR}/.config" || grep -q '^CONFIG_PREEMPT=y$' "${KERNEL_DIR}/.config"; then
    preempt=" PREEMPT"
  fi
  utsver="$(printf '#%s%s%s %s' "${version}" "${smp}" "${preempt}" "${REAL_BUILD_TIMESTAMP}" | cut -b -64)"
  cat > "${header}" << EOF
/* Generated by scripts/build.sh. Do not edit. */
#define ZENITSUHD_PROC_RELEASE "$(c_escape "${release}")"
#define ZENITSUHD_PROC_USER "$(c_escape "${ZENITSUHD_PROC_USER:-yansyah69}")"
#define ZENITSUHD_PROC_HOST "$(c_escape "${host}")"
#define ZENITSUHD_PROC_UTS_VERSION "$(c_escape "${utsver}")"
EOF
  grep -q "ZENITSUHD_PROC_RELEASE \"${release}\"" "${header}" \
    || die "failed to write ${header}"
  log "proc version identity: ${release} (${ZENITSUHD_PROC_USER:-yansyah69}@${host}) ${utsver}"
}

build_kernel() {
  local stamp lv
  lv="$(effective_localversion)"
  if [[ "${CLEAN_BASELINE}" == "false" && "${STEALTH_UNAME}" == "true" ]]; then
    export KBUILD_BUILD_USER="${STOCK_BUILD_USER}"
    export KBUILD_BUILD_HOST="${STOCK_BUILD_HOST}"
    export KBUILD_BUILD_VERSION="${STOCK_BUILD_VERSION}"
    export KBUILD_BUILD_TIMESTAMP="${STOCK_BUILD_TIMESTAMP}"
  else
    stamp="${KBUILD_BUILD_TIMESTAMP:-$(date -u '+%Y-%m-%d %H:%M:%S UTC')}"
    export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-yansyah69}"
    export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-$(zenitsuhd_identity_name)}"
    export KBUILD_BUILD_TIMESTAMP="${stamp}"
  fi
  export CCACHE_DISABLE="${CCACHE_DISABLE:-1}"
  # Rewrite after prepare-sensitive steps so the real /proc/version header is present.
  write_zenitsuhd_proc_version_header

  make -C "${KERNEL_DIR}" -j"${JOBS}" \
    ARCH=arm64 LLVM=1 LLVM_IAS=1 \
    LOCALVERSION="${lv}" \
    Image modules

  local banner
  banner="$(strings -a "${KERNEL_DIR}/arch/arm64/boot/Image" | awk '!found && /^Linux version / { print; found=1 }')"
  log "kernel banner: ${banner}"
  printf '%s\n' "${banner}" > "${LOG_DIR}/kernel-banner.txt"
}

verify_kmi() {
  local stg="${KERNEL_DIR}/android/abi_gki_aarch64.stg"
  local symvers="${KERNEL_DIR}/Module.symvers"
  local report="${LOG_DIR}/kmi-report.txt"
  [[ -f "${stg}" ]] || die "missing ${stg}"
  [[ -f "${symvers}" ]] || die "missing ${symvers}"
  mkdir -p "${LOG_DIR}"

  python3 - "${stg}" "${symvers}" "${report}" << 'PY'
import re
import sys

stg_path, symvers_path, report_path = sys.argv[1:4]
text = open(stg_path, encoding="utf-8", errors="replace").read()
blocks = re.findall(r"elf_symbol \{(.*?)\n\}", text, re.S)
expected = {}
for block in blocks:
    name = re.search(r'name: "([^"]+)"', block)
    crc = re.search(r"crc: (0x[0-9a-fA-F]+)", block)
    defined = re.search(r"is_defined: (true|false)", block)
    if not name or not crc:
        continue
    if defined and defined.group(1) != "true":
        continue
    expected[name.group(1)] = int(crc.group(1), 16)

if not expected:
    raise SystemExit("KMI check failed: no symbols parsed from abi_gki_aarch64.stg")

built = {}
with open(symvers_path, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        parts = line.split()
        if len(parts) < 2:
            continue
        try:
            built[parts[1]] = int(parts[0], 16)
        except ValueError:
            continue

missing = []
mismatch = []
matched = 0
for name, crc in expected.items():
    if name not in built:
        missing.append(name)
    elif built[name] != crc:
        mismatch.append((name, crc, built[name]))
    else:
        matched += 1

lines = [
    f"stg_symbols={len(expected)}",
    f"matched={matched}",
    f"missing={len(missing)}",
    f"mismatched={len(mismatch)}",
]
if "module_layout" in expected:
    got = built.get("module_layout")
    lines.append(
        "module_layout expected=0x%08x built=%s"
        % (expected["module_layout"], "missing" if got is None else "0x%08x" % got)
    )
else:
    lines.append("module_layout expected=absent-from-stg")

for name in missing[:50]:
    lines.append(f"MISSING {name}")
for name, crc, got in mismatch[:50]:
    lines.append(f"MISMATCH {name} expected=0x{crc:08x} built=0x{got:08x}")

report = "\n".join(lines) + "\n"
open(report_path, "w", encoding="utf-8").write(report)
print(report, end="")

if missing or mismatch or matched != len(expected):
    raise SystemExit("KMI check failed")
if "module_layout" not in expected or "module_layout" not in built:
    raise SystemExit("KMI check failed: module_layout missing")
print("KMI check passed")
PY
}

# Overlay official AnyKernel3 arm64 tools and make busybox discovery work
# when the zip is flashed from a root manager or from recovery.
install_anykernel_arm64_tools() {
  local arm64_dir="${WORK}/anykernel-arm64"
  local bin got
  [[ "${ANYKERNEL_ARM64_SHA:-}" =~ ^[0-9a-f]{40}$ ]] \
    || die "ANYKERNEL_ARM64_SHA is not a full commit"
  fetch_git_sha "${ANYKERNEL_URL}" "${ANYKERNEL_ARM64_SHA}" "${arm64_dir}"
  for bin in busybox fec httools_static lptools_static magiskboot magiskpolicy snapshotupdater_static; do
    [[ -f "${arm64_dir}/${bin}" ]] || die "arm64-tools missing ${bin}"
    cp -f "${arm64_dir}/${bin}" "${AK_DIR}/tools/${bin}"
    chmod 755 "${AK_DIR}/tools/${bin}"
  done
  got="$(sha256sum "${AK_DIR}/tools/busybox" | awk '{print $1}')"
  if [[ -n "${ANYKERNEL_ARM64_BUSYBOX_SHA256:-}" && "${got}" != "${ANYKERNEL_ARM64_BUSYBOX_SHA256}" ]]; then
    die "arm64 busybox sha256 ${got} != pinned ${ANYKERNEL_ARM64_BUSYBOX_SHA256}"
  fi
  python3 - "${AK_DIR}/tools/busybox" << 'PY'
import struct
import sys

path = sys.argv[1]
data = open(path, "rb").read(20)
if data[:4] != b"\x7fELF":
    raise SystemExit(f"{path} is not an ELF binary")
ei_class = data[4]
machine = struct.unpack_from("<H", data, 18)[0]
if ei_class != 2 or machine != 183:
    raise SystemExit(
        f"{path} is not a 64-bit AArch64 binary (class={ei_class}, machine={machine})"
    )
print("AnyKernel3 busybox is ELF64 AArch64")
PY
  log "installed AnyKernel3 arm64-tools @ ${ANYKERNEL_ARM64_SHA}"
}

patch_anykernel_busybox() {
  local updater="${AK_DIR}/META-INF/com/google/android/update-binary"
  [[ -f "${updater}" ]] || die "AnyKernel3 update-binary missing"
  python3 - "${updater}" << 'PY'
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()
start = "setup_bb() {\n"
end = "\ndebugging() {"
i = text.find(start)
j = text.find(end, i)
if i < 0 or j < 0:
    raise SystemExit("setup_bb() block not found in AnyKernel3 update-binary")
if text.find(start, i + 1) != -1:
    raise SystemExit("multiple setup_bb() blocks in AnyKernel3 update-binary")

replacement = r'''setup_bb() {
  local arch32 bb cand dir applet;
  for arch32 in x86 arm; do
    if [ -d $AKHOME/tools/$arch32 ]; then
      bb=$AKHOME/tools/$arch32/busybox;
      chmod 755 $bb;
      $bb >/dev/null 2>&1;
      if [ $? == 0 ]; then
        $bb mv -f $AKHOME/tools/$arch32/* $AKHOME/tools;
        break;
      fi;
    fi;
  done;

  # POCO F7 (onyx) is ARM64-only, so the zip bundles the official arm64 busybox.
  # Root managers can still hide that binary (noexec extract dir, missing +x,
  # or a manager-specific cwd). Fall back to the busybox each manager ships,
  # then to recovery paths. If the candidate sits on a noexec mount, copy it
  # to a directory that can execute binaries.
  bb="";
  emc4_try_bb() {
    cand="$1";
    [ -n "$cand" ] && [ -f "$cand" ] || return 1;
    chmod 755 "$cand" 2>/dev/null;
    if "$cand" >/dev/null 2>&1; then
      bb="$cand";
      return 0;
    fi;
    for dir in /dev /dev/tmp /tmp "$AKHOME"; do
      [ -d "$dir" ] || continue;
      mkdir -p "$dir/.emc4bb" 2>/dev/null || continue;
      cp -f "$cand" "$dir/.emc4bb/busybox" 2>/dev/null || continue;
      chmod 755 "$dir/.emc4bb/busybox" 2>/dev/null || continue;
      if "$dir/.emc4bb/busybox" >/dev/null 2>&1; then
        bb="$dir/.emc4bb/busybox";
        return 0;
      fi;
    done;
    return 1;
  };

  emc4_try_bb "$AKHOME/tools/busybox" ||
  emc4_try_bb /data/adb/ksu/bin/busybox ||
  emc4_try_bb /data/adb/ap/bin/busybox ||
  emc4_try_bb /data/adb/magisk/busybox ||
  emc4_try_bb /data/adb/bakasu/bin/busybox ||
  emc4_try_bb /data/adb/bakasu/busybox ||
  emc4_try_bb /data/adb/sukisu/bin/busybox ||
  emc4_try_bb /data/adb/ksunext/bin/busybox;
  if [ -z "$bb" ]; then
    for cand in /data/adb/*/bin/busybox /data/adb/*/busybox; do
      emc4_try_bb "$cand" && break;
    done;
  fi;
  if [ -z "$bb" ]; then
    cand=$(command -v busybox 2>/dev/null);
    emc4_try_bb "$cand" || true;
  fi;
  if [ -z "$bb" ]; then
    emc4_try_bb /sbin/busybox ||
    emc4_try_bb /system/bin/busybox ||
    emc4_try_bb /system/xbin/busybox ||
    emc4_try_bb /debug_ramdisk/busybox ||
    emc4_try_bb /data/adb/magisk/busybox64 ||
    true;
  fi;
  [ -n "$bb" ] || return 1;

  mkdir -p "$AKHOME/bin" 2>/dev/null;
  chmod 755 "$bb" 2>/dev/null;
  chmod -R 755 "$AKHOME/tools" "$AKHOME/bin" 2>/dev/null;
  "$bb" chmod -R 755 "$AKHOME/tools" "$AKHOME/bin" 2>/dev/null;
  "$bb" --install -s "$AKHOME/bin" >/dev/null 2>&1;

  # Some busybox builds omit --install, and a noexec source leaves applets
  # pointing at a binary that cannot run. Rebuild the applet links from the
  # busybox that actually executed, and require a working ash.
  if [ ! -x "$AKHOME/bin/ash" ] || ! "$AKHOME/bin/ash" -c true >/dev/null 2>&1; then
    rm -rf "$AKHOME/bin";
    mkdir -p "$AKHOME/bin";
    for applet in $("$bb" --list 2>/dev/null); do
      ln -sf "$bb" "$AKHOME/bin/$applet";
    done;
    ln -sf "$bb" "$AKHOME/bin/ash";
    ln -sf "$bb" "$AKHOME/bin/sh";
  fi;
  [ -x "$AKHOME/bin/ash" ] || return 1;
  "$AKHOME/bin/ash" -c true >/dev/null 2>&1 || return 1;
  return 0;
}
'''

text = text[:i] + replacement + text[j:]
open(path, "w", encoding="utf-8").write(text)
print("patched AnyKernel3 setup_bb for universal busybox discovery")
PY
  sh -n "${updater}" || die "patched update-binary failed sh -n"
  bash -n "${updater}" || die "patched update-binary failed bash -n"
  grep -q 'emc4_try_bb /data/adb/ksu/bin/busybox' "${updater}" \
    || die "universal busybox fallback was not installed"
  log "patched AnyKernel3 update-binary busybox setup"
}

package_zip() {
  local image="${KERNEL_DIR}/arch/arm64/boot/Image"
  local release date zipname
  [[ -f "${image}" ]] || die "kernel Image was not produced"
  release="$(make -s -C "${KERNEL_DIR}" ARCH=arm64 LOCALVERSION="$(effective_localversion)" kernelrelease)"
  date="$(date -u +%Y%m%d)"
  if [[ "${CLEAN_BASELINE}" == "true" ]]; then
    zipname="ZenitsuHD-stock-${release}-${date}.zip"
  else
    zipname="ZenitsuHD-${release}-${date}.zip"
  fi

  rm -rf "${AK_DIR}"
  fetch_git_sha "${ANYKERNEL_URL}" "${ANYKERNEL_SHA}" "${AK_DIR}"
  cp -f "${ROOT}/anykernel/anykernel.sh" "${AK_DIR}/anykernel.sh"
  cp -f "${image}" "${AK_DIR}/Image"
  rm -rf "${AK_DIR}/.git"
  install_anykernel_arm64_tools
  patch_anykernel_busybox

  mkdir -p "${DIST}"
  rm -f "${DIST}"/ZenitsuHD-stock-*.zip "${DIST}"/ZenitsuHD-stock-*.zip.sha256         "${DIST}"/ZenitsuHD-*.zip "${DIST}"/ZenitsuHD-*.zip.sha256
  (
    cd "${AK_DIR}"
    zip -r9 "${DIST}/${zipname}" . -x '.git/*'
  )
  (
    cd "${DIST}"
    sha256sum "${zipname}" > "${zipname}.sha256"
  )
  printf '%s\n' "${release}" > "${DIST}/kernel.release"
  printf '%s\n' "${zipname}" > "${DIST}/zip.name"
  log "packaged ${DIST}/${zipname}"
  cat "${DIST}/${zipname}.sha256"
}

main() {
  case "${CLEAN_BASELINE}" in
    true|false) ;;
    *) die "CLEAN_BASELINE must be true or false" ;;
  esac
  need_cmd git
  need_cmd curl
  need_cmd tar
  need_cmd make
  need_cmd python3
  need_cmd zip
  need_cmd sha256sum
  need_cmd patch

  load_lock
  mkdir -p "${WORK}" "${DIST}" "${LOG_DIR}"

  fetch_git_sha "${KERNEL_URL}" "${KERNEL_SHA}" "${KERNEL_DIR}"
  local version
  version="$(awk '/^VERSION =/ {v=$3} /^PATCHLEVEL =/ {p=$3} /^SUBLEVEL =/ {s=$3} END {print v "." p "." s}' "${KERNEL_DIR}/Makefile")"
  log "kernel source version ${version}"
  if [[ -n "${KERNEL_VERSION:-}" && "${version}" != "${KERNEL_VERSION}" ]]; then
    die "Makefile version ${version} != locked ${KERNEL_VERSION}"
  fi
  REAL_KERNEL_VERSION="${version}"

  fetch_clang
  apply_patches
  configure_kernel
  limit_thinlto_jobs
  apply_stealth_uname
  write_zenitsuhd_proc_version_header
  build_kernel
  verify_kmi
  package_zip
  log "done"
}

main "$@"
