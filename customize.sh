#!/system/bin/sh
DEVICE=$(getprop ro.product.device)
VENDOR_DEVICE=$(getprop ro.product.vendor.device)
if [ "$DEVICE" != mondrian ] && [ "$VENDOR_DEVICE" != mondrian ]; then
 abort "! 本模块仅适用于红米 K60 (mondrian)"
fi
set_perm "$MODPATH/turnip/vulkan.adreno.so" 0 0 0644 u:object_r:same_process_hal_file:s0
set_perm "$MODPATH/rec_fix.sh" 0 0 0755
set_perm "$MODPATH/tune_ctl.sh" 0 0 0755
set_perm "$MODPATH/bus_vm_tune.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/boot-completed.sh" 0 0 0755
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/warm.dex" 0 0 0644
