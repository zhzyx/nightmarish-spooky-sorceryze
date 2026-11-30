# 《金岬荒境》GPUScene 实机试用

**在这台 RTX 2070 SUPER 上，建议 demo 保持两个 GPUScene 开关关闭。** 原画质走 DLSS SR，五段视角均未进入阶段 A。改用相同输入分辨率的 Bilinear 后，合批在鸟瞰点省下 21 次可见绘制，但五段均未多裁掉实例，四轮实测也没有出现方向一致的整帧 P95 改善。全部 48 次计时运行共采集 28,800 帧，另有 13 次独立路径核对。[逐帧原始数据](raw) · [逐机位汇总](summary.csv) · [每轮数据](per-run.csv) · [配对差值](paired.csv) · [可见数与绘制计数](routes.csv)

## 帧时间

每行均为同一后端、同一画质下五段等权合并的 2,400 帧，单位为毫秒。CPU 渲染列包括视口 CPU 渲染和引擎帧准备。GPU 列是视口 GPU 时间。三列分别统计。

| 后端 | 画质 | 开关 | 整帧 P50 | 整帧 P95 | CPU 渲染 P95 | GPU P95 |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| D3D12 | Auto / DLSS SR | 双关 | 6.521 | 8.271 | 1.055 | 7.630 |
| D3D12 | Auto / DLSS SR | 双开，未接管 | 6.530 | 8.294 | 1.022 | 7.722 |
| D3D12 | Bilinear | 双关 | 4.667 | 6.445 | 0.717 | 5.776 |
| D3D12 | Bilinear | 仅合批 | 4.492 | 6.458 | 0.915 | 5.784 |
| D3D12 | Bilinear | 仅剔除 | 4.709 | 6.385 | 0.995 | 5.723 |
| D3D12 | Bilinear | 双开 | 4.583 | 6.617 | 1.019 | 5.873 |
| Vulkan | Auto / DLSS SR | 双关 | 7.032 | 9.413 | 0.976 | 8.850 |
| Vulkan | Auto / DLSS SR | 双开，未接管 | 7.279 | 9.337 | 0.980 | 8.767 |
| Vulkan | Bilinear | 双关 | 4.766 | 6.954 | 0.699 | 6.285 |
| Vulkan | Bilinear | 仅合批 | 4.920 | 6.957 | 0.875 | 6.282 |
| Vulkan | Bilinear | 仅剔除 | 4.875 | 7.157 | 0.921 | 6.416 |
| Vulkan | Bilinear | 双开 | 4.828 | 7.094 | 0.915 | 6.384 |

Bilinear 下，双开相对双关的整帧 P95 合并差值为 D3D12 **+0.172 ms**、Vulkan **+0.140 ms**。看每轮配对，D3D12 的差值范围为 −0.175 至 +0.450 ms，Vulkan 为 −0.075 至 +0.377 ms，两个后端都出现了正负两种结果。CPU 渲染 P95 则每轮都上升，配对差分别为 +0.226 至 +0.350 ms、+0.104 至 +0.265 ms。这里可以确认减少了提交次数，同时增加了 CPU 渲染开销。测试覆盖这块显卡、这条路线及当前候选。[配对结果](paired.csv)

## 绘制与剔除

默认 Auto 画质下，两个后端均实际运行 DLSS SR。打开两个开关后，五段的诊断窗口均未收到 GPUScene 绘制回调。时序超分要求运动矢量，当前阶段 A 只接管无需运动矢量的普通颜色通道。[默认启动日志](raw/auto-default-both-audit.txt) · [运动矢量条件](../../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2532) · [GPUScene 准入条件](../../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L3052)

切到相同输入尺寸的空间缩放后，两个后端的四个定点获得相同计数。表中“可见绘制”取视口统计，“候选”和“GPU 保留”取实际 GPUScene 间接参数回读。每个定点的 24 次回调一致。

| 定点 | 可见绘制，双关 → 双开 | GPUScene 接管的旧批 → 新批 | 候选 → GPU 保留 | 阴影绘制，两组相同 |
| --- | ---: | ---: | ---: | ---: |
| 南肩望台 | 79 → 59 | 52 → 32 | 747 → 747 | 146 |
| 金岬全景 | 68 → 47 | 65 → 44 | 1,052 → 1,052 | 64 |
| 七孔旧渡 | 54 → 40 | 27 → 13 | 388 → 388 | 141 |
| 风冠残堡 | 38 → 32 | 15 → 9 | 107 → 107 | 77 |

移动段的两后端各 24 次回调中，每帧减少 19–20 条接管的颜色绘制，708–738 个候选全部保留。四个定点与移动段均未观测到 GPU 额外剔除。场景的主要地标资产 `Landmarks.glb` 有 1,323 个挂载 mesh 的节点，引用的 18 个网格各只有一个 glTF primitive。这与阶段 A 先做 CPU 物体级粗裁、再尝试以更紧的 surface 盒精裁的结果吻合。[D3D12 路径回读](raw/d3d12-spatial-both-audit.json) · [Vulkan 路径回读](raw/vulkan-spatial-both-audit.json) · [鸟瞰实拍](raw/vulkan-spatial-both-audit-overview.png) · [旧渡实拍](raw/vulkan-spatial-both-audit-crossing.png)

## 场景与采集口径

实测对象是本机试玩入口对应的《金岬荒境 · The Gilded March》原版 `March.tscn`，采用包含原导入缓存的独立工程副本。所有开关组合使用同一个 GPUScene 候选编辑器，双关为引擎原绘制路径的基线。运行时确认加载 16 个 Terrain3D 区域、1,328 个普通 MeshInstance3D 节点和 3,524 个 MultiMeshInstance3D 节点。节点数为全场景统计。地形、MultiMesh 和阴影使用引擎既有提交路径。[原工程](<E:/TuanTuanEngine/Terrain3D-Windows/GildedMarch/project.godot>) · [资源哈希与候选清单](raw/manifest.json)

| 运行条件 | 取值 |
| --- | --- |
| 设备 | Windows 10 19045，Ryzen 9 5950X，64 GiB，GeForce RTX 2070 SUPER，NVIDIA 591.59 |
| 引擎 | Godot 4.8 beta 自定义 Windows x64 编辑器，SHA-256 `01acf9ddcffecd39f527fbaf38d0d16c5b09a1a5840af07fdaa9823b6a4d88ae` |
| 后端 | Forward+，Windows 自动选择 D3D12。另用 Vulkan 对照 |
| 原画质 | 保留 Auto 超分、原阴影/雾/植被和 HUD。运行时两后端均选 NVIDIA DLSS SR，输入 960×540，输出 1440×810 |
| 空间缩放对照 | 仅将缩放算法改为 Bilinear。缩放比例仍为 2/3，MSAA、TAA 均关闭，输出仍为 1440×810 |
| 计时 | 窗口模式，关闭 VSync 和帧率上限，Dummy 音频。每次开独立游戏进程，启动预热 60 帧，切机位后再等待 45 帧，每段采 120 帧 |
| 相机 | 依次采用原版南肩望台、金岬全景、七孔旧渡、风冠残堡四个预设，再测南肩附近约 17 米的移动段。移动段按采样帧推进，X 方向 16 米、Z 方向 −6.08 米，高度采样真实地形 |
| 重复方式 | 每配置四个独立进程，每轮交替后端及画质顺序。空间缩放四种开关使用四种平衡顺序。同一后端、画质、机位和轮次与双关配对 |
| 路径核对 | 独立进程开启 GPUScene 间接参数异步读回，每个机位标记 24 帧窗口。正式计时关闭诊断、截图和同步读回。GPU 用视口计时器，CPU 列为视口 CPU 渲染时间加帧准备时间 |

整帧指标是相邻 game process frame 的墙钟间隔。汇总以五段各 120 帧等权合并，每种配置 2,400 帧。P50/P95/P99 采用最近秩。配对范围为四轮各自的 P95 差值最小值至最大值，可用来观察重复波动。视口的可见绘制包含整个可见通道，GPUScene 日志只计接管的颜色批次。引擎的 primitives 计数沿用 CPU 估算。游览路线包含水、草与时域效果，截图保留拍摄时的动态相位。[探针](../../tests/servers/rendering/gilded_march/probe.gd) · [采集器](../../tests/servers/rendering/gilded_march/run.py) · [统计脚本](../../tests/servers/rendering/gilded_march/summarize.py)

## 复现

使用 Python 3.11。在仓库根运行以下 PowerShell，`$stage` 指向新的临时目录，`$output` 指向新的结果目录。`setup` 会复制试玩工程并绑定编辑器和源文件哈希。

```powershell
$tools = 'data-collection/gpu-scene-gilded-march-20261129'
$sourceProject = 'E:/TuanTuanEngine/Terrain3D-Windows/GildedMarch'
$stage = Join-Path $env:TEMP ('gilded-gpu-scene-' + [guid]::NewGuid())
$output = Join-Path $env:TEMP ('gilded-results-' + [guid]::NewGuid())
$options = @('--project', $sourceProject, '--stage', $stage, '--binary', 'bin/godot.windows.editor.x86_64.exe', '--output', $output)
py -3.11 "$tools/run.py" setup @options
py -3.11 "$tools/run.py" audit @options
py -3.11 "$tools/run.py" time @options
py -3.11 "$tools/run.py" verify @options
py -3.11 "$tools/summarize.py" $output $output
```
