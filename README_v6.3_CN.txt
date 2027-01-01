K60 Turnip + GPU 285-900 Balanced v6.3.26

设备：Redmi K60（mondrian）/ KernelSU
模块 ID：k60_vulkan

保留的设置
- SurfaceFlinger：skiavkthreaded；HWUI：skiagl。
- Turnip：Mesa 27.0.0-devel，git 8e3d04e2f4，挂载至 /vendor/lib64/hw/vulkan.adreno.so。
- GPU：max_pwrlevel=0、devfreq/min_freq=285000000（启动完成后校验写入）、devfreq/max_freq=900000000、idle_timer=60。
- CPU：policy7/scaling_max_freq 请求 2995200 kHz。
- DDR/LLCC：只对两个已实机验证可写的 BWMON max_freq 节点写入各自 hw_max_freq（DDR 3196000、LLCC 1066000），并读回验证。不会遍历或修改 MEMLAT max_freq，不修改 L3、cur_freq、min_freq、boost_freq，保留 DCVS 动态调频。
- VM：swappiness=80、page-cluster=0；top-app uclamp.min=10、latency_sensitive=1。swappiness 与 DDR/LLCC BWMON 上限在 late_start 阶段进行有限启动重试，并在 boot-completed 阶段再校验一次；不驻留后台监控。
- Codec2：启动时短暂使用原厂 Adreno 驱动完成初始化，再恢复 Turnip；warm.dex 必须保留。

启动完成后会检查 GPU available_frequencies 是否包含 285000000，再向 /sys/class/kgsl/kgsl-3d0/devfreq/min_freq 写入并读回校验；最多尝试 6 次、间隔 1 秒，成功即停止。不修改 kgsl-busmon，也不启动常驻监控。

启动与更新
安装/更新后，使用 KernelSU 当前环境支持的重启方式重新执行 post-fs-data 和 boot-completed 脚本。临时 root 环境下不要用会清除临时 root 的完整重启；可从 KernelSU 执行软重启。操作按钮只调用 ksud soft-reboot，不会以重启 SurfaceFlinger 冒充完整软重启。

温控配置
post-fs-data 会把 /data/vendor/thermal/config/thermal-normal.conf 中 [NORMAL-SS-CPU7] 第一条 target 的首个数值设为 2995200，保留同一行后续档位及其他 section。mi_thermald、thermal zone、cooling device 和内核保护逻辑均不关闭。
该配置位于模块目录之外，停用/卸载模块不会自动恢复；需要回滚时请恢复安装前备份。

注意
2995200 kHz、900 MHz 和 DDR/LLCC 最高 OPP 都是驱动/内核接受范围内的请求值，不保证高温、电池保护或 QoS 限制触发时持续维持。请勿与其他会修改相同 GPU/CPU/DDR/LLCC 节点或 Vulkan HAL 挂载的模块并用。
