#!/system/bin/sh
MODDIR=${0%/*}
DRV=/vendor/lib64/hw/vulkan.adreno.so
TURNIP=$MODDIR/turnip/vulkan.adreno.so
DEX=$MODDIR/warm.dex
SVC=vendor.qti.media.c2@1.0-service
LOCK=/dev/k60_rec_lock
MP4=$LOCK/warm.mp4
AUTO=0
[ "$1" = auto ] && AUTO=1
BOOT_SS=$2
umask 077

G() { nsenter -t 1 -m -- "$@"; }
ino() { G stat -c %i "$DRV"; }
turnip_on() { G cmp -s "$TURNIP" "$DRV"; }
c2pid() { pidof -s "$SVC"; }
c2drv() {
  P=$(c2pid)
  [ -n "$P" ] || return 1
  sed -n 's/^[^ ]* [^ ]* [^ ]* [^ ]* \([0-9][0-9]*\) .*vulkan\.adreno\.so.*/\1/p' "/proc/$P/maps" 2>/dev/null | sort -u
}
c2_has_turnip() {
  for I in $(c2drv); do
    case " $TI " in *" $I "*) return 0 ;; esac
  done
  return 1
}
c2_has_stock() {
  for I in $(c2drv); do
    case " $TI " in *" $I "*) ;; *) return 0 ;; esac
  done
  return 1
}

restore_turnip() {
  if ! turnip_on; then
    chcon u:object_r:same_process_hal_file:s0 "$TURNIP" 2>/dev/null
    G mount --bind "$TURNIP" "$DRV" 2>/dev/null
  fi
}

NEED_RESTORE=0
cleanup() {
  [ "$NEED_RESTORE" = 1 ] && restore_turnip
  rm -f "$MP4"
  rm -rf "$LOCK"
}

n=0
while ! mkdir "$LOCK" 2>/dev/null; do
  H=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$H" ] && ! kill -0 "$H" 2>/dev/null; then
    rm -rf "$LOCK"
    continue
  fi
  [ "$n" -ge 120 ] && exit 0
  n=$((n+1))
  sleep 1
done
printf '%s\n' "$$" > "$LOCK/pid"
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

rm -f "$MP4"
[ "$(id -u)" = 0 ] || exit 1
[ -f "$TURNIP" ] || exit 1
[ -f "$DEX" ] || exit 1
turnip_on || exit 0

TI="$(stat -c %i "$TURNIP" 2>/dev/null) $(ino)"
[ "$AUTO" = 1 ] && sleep 10

if [ "$AUTO" = 1 ]; then
  [ "$(getprop sys.boot_completed)" = 1 ] || exit 0
  [ -z "$BOOT_SS" ] || [ "$(pidof -s system_server)" = "$BOOT_SS" ] || exit 0
fi

if c2_has_stock && ! c2_has_turnip; then
  exit 0
fi

NEED_RESTORE=1
n=0
while turnip_on && [ "$n" -lt 3 ]; do
  G umount -l "$DRV" 2>/dev/null
  n=$((n+1))
done
turnip_on && exit 1

OLD=$(c2pid)
if [ -n "$OLD" ]; then
  kill "$OLD" 2>/dev/null
  NEW=
  n=0
  while [ "$n" -lt 30 ]; do
    sleep 1
    NEW=$(c2pid)
    [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && break
    n=$((n+1))
  done
  [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] || exit 1
fi

am force-stop com.miui.screenrecorder >/dev/null 2>&1
sleep 2

if [ -z "$BOOTCLASSPATH" ]; then
  Z=$(pidof -s zygote64)
  if [ -n "$Z" ]; then
    for KV in $(tr '\0' '\n' < "/proc/$Z/environ" 2>/dev/null | grep -E '^(BOOTCLASSPATH|DEX2OATBOOTCLASSPATH|ANDROID_[A-Z_]+)='); do
      export "$KV"
    done
  fi
fi
chmod 0444 "$DEX" 2>/dev/null
GL_OK=0
for TRY in 1 2; do
  OUT=$(timeout 20 app_process -Djava.class.path="$DEX" /system/bin Warm 2>&1 | head -n 8)
  case "$OUT" in *bytes=[1-9]*) GL_OK=1 ;; esac
  c2_has_stock && break
  sleep 3
done

if ! c2_has_stock; then
  input keyevent 224 >/dev/null 2>&1
  sleep 1
  timeout 15 screenrecord --size 720x1280 --time-limit 2 "$MP4" >/dev/null 2>&1
  n=0
  while [ "$n" -lt 10 ] && ! c2_has_stock; do
    sleep 1
    n=$((n+1))
  done
fi
c2_has_stock || exit 1

restore_turnip
turnip_on || exit 1
NEED_RESTORE=0

if [ "$GL_OK" = 1 ]; then
  OUT=$(timeout 20 app_process -Djava.class.path="$DEX" /system/bin Warm 2>&1 | head -n 8)
  case "$OUT" in *bytes=[1-9]*) ;; *) exit 1 ;; esac
fi

c2_has_turnip && exit 1
exit 0
