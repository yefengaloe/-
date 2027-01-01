#!/system/bin/sh
MODDIR=\${0%/*}
# Finite boot-time retry only; no resident service or periodic monitoring.
sleep 15
TRY=0
while [ "$TRY" -lt 12 ]; do
 /system/bin/sh "$MODDIR/tune_ctl.sh" init >/dev/null 2>&1
 [ "$?" = 0 ] && break
 TRY=$((TRY+1)); [ "$TRY" -lt 12 ] && sleep 5
done
exit 0
