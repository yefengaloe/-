#!/system/bin/sh
# K60 DDR/LLCC BWMON upper-cap and VM tuning.
# Only BWMON max_freq nodes are changed; MEMLAT maps and L3 are untouched.
# No cur_freq, min_freq, boost_freq writes and no resident monitor.

log_msg() {
  log -t K60Tune "$*" 2>/dev/null
}

set_bwmon_max() {
  BASE=$1
  BWMON=$2
  NAME=$3
  HW=$BASE/hw_max_freq
  AVAIL=$BASE/available_frequencies
  NODE=$BASE/$BWMON/max_freq

  [ -r "$HW" ] && [ -r "$AVAIL" ] && [ -r "$NODE" ] || {
    log_msg "$NAME: required BWMON max_freq or hardware metadata unavailable"
    return 1
  }
  [ -w "$NODE" ] || {
    log_msg "$NAME: BWMON max_freq is not writable: $NODE"
    return 1
  }

  EXPECTED=$(cat "$HW" 2>/dev/null)
  AVAILABLE=$(cat "$AVAIL" 2>/dev/null)
  case "$EXPECTED" in
    ''|*[!0-9]*) log_msg "$NAME: invalid hw_max_freq=$EXPECTED"; return 1 ;;
  esac
  case " $AVAILABLE " in
    *" $EXPECTED "*) ;;
    *) log_msg "$NAME: hardware maximum $EXPECTED is absent from available_frequencies"; return 1 ;;
  esac

  CURRENT=$(cat "$NODE" 2>/dev/null)
  if [ "$CURRENT" != "$EXPECTED" ]; then
    if ! printf '%s\n' "$EXPECTED" > "$NODE" 2>/dev/null; then
      log_msg "$NAME: write failed: $NODE"
      return 1
    fi
  fi

  ACTUAL=$(cat "$NODE" 2>/dev/null)
  if [ "$ACTUAL" != "$EXPECTED" ]; then
    log_msg "$NAME: readback mismatch expected=$EXPECTED actual=$ACTUAL"
    return 1
  fi
  log_msg "$NAME: BWMON max_freq verified at hardware maximum $EXPECTED"
  return 0
}

RESULT=0
set_bwmon_max \
  /sys/devices/system/cpu/bus_dcvs/DDR \
  19091000.qcom,bwmon-ddr DDR || RESULT=1
set_bwmon_max \
  /sys/devices/system/cpu/bus_dcvs/LLCC \
  190b6400.qcom,bwmon-llcc LLCC || RESULT=1

VM=/proc/sys/vm
if [ -w "$VM/swappiness" ]; then
  CURRENT=$(cat "$VM/swappiness" 2>/dev/null)
  if [ "$CURRENT" != 80 ]; then
    printf '80\n' > "$VM/swappiness" 2>/dev/null
  fi
  ACTUAL=$(cat "$VM/swappiness" 2>/dev/null)
  if [ "$ACTUAL" = 80 ]; then
    log_msg "swappiness verified at 80"
  else
    log_msg "swappiness write/readback failed; actual=$ACTUAL"
    RESULT=1
  fi
else
  log_msg "swappiness node is not writable"
  RESULT=1
fi

if [ -w "$VM/page-cluster" ]; then
  printf '0\n' > "$VM/page-cluster" 2>/dev/null
fi

exit "$RESULT"
