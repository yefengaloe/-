K60 Turnip + GPU 900 Balanced v6.4.0
设备：Redmi K60（mondrian）/ KernelSU 官方版
模块 ID：k60_vulkan

本版本新增 KernelSU WebUI：每个调校项独立开关，顶部总开关，关闭时恢复快照值；提供手动渲染 API / Vulkan 驱动映射检测。检测不会后台轮询。

配置与恢复
- 配置和快照保存在 /data/adb/k60_vulkan/，不放在模块目录内，模块更新不会覆盖。
- 首次启用某项前保存该项当时的原始值；再次启用会重新采集基线；重启时沿用已有基线。
- 关闭单项或总开关时逐项恢复快照。恢复失败会保留快照并让该项保持启用，避免误报恢复成功。
- system.prop 已移除。KernelSU 在 post-fs-data 脚本之后才加载 system.prop，因此控制器先读取原始属性，再通过 resetprop -n 应用可控属性。
- 温控文件位于模块外部。若当前 CPU7 target 已是 2995200（旧版可能已经改写），控制器必须先验证 /data/vendor/thermal/decrypt.txt 与当前配置结构相符，才能把它作为原始基线；若无法验证，温控项会拒绝修改，避免把旧版改动当成原值。若 target 不是 2995200，则直接备份当前配置文件。若配置文件原本不存在，使用有效 decrypt.txt 临时创建，关闭时删除该文件；若原文件为空，则备份空文件并在关闭时恢复。
- 卸载脚本尝试恢复所有已捕获值。若只是通过管理器停用模块，卸载脚本不会运行；停用前应先在 WebUI 关闭总开关。

保留的调校项
- GPU：max_pwrlevel=0、devfreq/max_freq=900000000、idle_timer=60；不固定 min_freq。
- CPU：top-app uclamp.min=10、latency_sensitive=1、policy7/scaling_max_freq=2995200。
- 温控配置：[NORMAL-SS-CPU7] 第一条 target=2995200。
- DDR / LLCC：只写各自 BWMON max_freq 至动态读取的 hw_max_freq；不修改 MEMLAT、L3、cur_freq、min_freq 或 boost_freq。
- VM：swappiness=80、page-cluster=0。
- 属性：HWUI skiagl、RenderEngine skiavk、EGL blobcache 多文件与 128 MiB 限额、两项 swappiness 属性。
- Turnip 驱动挂载与 Codec2 原厂驱动初始化兼容流程保持独立，不受调校总开关影响；warm.dex 必须保留。

手动渲染检测
- 分别显示 HWUI 与 SurfaceFlinger RenderEngine 属性解释。
- 读取 SurfaceFlinger dumpsys 摘要。
- 扫描当前进程 maps，使用已加载映射的 inode 与模块 Turnip 文件 inode 比对识别驱动。检测只在点击按钮时执行。

注意
- 当前只完成代码集成与静态审查，尚未在 K60 实机验证 WebUI、属性写入、节点恢复及温控文件恢复。
- 2995200 kHz、900 MHz 和 DDR/LLCC 最高 OPP 是请求值，不保证在温度、电池保护或 QoS 限制触发时持续维持。
- 不要与其他会修改相同 GPU/CPU/DDR/LLCC 节点或 Vulkan HAL 挂载的模块并用。
