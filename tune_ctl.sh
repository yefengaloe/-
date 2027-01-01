#!/system/bin/sh
MODDIR=${0%/*}
STATE=/data/adb/k60_vulkan
SNAP=$STATE/snapshots
CFG=$STATE/config
LOCK=$STATE/lock
THERMAL=/data/vendor/thermal/config/thermal-normal.conf
KEYS="gpu_pwrlevel gpu_maxfreq gpu_idle uclamp_min uclamp_latency cpu7_max ddr_max llcc_max swappiness page_cluster hwui_renderer renderengine blobcache blobcache_limit swappiness_start swappiness_launcher thermal_cpu7"
mkdir -p "$SNAP" "$STATE" 2>/dev/null
[ -f "$CFG" ] || : > "$CFG"
get_enabled(){ awk -F= -v k="$1" '$1==k{v=$2} END{if(v=="")print "1";else print v}' "$CFG" 2>/dev/null; }
set_enabled(){ k=$1; v=$2; case "$v" in 0|1) ;; *) return 1;; esac; T=$CFG.tmp.$$; awk -F= -v k="$k" '$1!=k{print}' "$CFG" > "$T" || return 1; printf '%s=%s\n' "$k" "$v" >> "$T"; chmod 0600 "$T" 2>/dev/null; mv -f "$T" "$CFG"; }
node_for(){ case "$1" in
gpu_pwrlevel) echo /sys/class/kgsl/kgsl-3d0/max_pwrlevel;; gpu_maxfreq) echo /sys/class/kgsl/kgsl-3d0/devfreq/max_freq;; gpu_idle) echo /sys/class/kgsl/kgsl-3d0/idle_timer;;
uclamp_min) echo /dev/cpuctl/top-app/cpu.uclamp.min;; uclamp_latency) echo /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive;; cpu7_max) echo /sys/devices/system/cpu/cpufreq/policy7/scaling_max_freq;;
ddr_max) echo /sys/devices/system/cpu/bus_dcvs/DDR/19091000.qcom,bwmon-ddr/max_freq;; llcc_max) echo /sys/devices/system/cpu/bus_dcvs/LLCC/190b6400.qcom,bwmon-llcc/max_freq;;
swappiness) echo /proc/sys/vm/swappiness;; page_cluster) echo /proc/sys/vm/page-cluster;; esac; }
target_for(){ case "$1" in
gpu_pwrlevel) echo 0;; gpu_maxfreq) echo 900000000;; gpu_idle) echo 60;; uclamp_min) echo 10;; uclamp_latency) echo 1;; cpu7_max) echo 2995200;;
ddr_max) cat /sys/devices/system/cpu/bus_dcvs/DDR/hw_max_freq 2>/dev/null;; llcc_max) cat /sys/devices/system/cpu/bus_dcvs/LLCC/hw_max_freq 2>/dev/null;;
swappiness) echo 80;; page_cluster) echo 0;; hwui_renderer) echo skiagl;; renderengine) echo skiavk;; blobcache) echo true;; blobcache_limit) echo 134217728;; swappiness_start|swappiness_launcher) echo 80;; thermal_cpu7) echo 2995200;; esac; }
prop_for(){ case "$1" in hwui_renderer) echo debug.hwui.renderer;; renderengine) echo debug.renderengine.backend;; blobcache) echo ro.egl.blobcache.multifile;; blobcache_limit) echo ro.egl.blobcache.multifile_limit;; swappiness_start) echo sys.mem.swappiness_on_start;; swappiness_launcher) echo sys.mem.swappiness_on_launcher;; esac; }
rp(){ if command -v resetprop >/dev/null 2>&1; then resetprop "$@"; elif [ -x /data/adb/ksu/bin/resetprop ]; then /data/adb/ksu/bin/resetprop "$@"; elif [ -x /data/adb/ksud ]; then /data/adb/ksud resetprop "$@"; else return 127; fi; }
save_snapshot(){
 k=$1; f=$SNAP/$k; [ -e "$f" ] && return 0; p=$(prop_for "$k")
 if [ -n "$p" ]; then if V=$(rp "$p" 2>/dev/null); then printf '1\n%s\n' "$V" > "$f.tmp.$$"; else printf '0\n\n' > "$f.tmp.$$"; fi
 else n=$(node_for "$k"); [ -r "$n" ] || return 1; V=$(cat "$n" 2>/dev/null) || return 1; [ -n "$V" ] || return 1; printf '%s\n' "$V" > "$f.tmp.$$"; fi
 chmod 0600 "$f.tmp.$$" 2>/dev/null; mv -f "$f.tmp.$$" "$f"
}
write_node(){ k=$1; val=$2; n=$(node_for "$k"); [ -n "$n" ] && [ -r "$n" ] && [ -w "$n" ] || return 1; printf '%s\n' "$val" > "$n" 2>/dev/null || return 1; [ "$(cat "$n" 2>/dev/null)" = "$val" ]; }
write_prop(){ k=$1; val=$2; p=$(prop_for "$k"); rp -n "$p" "$val" >/dev/null 2>&1 || return 1; [ "$(rp "$p" 2>/dev/null)" = "$val" ]; }
bw_target_valid(){
 k=$1
 case "$k" in
 ddr_max) B=/sys/devices/system/cpu/bus_dcvs/DDR;;
 llcc_max) B=/sys/devices/system/cpu/bus_dcvs/LLCC;;
 *) return 1;;
 esac
 V=$(cat "$B/hw_max_freq" 2>/dev/null)
 case "$V" in ''|*[!0-9]*) return 1;; esac
 AV=$(cat "$B/available_frequencies" 2>/dev/null)
 case " $AV " in *" $V "*) return 0;; *) return 1;; esac
}
thermal_source_valid(){
 SRC=/data/vendor/thermal/decrypt.txt
 [ -s "$SRC" ] || return 1
 awk '
   function hdr(s){return s~/^\[[^]]+\]$/}
   /^[[:space:]]*$/||/^[[:space:]]*[#;]/ {next}
   {if(hdr($0)){if(seen[$0]++)bad=1;sections++;cur=$0;rows[cur]=0;in_cpu7=($0=="[NORMAL-SS-CPU7]")}
    else if(cur=="")bad=1;else{rows[cur]++;if(in_cpu7&&$1=="target")target=1}}
   END{if(bad||sections<3||!target)exit 1;for(x in rows)if(rows[x]<1)exit 1}
 ' "$SRC"
}
thermal_apply(){
 SRC=/data/vendor/thermal/decrypt.txt
 if [ ! -e "$THERMAL" ]; then
   thermal_source_valid || return 1
   mkdir -p "$(dirname "$THERMAL")" 2>/dev/null || return 1
   T=$THERMAL.k60create.tmp
   cp -p "$SRC" "$T" 2>/dev/null || return 1
   chown root:system "$T" 2>/dev/null || { rm -f "$T"; return 1; }
   chmod 0644 "$T" 2>/dev/null || { rm -f "$T"; return 1; }
   mv -f "$T" "$THERMAL" || return 1
   : > "$SNAP/thermal_absent"
 elif [ ! -s "$THERMAL" ]; then
   thermal_source_valid || return 1
   if [ ! -f "$SNAP/thermal_file" ] && [ ! -f "$SNAP/thermal_absent" ]; then
     cp -p "$THERMAL" "$SNAP/thermal_file.tmp" 2>/dev/null || return 1
     mv -f "$SNAP/thermal_file.tmp" "$SNAP/thermal_file" || return 1
   fi
   T=$THERMAL.k60create.tmp
   cp -p "$SRC" "$T" 2>/dev/null || return 1
   chown root:system "$T" 2>/dev/null || { rm -f "$T"; return 1; }
   chmod 0644 "$T" 2>/dev/null || { rm -f "$T"; return 1; }
   mv -f "$T" "$THERMAL" || return 1
 fi
 [ -f "$THERMAL" ] && [ -r "$THERMAL" ] && [ -w "$(dirname "$THERMAL")" ] || return 1
 if [ ! -f "$SNAP/thermal_file" ] && [ ! -f "$SNAP/thermal_absent" ]; then
   CUR=$(awk '/^\[NORMAL-SS-CPU7\]/{f=1;next} /^\[/{f=0} f&&$1=="target"{print $2;exit}' "$THERMAL")
   BASE=$THERMAL
   if [ "$CUR" = 2995200 ]; then
     thermal_source_valid || return 1
     awk -v ref="$SRC" '
       function hdr(s){return s~/^\[[^]]+\]$/}
       FILENAME==ref {if(/^[[:space:]]*$/||/^[[:space:]]*[#;]/)next;if(hdr($0)){rs[++rn]=$0;rc=rn}else if(rc)rr[rc]++;else bad=1;next}
       {if(/^[[:space:]]*$/||/^[[:space:]]*[#;]/)next;if(hdr($0)){cs[++cn]=$0;cc=cn}else if(cc)cr[cc]++;else bad=1}
       END{if(bad||rn<3||cn!=rn)exit 1;for(i=1;i<=rn;i++)if(rs[i]!=cs[i]||cr[i]<rr[i])exit 1;exit 0}
     ' "$SRC" "$THERMAL" || return 1
     BASE=$SRC
   fi
   cp -p "$BASE" "$SNAP/thermal_file.tmp" 2>/dev/null || return 1
   mv -f "$SNAP/thermal_file.tmp" "$SNAP/thermal_file" || return 1
 fi
 T=$THERMAL.k60tmp.$$
 awk '/^\[/{in_cpu7=($0=="[NORMAL-SS-CPU7]")} in_cpu7&&$1=="target"&&!done{line=$0;indent=line;sub(/[^[:space:]].*$/, "", indent);body=substr(line,length(indent)+1);if(sub(/^target[[:space:]]+[0-9]+/, "target\t2995200", body)){$0=indent body;done=1}} {print} END{if(!done)exit 2}' "$THERMAL" > "$T" 2>/dev/null || { rm -f "$T"; return 1; }
 awk 'function hdr(s){return s~/^\[[^]]+\]$/} /^[[:space:]]*$/||/^[[:space:]]*[#;]/{next} {if(hdr($0)){if(seen[$0]++)bad=1;sections++;cur=$0;rows[cur]=0}else if(cur=="")bad=1;else rows[cur]++} END{if(bad||sections<3||!rows["[NORMAL-SS-CPU7]"])exit 1;for(x in rows)if(rows[x]<1)exit 1}' "$T" || { rm -f "$T"; return 1; }
 chown root:system "$T" 2>/dev/null || { rm -f "$T"; return 1; }
 chmod 0644 "$T" 2>/dev/null || { rm -f "$T"; return 1; }
 mv -f "$T" "$THERMAL" || return 1
 awk '/^\[NORMAL-SS-CPU7\]/{f=1;next} /^\[/{f=0} f&&$1=="target"{if($2=="2995200")ok=1;exit} END{exit !ok}' "$THERMAL"
}
restore_key(){
 k=$1; f=$SNAP/$k
 if [ "$k" = thermal_cpu7 ]; then
   if [ -f "$SNAP/thermal_absent" ]; then
     rm -f "$THERMAL" "$SNAP/thermal_absent" "$SNAP/thermal_file" "$SNAP/thermal_cpu7"
     return 0
   elif [ -f "$SNAP/thermal_file" ]; then
     T=$THERMAL.k60restore.tmp
     cp -p "$SNAP/thermal_file" "$T" 2>/dev/null || return 1
     mv -f "$T" "$THERMAL" || return 1
   else
     CUR=$(awk '/^\[NORMAL-SS-CPU7\]/{f=1;next} /^\[/{f=0} f&&$1=="target"{print $2;exit}' "$THERMAL" 2>/dev/null)
     [ "$CUR" = 2995200 ] || return 0
     thermal_source_valid || return 1
     awk -v ref="/data/vendor/thermal/decrypt.txt" '
       function hdr(s){return s~/^\[[^]]+\]$/}
       FILENAME==ref {if(/^[[:space:]]*$/||/^[[:space:]]*[#;]/)next;if(hdr($0)){rs[++rn]=$0;rc=rn}else if(rc)rr[rc]++;else bad=1;next}
       {if(/^[[:space:]]*$/||/^[[:space:]]*[#;]/)next;if(hdr($0)){cs[++cn]=$0;cc=cn}else if(cc)cr[cc]++;else bad=1}
       END{if(bad||rn<3||cn!=rn)exit 1;for(i=1;i<=rn;i++)if(rs[i]!=cs[i]||cr[i]<rr[i])exit 1;exit 0}
     ' /data/vendor/thermal/decrypt.txt "$THERMAL" || return 1
     T=$THERMAL.k60restore.tmp
     cp -p /data/vendor/thermal/decrypt.txt "$T" 2>/dev/null || return 1
     chown root:system "$T" 2>/dev/null || { rm -f "$T"; return 1; }
     chmod 0644 "$T" 2>/dev/null || { rm -f "$T"; return 1; }
     mv -f "$T" "$THERMAL" || return 1
   fi
   rm -f "$SNAP/thermal_file" "$SNAP/thermal_cpu7"
   return 0
 fi
 [ -f "$f" ] || return 0
 p=$(prop_for "$k")
 if [ -n "$p" ]; then IFS= read -r present < "$f"; V=$(sed -n '2p' "$f"); if [ "$present" = 1 ]; then rp -n "$p" "$V" >/dev/null 2>&1 || return 1; [ "$(rp "$p" 2>/dev/null)" = "$V" ] || return 1; else rp -n --delete "$p" >/dev/null 2>&1 || return 1; rp "$p" >/dev/null 2>&1 && return 1; fi
 else n=$(node_for "$k"); V=$(cat "$f" 2>/dev/null); [ -n "$V" ] && write_node "$k" "$V" || return 1; fi
 rm -f "$f"
}
apply_key(){ k=$1; p=$(prop_for "$k"); val=$(target_for "$k"); [ -n "$val" ] || return 1; case "$k" in ddr_max|llcc_max) bw_target_valid "$k" || return 1;; esac; if [ "$k" = thermal_cpu7 ]; then thermal_apply; return $?; fi; save_snapshot "$k" || return 1; if [ -n "$p" ]; then write_prop "$k" "$val"; else write_node "$k" "$val"; fi; }
run_toggle(){ k=$1; enabled=$2; [ -f "$STATE/initialized" ] || return 1; case " $KEYS " in *" $k "*) ;; *) return 2;; esac; if [ "$enabled" = 1 ]; then set_enabled "$k" 1 || return 1; apply_key "$k"; rc=$?; if [ "$rc" -ne 0 ]; then if restore_key "$k" >/dev/null 2>&1; then set_enabled "$k" 0; else set_enabled "$k" 1; fi; return 1; fi; return 0; else restore_key "$k" || return 1; set_enabled "$k" 0; fi; }
with_lock(){
 n=0
 while ! mkdir "$LOCK" 2>/dev/null; do
   MT=$(stat -c '%Y' "$LOCK" 2>/dev/null); NOW=$(date +%s 2>/dev/null)
   if [ -n "$MT" ] && [ -n "$NOW" ]; then [ $((NOW-MT)) -gt 60 ] && rm -rf "$LOCK"; fi
   n=$((n+1)); [ "$n" -lt 8 ] || return 1
   sleep 1
 done
 trap 'rmdir "$LOCK" 2>/dev/null' EXIT
 trap 'rmdir "$LOCK" 2>/dev/null; exit 1' HUP INT TERM
 "$@"; rc=$?
 rmdir "$LOCK" 2>/dev/null
 trap - EXIT HUP INT TERM
 return "$rc"
}
do_init(){ rc=0; for k in $KEYS; do grep -q "^$k=" "$CFG" 2>/dev/null || set_enabled "$k" 1; if [ "$(get_enabled "$k")" = 1 ]; then apply_key "$k" >/dev/null 2>&1 || rc=1; fi; done; : > "$STATE/initialized"; return "$rc"; }
do_toggle(){ run_toggle "$1" "$2"; }
do_all(){ val=$1; rc=0; for k in $KEYS; do run_toggle "$k" "$val" || rc=1; done; return "$rc"; }
status(){
 [ -f "$STATE/initialized" ] || { echo INIT_REQUIRED; return 0; }
 on=0; total=0
 for k in $KEYS; do e=$(get_enabled "$k"); total=$((total+1)); [ "$e" = 1 ] && on=$((on+1)); p=$(prop_for "$k"); n=$(node_for "$k"); target=$(target_for "$k")
 if [ -n "$p" ]; then actual=$(rp "$p" 2>/dev/null); [ -n "$actual" ] || actual="(unset)"
 elif [ "$k" = thermal_cpu7 ]; then actual=$(awk '/^\[NORMAL-SS-CPU7\]/{f=1;next} /^\[/{f=0} f&&$1=="target"{print $2;exit}' "$THERMAL" 2>/dev/null); [ -n "$actual" ] || actual=unavailable
 else actual=$(cat "$n" 2>/dev/null); [ -n "$actual" ] || actual=unavailable; fi
 available=1; if [ "$k" = thermal_cpu7 ]; then [ -f "$THERMAL" ] || thermal_source_valid || available=0; curcpu=$(awk '/^\[NORMAL-SS-CPU7\]/{f=1;next} /^\[/{f=0} f&&$1=="target"{print $2;exit}' "$THERMAL" 2>/dev/null); if [ "$curcpu" = 2995200 ] && [ ! -f "$SNAP/thermal_file" ] && [ ! -f "$SNAP/thermal_absent" ]; then thermal_source_valid || available=0; fi; elif [ -n "$p" ]; then if ! command -v resetprop >/dev/null 2>&1 && [ ! -x /data/adb/ksu/bin/resetprop ] && [ ! -x /data/adb/ksud ]; then available=0; fi; else [ -r "$n" ] && [ -w "$n" ] || available=0; case "$k" in ddr_max|llcc_max) bw_target_valid "$k" || available=0;; esac; fi
 if [ "$e" = 1 ] && [ "$k" != thermal_cpu7 ] && [ ! -f "$SNAP/$k" ]; then available=0; fi
 printf '%s|%s|%s|%s|%s\n' "$k" "$e" "$available" "$actual" "$target"
 done
 printf 'SUMMARY|%s|%s\n' "$on" "$total"
}
detect(){
 HWUI=$(getprop debug.hwui.renderer); RE=$(getprop debug.renderengine.backend)
 case "$HWUI" in skiagl) echo "HWUI_API=OpenGL_ES ($HWUI)";; skiavk) echo "HWUI_API=Vulkan ($HWUI)";; *) echo "HWUI_API=unknown ($HWUI)";; esac
 case "$RE" in skiagl) echo "RENDERENGINE_API=OpenGL_ES ($RE)";; skiavk) echo "RENDERENGINE_API=Vulkan ($RE)";; *) echo "RENDERENGINE_API=unknown ($RE)";; esac
 echo "SF_RENDERENGINE=$(dumpsys SurfaceFlinger 2>/dev/null | grep -i -m 3 -E 'renderengine|backend|vulkan|gles')"
 TINO=$(stat -c '%i' "$MODDIR/turnip/vulkan.adreno.so" 2>/dev/null)
 echo VULKAN_DRIVER_MAPS_BEGIN
 for f in /proc/[0-9]*/maps; do [ -r "$f" ] || continue; grep -q 'vulkan.adreno.so' "$f" 2>/dev/null || continue; pid=${f#/proc/}; pid=${pid%/maps}; name=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null); line=$(grep -m 1 'vulkan.adreno.so' "$f" 2>/dev/null); ino=$(echo "$line" | awk '{print $5}'); if [ -n "$TINO" ] && [ "$ino" = "$TINO" ]; then drv=Turnip; else drv=stock_or_other; fi; printf 'PID=%s PROCESS=%s DRIVER=%s MAP=%s\n' "$pid" "$name" "$drv" "$line"; done
 echo VULKAN_DRIVER_MAPS_END
}
case "$1" in init) with_lock do_init;; toggle) [ "$#" = 3 ] || exit 2; with_lock do_toggle "$2" "$3";; all) [ "$#" = 2 ] || exit 2; with_lock do_all "$2";; status) status;; detect) detect;; *) echo "Usage: $0 {init|toggle KEY 0|1|all 0|1|status|detect}"; exit 2;; esac
