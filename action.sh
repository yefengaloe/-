#!/system/bin/sh
if [ -x /data/adb/ksud ]; then
  exec /data/adb/ksud soft-reboot
fi
echo "KernelSU ksud 不可用；请从 KernelSU 应用执行软重启。"
exit 1
