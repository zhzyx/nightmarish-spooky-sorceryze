# 《金岬荒境》阶段 B 实机验证

完整试玩关卡保持原绘制路径。仅开启阶段 B 后，Vulkan 和 D3D12 在原画质 DLSS SR 与 Bilinear 下的五段机位均无 resident 提交回调。独立预览中的原版层岩进入 B，145 个候选保留 94 个，图像与旧路径逐字一致。预览的可见绘制仍为 13 次，未观测到整帧 P95 改善。

候选 SHA-256 为 `187a91a054e4bafac4cc880152e45b6b9906b0586cb9d2f9d623104633e41828`。两后端均实际运行 Forward+，使用 NVIDIA GeForce RTX 2070 SUPER。[候选、源文件和导入资源哈希](raw/manifest.json)

## 原版主关卡

原样加载 `March.tscn`，保留地形、草、灯光、阴影、雾和 HUD。每种配置独立核对五段各 24 帧。B 开启组共 20 个窗口均验证运行时设置为 true，resident 诊断回调数为 0。各成对窗口的可见与阴影绘制中位数完全相同。原场景自带开启阴影的方向光和 MultiMesh，均超出当前保守接管范围。诊断证据说明回退发生，未定位每帧最先拒绝的条件。[路线与绘制统计](raw/routes.csv)

| 后端 | 画质 | 整帧 P95 全关 → 请求 B | CPU P95 | GPU P95 |
| --- | --- | ---: | ---: | ---: |
| Vulkan | DLSS SR | 8.619 → 9.395 | 0.913 → 0.933 | 8.144 → 8.956 |
| Vulkan | Bilinear | 6.546 → 6.714 | 0.707 → 0.727 | 6.065 → 6.275 |
| D3D12 | DLSS SR | 7.772 → 8.298 | 1.036 → 1.034 | 7.281 → 7.759 |
| D3D12 | Bilinear | 5.932 → 6.052 | 0.647 → 0.701 | 5.511 → 5.591 |

单位毫秒。每行每组等权合并五段、两独立进程的 1,200 帧，共 9,600 计时帧。每段预热 45 帧后采 120 帧，两轮交替开关和组合顺序。计时关闭诊断、截图和回读。表中两组都走旧路径，差值只描述这轮回退对照。[逐轮逐机位统计](raw/timings.csv)

## 原资产独立预览

枚举原导入 `Landmarks.glb` 和 `Springhouse.gltf` 的 20 个不同单 surface 网格，两后端结果相同。12 个含实际导入 LOD，2 个越过空间组尺寸限制，6 个通过静态预筛。选择 `Landmarks_层岩4`，原关卡有 164 个网格引用，索引数 84、最长边约 5.04 米、实际导入 LOD 数 0，保留原材质「风蚀表面」。使用原导入资源和材质摆放 24×20 个独立 MeshInstance3D，并以环境光显示其原材质。摄影机、摆放、灯光和关卡内容属于独立预览。此项建立原资产的正例，主关卡仍回退。[原资产枚举和 Vulkan 本机证据](raw/vulkan-asset-preview-resident-audit.json) · [D3D12 本机证据](raw/d3d12-asset-preview-resident-audit.json)

两后端的开启组各 24 次回调均为 `candidates=145 visible=94 dirty=0 draw_bytes=0`。原路和 B 的画面 SHA-256 一致，两后端也同一哈希 `d4400597208f12243f0fd231a5450cf7468089dfddc2d321d40199bc16e09010`。本例减少 51 个宽阶段候选，视口可见绘制中位数保持 13。[预览图片](raw/vulkan-asset-preview-resident-audit.json.png)

| 后端 | 整帧 P95 全关 → B | 两轮整帧 P95 配对差 | CPU P95 | GPU P95 |
| --- | ---: | ---: | ---: | ---: |
| Vulkan | 0.644 → 0.646 | +0.039、−0.026 | 0.099 → 0.145 | 0.121 → 0.136 |
| D3D12 | 0.586 → 0.746 | +0.140、+0.217 | 0.097 → 0.277 | 0.146 → 0.155 |

单位毫秒。每后端每组 240 帧，计时与诊断分进程。CPU 列包含视口 CPU 渲染及引擎帧准备，GPU 列为视口 GPU 时间，整帧取相邻 process frame 间隔。分位取最近秩。[逐帧运行目录](raw)

## 复现

在仓库根目录使用 Python 3.11，输出和隔离副本均使用新目录。运行器基于原版的路测探针，仅为路测补记阶段 B 的生效设置。保留原版工程和复制的导入缓存，并在采样完成后逐文件核对哈希。

~~~powershell
$tool = 'data-collection/gpu-scene-resident-20261129/demo/run.py'
$sourceProject = 'E:/TuanTuanEngine/Terrain3D-Windows/GildedMarch'
$stage = Join-Path $env:TEMP ('gilded-resident-' + [guid]::NewGuid())
$output = Join-Path $env:TEMP ('gilded-resident-results-' + [guid]::NewGuid())
$env:PYTHONDONTWRITEBYTECODE = '1'
py -3.11 $tool --project $sourceProject --stage $stage --binary bin/godot.windows.editor.x86_64.exe --output $output --rounds 2
~~~
