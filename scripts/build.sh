#!/usr/bin/env bash
# EMC-4 Pure Stock builder for POCO F7 (onyx).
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
KERNEL_NAME="${KERNEL_NAME:--EMC-4}"
CLEAN_BASELINE="${CLEAN_BASELINE:-true}"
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
  # Lexical order.
  mapfile -t patches < <(printf '%s\n' "${patches[@]}" | LC_ALL=C sort)
  for patch in "${patches[@]}"; do
    log "applying ${patch#"${ROOT}"/}"
    patch -p1 --forward --directory "${KERNEL_DIR}" < "${patch}"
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

build_kernel() {
  local stamp
  stamp="${KBUILD_BUILD_TIMESTAMP:-$(date -u '+%Y-%m-%d %H:%M:%S UTC')}"
  export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-yansyah69}"
  export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-emc-4}"
  export KBUILD_BUILD_TIMESTAMP="${stamp}"
  export CCACHE_DISABLE="${CCACHE_DISABLE:-1}"

  make -C "${KERNEL_DIR}" -j"${JOBS}" \
    ARCH=arm64 LLVM=1 LLVM_IAS=1 \
    LOCALVERSION="${KERNEL_NAME}" \
    Image modules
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

package_zip() {
  local image="${KERNEL_DIR}/arch/arm64/boot/Image"
  local release date zipname
  [[ -f "${image}" ]] || die "kernel Image was not produced"
  release="$(make -s -C "${KERNEL_DIR}" ARCH=arm64 LOCALVERSION="${KERNEL_NAME}" kernelrelease)"
  date="$(date -u +%Y%m%d)"
  zipname="EMC-4-stock-${release}-${date}.zip"

  rm -rf "${AK_DIR}"
  fetch_git_sha "${ANYKERNEL_URL}" "${ANYKERNEL_SHA}" "${AK_DIR}"
  cp -f "${ROOT}/anykernel/anykernel.sh" "${AK_DIR}/anykernel.sh"
  cp -f "${image}" "${AK_DIR}/Image"
  rm -rf "${AK_DIR}/.git"

  mkdir -p "${DIST}"
  rm -f "${DIST}"/EMC-4-stock-*.zip "${DIST}"/EMC-4-stock-*.zip.sha256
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

  fetch_clang
  apply_patches
  configure_kernel
  limit_thinlto_jobs
  build_kernel
  verify_kmi
  package_zip
  log "done"
}

main "$@"
