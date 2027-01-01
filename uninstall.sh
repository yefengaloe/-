#!/system/bin/sh
MODDIR=\${0%/*}
[ -x "$MODDIR/tune_ctl.sh" ] && /system/bin/sh "$MODDIR/tune_ctl.sh" all 0 >/dev/null 2>&1
exit 0
