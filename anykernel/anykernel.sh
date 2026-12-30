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
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

# Import AnyKernel3 helpers. Do not remove.
. tools/ak3-core.sh;

ui_print " " "ZenitsuHD Pure Stock: replacing kernel Image on boot only";

split_boot;
flash_boot;
## end boot install
