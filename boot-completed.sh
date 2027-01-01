#!/system/bin/sh
MODDIR=\${0%/*}
SS=$(pidof -s system_server)
sleep 5
am force-stop com.xiaomi.joyose 2>/dev/null
/system/bin/sh "$MODDIR/tune_ctl.sh" init >/dev/null 2>&1
/system/bin/sh "$MODDIR/rec_fix.sh" auto "$SS" </dev/null >/dev/null 2>&1 &
exit 0
