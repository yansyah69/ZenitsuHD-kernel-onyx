# EMC-4 Pure Stock — POCO F7 (`onyx`)

Builder kernel dari nol untuk POCO F7 / Redmi Turbo 4 Pro (`onyx`, SM8735).
Repo ini tidak memakai fork, skrip builder pihak ketiga, atau patch orang lain.

This repository builds a baseline GKI kernel from official upstream sources only.
Stage 1 is pure stock: `gki_defconfig` stays intact, and `patches/` is empty.

## Target

- Device: POCO F7 (`onyx`), Snapdragon SM8735
- ROM: ColorOS 17 port and HyperOS 4, Android 15/16/17 GKI `android15-6.6`
- Partition: `boot` (A/B). The flasher replaces only the kernel `Image`.
- Variant: vanilla, no root hooks, no tuning scripts

## Upstream pins

See `sources.lock`.

- Kernel: official AOSP `kernel/common`, branch `android15-6.6`
- Compiler: official AOSP prebuilt Clang `r510928`
- Packager: official `osm0sis/AnyKernel3`, plus our own `anykernel/anykernel.sh`

## KMI policy

The build keeps the stock GKI configuration and checks the result against the
kernel tree's own `android/abi_gki_aarch64.stg`.

Every symbol recorded in that STG file must be present in `Module.symvers`
with the same CRC, including `module_layout`. A missing symbol or a CRC
mismatch fails the build. The check does not rewrite the symbol list.

Thin LTO is the default because Full LTO can exhaust GitHub Actions memory.
`gki_defconfig` on this revision does not enable LTO by itself, so the
builder sets `CONFIG_LTO_CLANG_THIN=y` when `LTO=thin`, and
`CONFIG_LTO_CLANG_FULL=y` only when `LTO=full`.

## Roadmap

1. Stage 1 — pure stock baseline (this tree). No files in `patches/`.
2. Later — drop one original `*.patch` into `patches/` at a time, build with
   `clean_baseline=false`, and keep the change only if the phone stays stable
   and does not bootloop.
3. `clean_baseline=false` applies `patches/*.patch` with `git apply` and merges
   `configs/emc4_custom.fragment`. The first custom patch is Re:Kernel
   (`CONFIG_REKERNEL=y`, `CONFIG_REKERNEL_NETWORK` left disabled).
   `clean_baseline=true` stays pure stock and skips both.

Do not add third-party builder scripts here.

## Build

GitHub Actions: run **Build EMC-4 Pure Stock** (`workflow_dispatch`).

Locally, from the repository root:

```bash
LTO=thin KERNEL_NAME=-EMC-4 CLEAN_BASELINE=true scripts/build.sh
```

Output:
- `clean_baseline=true`: `out/dist/EMC-4-stock-<kernelrelease>-<UTC date>.zip`
- `clean_baseline=false`: `out/dist/EMC-4-<kernelrelease>-<UTC date>.zip`

The zip uses official AnyKernel3 `arm64-tools` busybox and a universal
`setup_bb` fallback so it can be flashed from recovery or from root managers
(Magisk, KernelSU / KSU-Next / SukiSU, BakaSU, APatch, and others).

## Flash

Back up the current `boot.img` in OrangeFox first.
Flash the AnyKernel3 zip, then reboot and test more than one restart.
