### AnyKernel3 script for ZenitsuHD Pure Stock on POCO F7 (onyx)
## Written for this repository. Kernel Image replacement only.

### AnyKernel setup
properties() { '
kernel.string=ZenitsuHD Pure Stock for POCO F7 (onyx)
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=onyx
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
# boot files attributes
boot_attributes() {
set_perm_recursive 0 0 755 644 $RAMDISK/*;
set_perm_recursive 0 0 750 750 $RAMDISK/init* $RAMDISK/sbin;
} # end attributes

# GKI boot partition, slot A/B. split_boot/flash_boot keep the existing ramdisk.
BLOCK=boot;
# auto: use the slot suffix when it can be found, otherwise fall back to the
# unsuffixed boot symlink (OrangeFox points it at the active slot) instead of
# aborting with "Unable to determine active slot".
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

# OrangeFox/recovery: AnyKernel3's setup_env() may replace getprop with a
# reader of build.prop/default.prop. Those files do not contain ro.boot.*,
# and on onyx the slot is in bootconfig, not /proc/cmdline. In Android
# (root manager) setup_env() is skipped, so getprop still reports the slot.
# Recover the slot from the real getprop binary, bootconfig, cmdline, or the
# by-name/boot symlink so recovery flashing targets the active slot.
zenitsu_slot_suffix() {
  local val="" real="" p;
  val=$(command getprop ro.boot.slot_suffix 2>/dev/null);
  if [ -z "$val" ]; then
    val=$(command getprop ro.boot.slot 2>/dev/null);
    case "$val" in
      a|b) val=_$val;;
      _a|_b) ;;
      *) val="";;
    esac;
  fi;
  case "$val" in
    _a|_b) echo "$val"; return 0;;
  esac;
  if [ -r /proc/bootconfig ]; then
    val=$(grep -E '^androidboot\.slot_suffix[[:space:]]*=' /proc/bootconfig 2>/dev/null | tail -n1 | sed 's/.*=[[:space:]]*//; s/"//g; s/[[:space:]]//g');
    case "$val" in
      a|b) val=_$val;;
    esac;
    case "$val" in
      _a|_b) echo "$val"; return 0;;
    esac;
    val=$(grep -E '^androidboot\.slot[[:space:]]*=' /proc/bootconfig 2>/dev/null | tail -n1 | sed 's/.*=[[:space:]]*//; s/"//g; s/[[:space:]]//g');
    case "$val" in
      a|b) echo "_$val"; return 0;;
      _a|_b) echo "$val"; return 0;;
    esac;
  fi;
  val=$(grep -o 'androidboot\.slot_suffix=[^ ]*' /proc/cmdline 2>/dev/null | tail -n1 | cut -d= -f2);
  case "$val" in
    _a|_b) echo "$val"; return 0;;
  esac;
  val=$(grep -o 'androidboot\.slot=[^ ]*' /proc/cmdline 2>/dev/null | tail -n1 | cut -d= -f2);
  case "$val" in
    a|b) echo "_$val"; return 0;;
  esac;
  for p in /dev/block/bootdevice/by-name/boot /dev/block/by-name/boot; do
    [ -e "$p" ] || continue;
    real=$(readlink -f "$p" 2>/dev/null || readlink "$p" 2>/dev/null);
    case "$real" in
      *boot_a) echo "_a"; return 0;;
      *boot_b) echo "_b"; return 0;;
    esac;
  done;
  return 1;
}

getprop() {
  local val="";
  if [ "$#" -eq 0 ]; then
    command getprop 2>/dev/null;
    return 0;
  fi;
  val=$(command getprop "$1" 2>/dev/null);
  if [ -z "$val" ]; then
    case "$1" in
      ro.boot.slot_suffix) val=$(zenitsu_slot_suffix);;
      ro.boot.slot) val=$(zenitsu_slot_suffix); val=${val#_};;
    esac;
  fi;
  printf '%s\n' "$val";
}

# Import AnyKernel3 helpers. Do not remove.
. tools/ak3-core.sh;

ui_print " " "ZenitsuHD Pure Stock: replacing kernel Image on boot only";

split_boot;
flash_boot;
## end boot install
