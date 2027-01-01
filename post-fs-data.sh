#!/system/bin/sh
MODDIR=\${0%/*}
/system/bin/sh "$MODDIR/tune_ctl.sh" init >/dev/null 2>&1
SRC_DRIVER=$MODDIR/turnip/vulkan.adreno.so
DST_DRIVER=/vendor/lib64/hw/vulkan.adreno.so
[ -f "$SRC_DRIVER" ] || exit 0
[ -e "$DST_DRIVER" ] || exit 0
mount_root(){ awk -v dst="$DST_DRIVER" '$5 == dst { root = $4 } END { print root }' /proc/self/mountinfo 2>/dev/null; }
n=0
while [ "$n" -lt 3 ]; do
 ROOT=$(mount_root); [ -n "$ROOT" ] || break
 SRC_ID=$(stat -c '%d:%i' "$SRC_DRIVER" 2>/dev/null); DST_ID=$(stat -c '%d:%i' "$DST_DRIVER" 2>/dev/null)
 [ -n "$SRC_ID" ] && [ "$SRC_ID" = "$DST_ID" ] && exit 0
 case "$ROOT" in */k60_vulkan/turnip/vulkan.adreno.so*) umount -l "$DST_DRIVER" 2>/dev/null || exit 0;; *) exit 0;; esac
 n=$((n+1))
done
[ -z "$(mount_root)" ] || exit 0
chcon u:object_r:same_process_hal_file:s0 "$SRC_DRIVER" 2>/dev/null
mount --bind "$SRC_DRIVER" "$DST_DRIVER" 2>/dev/null
exit 0
