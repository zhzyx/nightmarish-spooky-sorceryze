# 局部反射探针与 SSR 实现及实测

本次在主工作目录的 `main` 上实现。先构建探针候选，再加入 SSR、优化单探针消费，最后修正抓取图集尺寸变化。这些候选均基于同一阶段的 SSAO 工作，项目通过 `rendering/renderer/forward_plus/opaque_shading=1` 请求 Deferred。测试设备为 RTX 2070 SUPER，Windows 驱动 32.0.15.9159，后端为 D3D12 和 Vulkan。[架构图与十轮仲裁](godot-deferred-local-reflections-ssr.md) · [探针候选](../data-collection/issue2251-deferred-reflections/probe-manifest.json) · [SSR 候选](../data-collection/issue2251-deferred-reflections/ssr-manifest.json) · [单探针优化候选](../data-collection/issue2251-deferred-reflections/manifest.json) · [最终编辑器与源码指纹](../data-collection/issue2251-deferred-reflections/release-manifest.json)

## 局部反射探针

主相机复用已发布的探针和 Forward+ 已排序的光簇。应用实例的反射层掩码、盒投影、粗糙度 mip、曝光、环境权重和镜面权重。首次烘焙期间使用其他已发布探针或天空，六面抓取本身走 Forward+。同一探针重拍时，可以保留旧的完整层，直到原图 mip0 开始被覆盖。更新完全后才发布新内容。单槽满载时，驱逐会解除前任实例与槽位的双向关联，保护仍在抓取和本帧在用的层。[探针共享求值](../servers/rendering/renderer_rd/shaders/scene_reflection_probe_inc.glsl) · [存储及发布](../servers/rendering/renderer_rd/storage_rd/light_storage.cpp)

探针候选在每个后端单独取 Forward+、Deferred 和反向更新视口的 Deferred 抓图。两视口尺寸相同，房间分别为红色和蓝色。首个探针发布后，每个视口的镜面、中等粗糙度、粗糙表面、前向预着色材质分别有 280、300、280、300 个显效采样像素；层掩码排除的物体无泄漏。双探针重叠、环境光切换、B 视口更新及释放后复用均能测到变化，A 视口对应区域保持稳定。首个开发候选在着色器生成时把共享探针函数排进了未启用的条件分支，修正 include 顺序后重新冻结并通过了两后端检查。[D3D12 数据](../data-collection/issue2251-deferred-reflections/probe-quality-d3d12.json) · [Vulkan 数据](../data-collection/issue2251-deferred-reflections/probe-quality-vulkan.json) · `probe-pixels.zip`（采集原件）

另用只有一个槽的图集让两个异色实例都保持存活。红色、换成蓝色和回到红色都能观察到正确发布与恢复，两后端通过。这个测试与先释放再新建的复用测试分开记录。[D3D12 单槽驱逐](../data-collection/issue2251-deferred-reflections/probe-eviction-d3d12.json) · [Vulkan 单槽驱逐](../data-collection/issue2251-deferred-reflections/probe-eviction-vulkan.json)

当已发布的 128 像素抓取面切到每帧更新时，引擎会把图集升到 256。原实现按旧尺寸重建抓取用的光簇，导致局部灯照亮的反射在角落丢失。以原生 256 同一场景为对照，旧版的整区 IoU 约为 **0.196**，左下仅留下 **11 个**显效像素。改用新尺寸后，Forward+ 与 Deferred 在两个后端的整区及两角 IoU 均为 **1.000**；Deferred 的整区有 6,482 / 6,479 个显效像素，左下恢复到 2,466 / 2,464 个。关闭和恢复局部灯均已验证。首轮夹具的环境镜面遮蔽让原生参考也全黑，留存该无效对照后，使用有环境光的镜面、可识别的抓取墙和独立局部灯重测。[旧版复现与修复实测](../data-collection/issue2251-deferred-reflections/atlas-resize.json)

## 屏幕空间反射

SSR 在不透明前读取当前深度/法线和本视口上次成功复制的 HDR。历史失效时，首帧保留探针或天空并写入新历史。正常帧在材质自己的间接镜面阶段加上 SSR 的预乘贡献，再应用 BRDF。全分辨率路径按粗糙度选择原始颜色 mip 并解压；半分辨率路径采样已上采样、已解压的内部尺寸图像。修正了奇数内部尺寸的半分辨率边界，以及追踪时法线邻域和离屏终点的越界读取。[共享 SSR 合成](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_ssr_inc.glsl) · [生产与资源检查](../servers/rendering/renderer_rd/effects/ss_effects.cpp) · [半分辨率 resolve](../servers/rendering/renderer_rd/shaders/effects/screen_space_reflection_resolve.glsl)

最终发布候选在受控场景 A 视口全分辨率得到 968 / 970 个命中（D3D12 / Vulkan），其中 967 / 969 个具有部分权重和可见颜色；半分辨率两后端均为 235 个命中，全部具有部分权重与可见颜色。0.60 和 0.65 粗糙度段都有命中，0.70 段为零。第一次验证漏射时，原始 mip0 周围的射线均未命中，但粗糙度过滤仍可贡献附近命中的辐射。改为同时读取材质在该像素真正采到的权重后，两种模式分别找到 1,878 和 2,279 个有探针贡献且 SSR 实际未命中的像素。两后端上这些像素对同机位仅探针参考的 HDR 残差 P95 均为 0。该修正保留了原误差门槛，也保留了原始 trace 与实际采样两份数据。

组合接入后复跑旧 SSAO 材质及视口生命周期测试。直接光因子、AO 因子、双视口共 16/16 组通过，切到 SSR 时另验冷帧、随后一帧的实际 SSR 生产及视口路径。[最终版 D3D12 SSAO 回归](../data-collection/issue2251-deferred-reflections/ssao-release-d3d12.json) · [最终版 Vulkan SSAO 回归](../data-collection/issue2251-deferred-reflections/ssao-release-vulkan.json)

## Gilded March 实景

用同一份 March 场景比较环视、行走等五个机位。测试脚本在副本中布置三个本地探针，分别按原工程的 DLSS 和原生 TAA 运行。组合候选用 GPU 回读逐机位比较 Forward+ 和 Deferred 的线性 HDR。DLSS 组的两后端、五机位中，非边缘颜色相对误差 P95 最高为 **0.05556%**；原生 TAA 对应为 D3D12 **0.03434%**、Vulkan **0.01772%**。检查的机位均未发现 alpha 覆盖差异。[分机位结果与运行配置](../data-collection/issue2251-deferred-reflections/quality.json)

在原生 TAA 的五个机位屏蔽并恢复探针接收层，将颜色随探针切换且能恢复的像素计为实际使用探针的样本。D3D12 的 Forward+ / Deferred 分别得到 10,037 / 10,111 个样本，Vulkan 得到 10,685 / 10,758 个。DLSS 的每次组合运行另记录到 180 次六面抓取标记和 210 次过滤步骤，各有 6 个 SSR 历史预热帧。`scene-pixels.zip`（采集原件） · `scene-run-logs.zip`（采集原件）

在最终编辑器上保留三个探针，仅切换 SSR，重跑 DLSS 的五个机位。Forward+ 开／关和 Deferred 开／关四次采样使用相同的渲染回调序号、帧序号、相机变换及带抖动投影。总览机位分别有 1,129 个（D3D12）和 1,143 个（Vulkan）SSR 显效内点；渡口为 52 / 53 个。两条路径的有效区域 IoU 均为 **1.000**，SSR 增量的相对误差 P95 最大为 **1.20745%**。南坡、城堡、行走三个机位在 0.001 线性 HDR 门槛下没有显效内点，不计入显效通过数。[March 实景及 SSR 开关差分](../data-collection/issue2251-deferred-reflections/march-reflection-readback.png) · [含空作用区的逐机位结果](../data-collection/issue2251-deferred-reflections/quality.json)

实景计时另启进程，关闭像素读回和阶段分析。每个机位预热 90 帧、采样 120 帧，两条路径交错运行四轮。五机位合并后，DLSS 的 Deferred GPU P95 相对 Forward+ 的配对差中位数为 D3D12 **−0.254 ms**、Vulkan **−0.266 ms**；原生 TAA 分别为 **−0.411 ms** 和 **−0.727 ms**。这四组均超出各自同路径跨度。单列五个机位时也未观察到超过同路径跨度的 CPU、GPU 或墙钟 P95 慢化。[实景统计](../data-collection/issue2251-deferred-reflections/march-performance.json) · `march-performance-frames.zip`（采集原件）

## 性能

计时场景为 1920×1080，单灯是一盏方向光，多灯是一盏方向光加 64 盏点光。每个测试格预热 80 帧、采样 90 帧，四轮平衡切换 Forward+、Deferred 和反射开关。每帧独立记录整帧 GPU、视口 GPU、视口 CPU 及相邻提交墙钟间隔。以下 P50 / P95 的单位为毫秒，为各轮对应分位数的中位数。探针更新帧包含六面捕获与过滤，静态消费单独统计。[逐组统计与同路径跨度](../data-collection/issue2251-deferred-reflections/performance.json) · `performance-frames.zip`（采集原件）

在 D3D12 单灯、单静态探针场景，初版 Deferred GPU P50 为 **0.727 ms**，Forward+ 为 **0.642 ms**；即使关闭探针，两者也相差 **0.046 ms**。恰好一个已发布探针时，现在直接验证实例层和局部包围盒，跳过光簇列表遍历。Deferred 全屏光照 P50 从 **0.109** 降至 **0.088 ms**，整帧从 **0.727** 降至 **0.706 ms**。优化后同一可执行文件中的 Forward+ 为 **0.642 ms**，Deferred 仍多 **0.064 ms**。默认路径和反射质量设置均保留。[单探针消费实现](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

使用原有复杂几何场景再测一组。分辨率 1920×1080，保留 64 个点光源、投影太阳和 GPU 地形。用主视口起止 GPU 时间戳测量稳态渲染，四轮交错切换路径以及“静态探针 + 半分辨率 SSR”。计时阶段关闭像素回读。两后端上，开启反射后 Deferred 的 GPU P50 分别比同配置 Forward+ 低 **21.5%** 和 **37.6%**。[复杂场景数字与路由证据](../data-collection/issue2251-deferred-reflections/terrain-combined.json)

| 后端 | 反射 | Forward+ GPU P50 / P95（ms） | Deferred GPU P50 / P95（ms） |
| --- | --- | ---: | ---: |
| D3D12 | 关 | 6.775 / 8.179 | 5.215 / 6.066 |
| D3D12 | 开 | 7.984 / 9.419 | 6.271 / 7.329 |
| Vulkan | 关 | 7.960 / 9.000 | 4.727 / 5.633 |
| Vulkan | 开 | 8.984 / 10.599 | 5.610 / 6.592 |

简单反射面上也测试了同样数量的灯。在发布候选的 D3D12 单静态探针组，逐帧相加后测得的 GBuffer 和全屏光照 GPU P95 为 **1.059 ms**，Forward+ 的不透明阶段为 **0.675 ms**；关闭探针时已分别为 **1.024 / 0.650 ms**。Vulkan 的同组开关数据分别为 **1.113 / 0.670 ms** 和 **1.091 / 0.643 ms**。这个负载的大部分不透明阶段差距在关闭探针时已存在。GBuffer 写入与后续全屏读取在简单几何上的成本仍然可见。

D3D12 的 64 点光简单 SSR 场景中，两条路径都保留一个静态探针，仅切换半分辨率 SSR。开启时整帧 GPU P50 为 **2.568 / 2.568 ms**（Forward+ / Deferred）。逐轮比较“开启减关闭”，Deferred 的额外 GPU P95 增量比 Forward+ 多 **0.192 ms**，高于同路径跨度 **0.111 ms**，其中 SSR 阶段的开启态差为 **0.029 ms**。合并其他阶段后，两路径开启态的整帧 GPU P95 配对差为 **+0.025 ms**，落在同路径跨度 **0.104 ms** 内。[各阶段和四格开关对照](../data-collection/issue2251-deferred-reflections/performance.json)

### 受控反射场景逐项计时

以下为整帧 GPU P50 / P95（ms）。探针、SSR 各自使用与该效果对应的受控几何，同一行的两种路径使用相同场景。单灯探针行来自单探针优化候选，其他行来自修复图集升格的最终编辑器。单次发布的静态探针与每帧重拍分别统计。图集升格修复和优化候选仅在抓取图集改变尺寸时有代码差异。

| 灯光 | 反射配置 | D3D12 Forward+ | D3D12 Deferred | Vulkan Forward+ | Vulkan Deferred |
| --- | --- | ---: | ---: | ---: | ---: |
| 仅太阳 | 静态探针 | 0.642 / 0.646 | 0.706 / 0.711 | 0.444 / 0.449 | 0.501 / 0.507 |
| 仅太阳 | 每帧更新探针 | 1.611 / 1.909 | 1.705 / 1.950 | 1.020 / 1.299 | 1.084 / 1.356 |
| 仅太阳 | 仅全分辨率 SSR | 1.821 / 2.192 | 1.877 / 2.149 | 1.104 / 1.415 | 1.193 / 1.458 |
| 仅太阳 | 仅半分辨率 SSR | 1.227 / 1.508 | 1.269 / 1.556 | 0.869 / 0.873 | 0.947 / 0.951 |
| 太阳 + 64 点光 | 静态探针 | 1.778 / 2.074 | 1.903 / 2.196 | 1.478 / 1.766 | 1.646 / 1.998 |
| 太阳 + 64 点光 | 每帧更新探针 | 2.729 / 3.290 | 2.761 / 3.286 | 2.041 / 2.330 | 2.217 / 2.503 |
| 太阳 + 64 点光 | 仅全分辨率 SSR | 2.898 / 3.365 | 2.734 / 3.189 | 2.567 / 3.128 | 2.450 / 2.981 |
| 太阳 + 64 点光 | 仅半分辨率 SSR | 2.571 / 3.066 | 2.590 / 3.112 | 2.448 / 2.946 | 2.210 / 2.768 |
| 太阳 + 64 点光 | 静态探针 + 半分辨率 SSR | 2.568 / 3.025 | 2.568 / 3.072 | 2.541 / 3.058 | 2.246 / 2.799 |

仅开 SSR 的逐项对照也有两处值得单列。D3D12 多灯半分辨率的整帧 P95 增量差为 **+0.239 ms**（同路径跨度 0.143 ms）；Vulkan 多灯全分辨率为 **+0.145 ms**（跨度 0.073 ms），但后者的开启态 Deferred 总帧仍快 **0.147 ms**。两种分辨率、轻重负载的取舍可直接查上表。上述受控性能矩阵包含 20 个测试组、400 次独立进程、36,000 个采样帧。March 的两个配置另有 32 次进程、19,200 个采样帧。所有计时均来自同一块 RTX 2070 SUPER。

## 复现

基准目录提供探针驱逐、SSR 全／半分辨率、特性组合及交错计时命令。像素比较在内部线性 HDR 上完成。图中颜色经过同一显示曲线，差分图使用单独标注的尺度。正式 GPU 计时关闭读回。[本地运行命令](../samples/deferred-benchmark/README.md) · `final-sources-and-fixtures.zip`（采集原件） · [受控场景效果图](../data-collection/issue2251-deferred-reflections/reflection-readback.png)

基于远端 main 集成后的编辑器另做双后端复验。复杂地形、探针及图集升格、两种分辨率 SSR、SSAO 和 March 原生 TAA 的七组运行均通过。[合入候选的信息及实测回执](../data-collection/issue2251-deferred-reflections/main-integration-retest.json) 通过格式检查修正后重建编辑器，并复跑相同七组验证。[最终签发候选复验](../data-collection/issue2251-deferred-reflections/main-integration-retest-formatting.json)
