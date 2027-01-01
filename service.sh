#!/system/bin/sh
MODDIR=${0%/*}

# Late-start pass: allow Android/vendor init to finish, then retry for a bounded
# period. This is a finite boot-time task, not a resident monitor or frequency lock.
sleep 15
TRY=0
while [ "$TRY" -lt 12 ]; do
  if /system/bin/sh "$MODDIR/bus_vm_tune.sh" >/dev/null 2>&1; then
    # The helper verifies only the DDR and LLCC BWMON max_freq nodes. Confirm once more
    # after a short delay in case a vendor policy rewrites a cap during startup.
    sleep 5
    if /system/bin/sh "$MODDIR/bus_vm_tune.sh" >/dev/null 2>&1; then
      break
    fi
  fi
  TRY=$((TRY + 1))
  [ "$TRY" -lt 12 ] && sleep 5
done
exit 0
