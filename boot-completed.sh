#!/system/bin/sh
MODDIR=${0%/*}
SS=$(pidof -s system_server)
sleep 5

am force-stop com.xiaomi.joyose 2>/dev/null

K=/sys/class/kgsl/kgsl-3d0
[ -w "$K/max_pwrlevel" ] && printf '0' > "$K/max_pwrlevel" 2>/dev/null
[ -w "$K/devfreq/max_freq" ] && printf '900000000' > "$K/devfreq/max_freq" 2>/dev/null

set_gpu_min() {
  GPU_MIN_NODE=$K/devfreq/min_freq
  GPU_AVAIL=$K/devfreq/available_frequencies
  GPU_MIN_EXPECTED=285000000
  GPU_MIN_TRY=0
  while [ "$GPU_MIN_TRY" -lt 6 ]; do
    if [ -r "$GPU_MIN_NODE" ] && [ -r "$GPU_AVAIL" ]; then
      GPU_AVAIL_LIST=$(cat "$GPU_AVAIL" 2>/dev/null)
      case " $GPU_AVAIL_LIST " in
        *" $GPU_MIN_EXPECTED "*)
          GPU_CURRENT=$(cat "$GPU_MIN_NODE" 2>/dev/null)
          [ "$GPU_CURRENT" = "$GPU_MIN_EXPECTED" ] && return 0
          if printf '%s\n' "$GPU_MIN_EXPECTED" > "$GPU_MIN_NODE" 2>/dev/null; then
            GPU_CURRENT=$(cat "$GPU_MIN_NODE" 2>/dev/null)
            [ "$GPU_CURRENT" = "$GPU_MIN_EXPECTED" ] && return 0
          fi
          ;;
        *) return 0 ;;
      esac
    fi
    GPU_MIN_TRY=$((GPU_MIN_TRY + 1))
    [ "$GPU_MIN_TRY" -lt 6 ] && sleep 1
  done
  return 1
}


[ -w "$K/idle_timer" ] && printf '60' > "$K/idle_timer" 2>/dev/null


A=/dev/cpuctl/top-app
[ -w "$A/cpu.uclamp.min" ] && printf '10' > "$A/cpu.uclamp.min" 2>/dev/null
[ -w "$A/cpu.uclamp.latency_sensitive" ] && printf '1' > "$A/cpu.uclamp.latency_sensitive" 2>/dev/null

P=/sys/devices/system/cpu/cpufreq/policy7
[ -w "$P/scaling_max_freq" ] && printf '2995200' > "$P/scaling_max_freq" 2>/dev/null

set_gpu_min

/system/bin/sh "$MODDIR/bus_vm_tune.sh" >/dev/null 2>&1

/system/bin/sh "${0%/*}/rec_fix.sh" auto "$SS" </dev/null >/dev/null 2>&1 &

exit 0
