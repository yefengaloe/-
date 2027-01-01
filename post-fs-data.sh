#!/system/bin/sh
MODDIR=${0%/*}

THERMAL_DIR=/data/vendor/thermal
CONFIG_DIR=$THERMAL_DIR/config
SRC=$THERMAL_DIR/decrypt.txt
DST=$CONFIG_DIR/thermal-normal.conf
TMP=$MODDIR/.thermal-normal.conf.tmp.$$

if [ ! -d "$CONFIG_DIR" ]; then
  mkdir -p "$CONFIG_DIR" 2>/dev/null || exit 0
  chown root:system "$CONFIG_DIR" 2>/dev/null
  chmod 0771 "$CONFIG_DIR" 2>/dev/null
fi

thermal_structure_valid() {
  [ -s "$1" ] || return 1
  awk '
    function is_header(s) { return (s ~ /^\[[^]]+\]$/) }
    /^[[:space:]]*$/ || /^[[:space:]]*[#;]/ { next }
    {
      if (is_header($0)) {
        if (seen[$0]++) bad = 1
        section[++sections] = $0
        current = sections
        next
      }
      if (substr($0, 1, 1) == "[" || substr($0, length($0), 1) == "]") bad = 1
      if (current == 0) bad = 1
      else { rows[current]++; total_rows++ }
    }
    END {
      if (bad || sections < 3 || total_rows < 6) exit 1
      for (i = 1; i <= sections; i++) if (rows[i] < 1) exit 1
      exit 0
    }
  ' "$1"
}

thermal_matches_reference() {
  REF=$1
  CANDIDATE=$2
  [ -s "$REF" ] && [ -s "$CANDIDATE" ] || return 1
  awk -v ref="$REF" '
    function is_header(s) { return (s ~ /^\[[^]]+\]$/) }
    function ignored(s) { return (s ~ /^[[:space:]]*$/ || s ~ /^[[:space:]]*[#;]/) }
    FILENAME == ref {
      if (ignored($0)) next
      if (is_header($0)) {
        if (r_seen[$0]++) r_bad = 1
        r_section[++r_n] = $0
        r_current = r_n
      } else {
        if (substr($0, 1, 1) == "[" || substr($0, length($0), 1) == "]") r_bad = 1
        if (r_current == 0) r_bad = 1
        else r_rows[r_current]++
      }
      next
    }
    {
      if (ignored($0)) next
      if (is_header($0)) {
        if (c_seen[$0]++) c_bad = 1
        c_section[++c_n] = $0
        c_current = c_n
      } else {
        if (substr($0, 1, 1) == "[" || substr($0, length($0), 1) == "]") c_bad = 1
        if (c_current == 0) c_bad = 1
        else c_rows[c_current]++
      }
    }
    END {
      if (r_bad || c_bad || r_n < 3 || c_n != r_n) exit 1
      for (i = 1; i <= r_n; i++) {
        if (r_section[i] != c_section[i] || c_rows[i] < r_rows[i]) exit 1
      }
      exit 0
    }
  ' "$REF" "$CANDIDATE"
}

valid_override() {
  thermal_structure_valid "$1" || return 1
  awk '
    /^\[/ { in_cpu7 = ($0 == "[NORMAL-SS-CPU7]") }
    in_cpu7 && !seen && $1 == "target" {
      seen = 1
      if ($2 == "2995200") found = 1
    }
    END { exit !found }
  ' "$1"
}

has_cpu7_target() {
  [ -s "$1" ] || return 1
  awk '
    /^\[/ { in_cpu7 = ($0 == "[NORMAL-SS-CPU7]") }
    in_cpu7 && $1 == "target" { found = 1; exit }
    END { exit !found }
  ' "$1"
}

write_override_from() {
  INPUT=$1
  [ ! -e "$TMP" ] && [ ! -L "$TMP" ] || return 1
  (
    umask 077
    set -C
    awk '
      /^\[/ { in_cpu7 = ($0 == "[NORMAL-SS-CPU7]") }
      in_cpu7 && $1 == "target" && !done {
        line = $0
        indent = line
        sub(/[^[:space:]].*$/, "", indent)
        body = substr(line, length(indent) + 1)
        if (sub(/^target[[:space:]]+[0-9]+/, "target\t2995200", body)) {
          $0 = indent body
          done = 1
        }
      }
      { print }
      END { if (!done) exit 2 }
    ' "$INPUT" > "$TMP"
  ) 2>/dev/null || {
    rm -f "$TMP"
    return 1
  }

  thermal_structure_valid "$TMP" || {
    rm -f "$TMP"
    return 1
  }
  thermal_matches_reference "$INPUT" "$TMP" || {
    rm -f "$TMP"
    return 1
  }
  valid_override "$TMP" || {
    rm -f "$TMP"
    return 1
  }

  chown root:system "$TMP" 2>/dev/null || {
    rm -f "$TMP"
    return 1
  }
  chmod 0644 "$TMP" 2>/dev/null || {
    rm -f "$TMP"
    return 1
  }

  MOD_DEV=$(stat -c '%d' "$MODDIR" 2>/dev/null)
  CFG_DEV=$(stat -c '%d' "$CONFIG_DIR" 2>/dev/null)
  [ -n "$MOD_DEV" ] && [ "$MOD_DEV" = "$CFG_DEV" ] || {
    rm -f "$TMP"
    return 1
  }
  if ! mv -f "$TMP" "$DST"; then
    rm -f "$TMP"
    return 1
  fi
  valid_override "$DST"
}

if valid_override "$DST"; then
  :
else
  for INPUT in "$SRC" "$DST"; do
    [ -s "$INPUT" ] || continue
    thermal_structure_valid "$INPUT" || continue
    has_cpu7_target "$INPUT" || continue
    if [ "$INPUT" = "$SRC" ] && [ -s "$DST" ]; then
      thermal_matches_reference "$DST" "$SRC" || continue
    fi
    if write_override_from "$INPUT"; then
      break
    fi
  done
fi


SRC_DRIVER=$MODDIR/turnip/vulkan.adreno.so
DST_DRIVER=/vendor/lib64/hw/vulkan.adreno.so
[ -f "$SRC_DRIVER" ] || exit 0
[ -e "$DST_DRIVER" ] || exit 0

mount_root() {
  awk -v dst="$DST_DRIVER" '$5 == dst { root = $4 } END { print root }' /proc/self/mountinfo 2>/dev/null
}

n=0
while [ "$n" -lt 3 ]; do
  ROOT=$(mount_root)
  [ -n "$ROOT" ] || break

  SRC_ID=$(stat -c '%d:%i' "$SRC_DRIVER" 2>/dev/null)
  DST_ID=$(stat -c '%d:%i' "$DST_DRIVER" 2>/dev/null)
  [ -n "$SRC_ID" ] && [ "$SRC_ID" = "$DST_ID" ] && exit 0

  case "$ROOT" in
    */k60_vulkan/turnip/vulkan.adreno.so*)
      umount -l "$DST_DRIVER" 2>/dev/null || exit 0
      ;;
    *)
      exit 0
      ;;
  esac
  n=$((n + 1))
done

[ -z "$(mount_root)" ] || exit 0
chcon u:object_r:same_process_hal_file:s0 "$SRC_DRIVER" 2>/dev/null
mount --bind "$SRC_DRIVER" "$DST_DRIVER" 2>/dev/null

exit 0
