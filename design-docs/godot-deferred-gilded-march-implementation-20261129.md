# 桌面 Deferred 的天空、混合不透明与时域接入

实现关联 [工单 #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251)，需求 ID 为 `godot-deferred-pipeline-20261128`，类别为 `type:development`。本次按[十轮方案评审](godot-deferred-next-integration-20261129.md)实现三个里程碑。主工作区的 Windows 编辑器支持 D3D12 与 Vulkan，文件 SHA-256 为 `226410c23f52fba3cc85c4a733552e7574bd254f910e2f104a846c5bb33af0f6`。`bin/deferred-2251-v3.1/godot.windows.editor.x86_64.exe`（本地构建）

## 实际接入的路径

| 功能 | 最终实现 |
| --- | --- |
| 天空与普通雾 | Deferred 与 Forward+ 共用天空辐射图和普通雾的着色函数。按场景标志分别处理环境漫反射、天空镜面反射、二维/数组布局、粗糙度与曝光。用反深度恢复视空间位置，在 HDR 阶段施加普通雾并保留 alpha。天空背景、后续透明绘制和前向预着色像素各按原有语义受雾一次。[共享着色代码](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_environment_inc.glsl) |
| 混合不透明 | 保留原颜色绘制顺序与硬件深度判定。五个 GBuffer 附件中，模型 1 写标准材质，模型 2 在原材质中完成前向着色，把含雾 HDR RGBA 写入第 0 个附件；全屏光照遇到模型 2 直接取该值。模型 0 保留背景。这省去了提案中额外的 R8 归属纹理和一整次几何重放。重复实例只有在颜色 pass 掩码相同时才合批，避免切镜或动静转换时一个实例归入另外一个实例的队列。[几何准备与提交](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [材质变体](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp) |
| 速度与时域 | 原生 TAA 按需使用第六个速度附件，保留几何顺序和等深胜者。普通 Deferred 与 vendor 超分仍使用五个材质附件。DLSS 等时域放大器保留引擎原来的动态前向颜色＋速度队列，每个物体的颜色只画一次。草、河的前帧顶点使用前相机/时间与实例变换。静止地形按最终世界表面重投影，压实槽号不充当跨帧身份。地形高度编辑通知相关视口作废历史，常规选瓦片不触发整图重置。实际提交外部间接地形遇到冷 PSO 时等待着色管线就绪，Deferred 提交前预检仍能异步回退。[几何与速度编码](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [TAA 历史](../servers/rendering/renderer_rd/effects/taa.cpp) · [地形变更通知](../modules/terrain_3d/terrain_3d.cpp) |

项目保持 `forward_plus` 渲染器。在 `[rendering]` 中将 `renderer/forward_plus/opaque_shading` 设为 `1` 并重启即可请求 Deferred，默认值 `0` 使用 Forward+。诊断同时看 `Deferred GBuffer`、`Deferred Lighting`、`Deferred Opaque End` 三个 GPU 标记。体积雾、MSAA、多视图、未接入的屏幕空间效果和需要特殊深度/模板语义的材质仍按视图回退。[测试入口与命令](../samples/deferred-benchmark/README.md)

## 《金岬荒境》原画质帧时

Windows，RTX 2070 SUPER，驱动 591.59。四个定点镜头外加沿地面行走 16 米的移动段。原工程包含 16 个地形区域，按临时副本运行，Auto 实际启用 NVIDIA DLSS SR，内部 960×540、输出 1440×810。两条管线共用二进制，关闭垂直同步和帧率上限。每机位预热 90 帧后采集 120 帧，四轮交替运行顺序，每个后端、每条路径各采集 2,400 帧。另跑两轮 Forward+ 对照估计本机短期波动。每轮先对五个等长机位的全部帧求分位数，再取四轮的中位数。

| 后端及模式 | 视口 GPU P50 / P95（ms） | 墙钟整帧 P50 / P95（ms） | CPU P50 / P95（ms） |
| --- | ---: | ---: | ---: |
| D3D12 Forward+ | 5.706 / 7.502 | 6.221 / 8.094 | 0.743 / 1.056 |
| D3D12 Deferred | 5.656 / 7.225 | 6.233 / 7.838 | 0.766 / 1.074 |
| Vulkan Forward+ | 6.099 / 8.452 | 9.188 / 11.712 | 0.714 / 1.012 |
| Vulkan Deferred | 5.949 / 8.286 | 9.027 / 11.612 | 0.685 / 1.033 |

D3D12 的 GPU P95 减少 0.277 ms（3.7%），四轮中 4 轮 Deferred 的 GPU P95 更低。墙钟 P95 减少 0.257 ms，超出此次同路径墙钟波动。CPU P95 增加 0.018 ms。两轮 Forward+ 自身的 GPU / 墙钟 P95 差分别为 0.052 / 0.109 ms。

Vulkan 的 GPU P95 减少 0.166 ms（2.0%），四轮中 3 轮 Deferred 的 GPU P95 更低。墙钟 P95 减少 0.100 ms，低于同路径波动，整帧收益按持平解读。CPU P95 增加 0.021 ms。两轮 Forward+ 自身的 GPU / 墙钟 P95 差分别为 0.008 / 0.138 ms。

墙钟来自主循环，GPU 为设备测得的整视口时间，CPU 为视口渲染加帧准备。三者可能重叠。画面回读和逐阶段时间戳各用独立进程，性能分布保留全部预热后样本。冷启动及各次路径变更另保存在引擎日志。[四轮对照](../data-collection/issue2251-deferred-gilded-march/original-performance.json) · [Forward+ 重复](../data-collection/issue2251-deferred-gilded-march/forward-noise.json) · `timing-and-route-logs.zip`（采集原件）

| 机位 | D3D12 GPU P95，Forward+ → Deferred（ms） | Vulkan GPU P95，Forward+ → Deferred（ms） | D3D12 / Vulkan 墙钟 P95 变化（ms，负为改善） |
| --- | ---: | ---: | ---: |
| south | 7.165 → 6.970 | 8.479 → 8.206 | -0.203 / -0.217 |
| overview | 3.838 → 3.225 | 4.107 → 3.519 | -0.701 / -0.749 |
| crossing | 6.114 → 5.971 | 6.407 → 6.093 | -0.173 / -0.424 |
| keep | 6.048 → 5.881 | 6.917 → 6.746 | -0.068 / -0.209 |
| walk | 8.100 → 7.761 | 8.587 → 8.801 | -0.338 / +0.058 |

Vulkan 的 walk 在首批四轮中，GPU P50 从 7.990 降至 7.801 ms，但 P95 从 8.587 升至 8.801 ms。为核对尾帧，再独占 GPU 交错跑四轮完整五机位，walk 的 P95 为 Forward+ 9.570、Deferred 8.594 ms，四轮中 4 轮 Deferred 更低。两个批次分开列出。[Vulkan 重复批次](../data-collection/issue2251-deferred-gilded-march/vulkan-walk-repeat.json)

### 1080p 灯光与地形压力测试

在 Vulkan 下构建普通网格和带间接地形的两类场景，分别改变投影太阳和局部点光数量。固定 1920×1080，每条路径各预热 450 帧、采样 300 帧，三轮交错。下表为三轮各自视口 GPU 分位数的中位，单位 ms。

| 场景 | Forward+ GPU P50 / P95 | Deferred GPU P50 / P95 | P50 降幅 |
| --- | ---: | ---: | ---: |
| 普通网格、单个投影太阳 | 0.511 / 0.515 | 0.511 / 0.517 | 0.02% |
| 普通网格、64 点光 | 3.092 / 3.644 | 2.772 / 3.424 | 10.33% |
| 间接地形、投影太阳 | 2.126 / 2.530 | 1.351 / 1.624 | 36.48% |
| 间接地形、投影太阳和 64 点光 | 8.092 / 9.223 | 4.735 / 5.793 | 41.49% |

另以 320×180 逐盏打开 64 个点光，两个路径均测到全部 64 盏对接收区的贡献。地形组合的非边缘 HDR 相对误差 P95 为 0.096%，阴影和地形投影作用区的交并比分别为 1.000 和 1.000。[逐灯检查](../data-collection/issue2251-deferred-gilded-march/omnis-capture.json) · [地形与阴影消融](../data-collection/issue2251-deferred-gilded-march/combined-capture.json) · [单太阳计时](../data-collection/issue2251-deferred-gilded-march/sun-timing.json) · [64 点光计时](../data-collection/issue2251-deferred-gilded-march/omnis-timing.json) · [地形组合计时](../data-collection/issue2251-deferred-gilded-march/combined-timing.json)

## 定位与优化

初版材质和绘制管线预检会按实例重复查询顶点数组与 PSO。最终实现并行排入冷 PSO、在当帧复用相同的顶点数组和管线查询，并限制临时数组预留。缓存生命周期为当前渲染帧。逐阶段 GPU 标记另测每机位 60 帧，同时记录 CPU 录制与 GPU 执行时间。

| D3D12 绘制预检 CPU 中位数（µs） | south | overview | crossing | keep | walk |
| --- | ---: | ---: | ---: | ---: |
| 优化前构建 | 27.0 | 32.5 | 23.0 | 13.0 | 27.5 |
| 加入当帧复用后的构建 | 26.5 | 26.0 | 14.0 | 11.0 | 23.5 |
| 交付构建 | 31.5 | 29.0 | 27.0 | 10.0 | 32.5 |

三个构建按同一机位、同一设备、同一预热及采样长度测量。引入当帧复用后，预检中位数在首轮对照中下降；交付构建个别机位超过早期样本，CPU 收益仍取决于镜头和运行波动。整帧成本还包含阴影、地形、动态颜色＋速度、厂商超分与显示。[优化前阶段](../data-collection/issue2251-deferred-gilded-march/preoptimization-stage-times.json) · `solar-optimization.zip`（采集原件） · [交付阶段](../data-collection/issue2251-deferred-gilded-march/phases-timing.json)

| walk，独立阶段诊断 | 不透明至动态队列结束 GPU P50 / P95（ms） | 动态队列至 POST_OPAQUE GPU P50 / P95（ms） |
| --- | ---: | ---: |
| D3D12 Forward+ | 2.385 / 2.886 | 1.523 / 1.910 |
| D3D12 Deferred | 2.227 / 2.668 | 1.533 / 1.981 |
| Vulkan Forward+ | 3.016 / 3.598 | 2.123 / 2.661 |
| Vulkan Deferred | 2.779 / 3.307 | 2.125 / 2.619 |

厂商超分工作保留在整视口成本中。引擎周期性 GPU 摘要里，四次诊断进程各自的 Temporal Upscaling 中位数介于 1.159 至 1.478 ms。该摘要跨镜头，不能与首批 walk 的某个尾帧逐帧相加。`timing-and-route-logs.zip`（采集原件）

普通网格单太阳的成本主要来自 GBuffer 写入和全屏光照。上一个主工作区构建的中位耗时为 Forward+ 0.511、Deferred 0.514 ms。针对这个小幅退化，将通常的标准材质路径合并为一次模型判断，同时复用已经归一化的视线向量。在同一份隔离源码只更换着色器，三轮测得 Deferred 从 0.513488 降至 0.508672 ms，试验构建的 Forward+ 为 0.508528 ms。上面的压力表给出了合入主工作区后重新测得的结果。`solar-optimization.zip`（采集原件）

## 实际画面、混合材质与时域

| 五个机位中最差值 | D3D12 | Vulkan |
| --- | ---: | ---: |
| 原项目 DLSS，非边缘 HDR 相对误差 P95 | 0.168% | 0.170% |
| 原项目 DLSS，Alpha 不相等像素数（五机位总和） | 0 | 0 |
| 原项目 DLSS，行走三帧的显示差值变化 RMS（8 位色阶） | 0.433 | 0.440 |
| 原生 1440×810 TAA，非边缘 HDR 相对误差 P95 | 0.177% | 0.178% |
| 原生 1440×810 TAA，Alpha 不相等像素数（五机位总和） | 0 | 0 |
| 原生 1440×810 TAA，行走三帧的显示差值变化 RMS（8 位色阶） | 0.202 | 0.202 |

线性 HDR 在透明绘制后、色调映射前读取，同时保存最终显示图和每 4×4 像素采一点的材质标记。原生 TAA 每个机位均采到标准和预着色像素。原项目 DLSS 下，风动草和不透明河面经动态颜色＋速度队列绘制，GBuffer 快照早于这次提交。[原画质逐镜帧](../data-collection/issue2251-deferred-gilded-march/original-quality.json) · [原生 TAA 逐镜帧](../data-collection/issue2251-deferred-gilded-march/taa-quality.json)

![D3D12 Deferred 在《金岬荒境》行走末帧的输出](../data-collection/issue2251-deferred-gilded-march/march-walk.png)

D3D12 单独隐藏草地，4 个机位达到作用阈值。两种管线在这些机位的可见作用区交并比最低 0.99919，相对作用量误差 P95 最高 0.402%。在 overview 两条路径都没有像素达到该阈值。[消融结果](../data-collection/issue2251-deferred-gilded-march/terrain-meadow-visibility.json)

D3D12 单独隐藏地形，5 个机位达到作用阈值。两种管线在这些机位的可见作用区交并比最低 0.99945，相对作用量误差 P95 最高 0.709%。[消融结果](../data-collection/issue2251-deferred-gilded-march/terrain-meadow-visibility.json)

天空与普通雾在两后端、两种辐射图布局共通过 32 组。非边缘和边缘 HDR 相对误差 P95 最高分别为 0.0619% 和 0.1834%，作用区交并比最低 0.99846，Alpha 覆盖差为 0 像素。[汇总](../data-collection/issue2251-deferred-gilded-march/environment-results.json) · `environment-evidence.zip`（采集原件）

混合不透明在两后端各验证五组前后遮挡、共面交换绘制顺序或全预着色，逐像素最大 HDR RGB 绝对差 0.0004883，最大 Alpha 差 0。相同网格与材质的实例另测全静、全动和两种交替移动，旧版可复现的两次整视口回退已修复。显式写入片元深度的材质按设计触发整视口 Forward+。[夹具汇总](../data-collection/issue2251-deferred-gilded-march/mixed-results.json) · `mixed-evidence.zip`（采集原件）

时域夹具覆盖两后端、两条管线及原生 TAA / NVIDIA DLSS SR，共八组。Deferred 原生 TAA 的速度误差 P95 为 Vulkan 0.055、D3D12 0.069 个内部像素，DLSS 最差 0.234，门槛 0.5。实际 GPU 地形瓦片尺度从 1 切换到 2 时保持时域连续，高度编辑和切镜会重置相关历史。切镜首帧与干净参照的红通道 HDR 绝对差最大 0.0004883。冷 PSO 回归覆盖地形首帧深度、颜色及速度。修复前曾产生 8 像素速度误差。[时域专项](../data-collection/issue2251-deferred-gilded-march/temporal-results.json) · `temporal-evidence.zip`（采集原件）

八组时域夹具首次并发启动时，Vulkan Forward+ 原生 TAA 有一个进程在开始测量前崩溃，调用栈落在 NVIDIA 的 nvwgf2umx.dll。独占 GPU、使用新缓存的首次重跑通过。再用三个独立空缓存逐次复核，3/3 通过，均正常退出。崩溃原因尚未确定。[串行冷启动复核](../data-collection/issue2251-deferred-gilded-march/temporal-serial-check.json) · `temporal-serial-evidence.zip`（采集原件）

### 遮挡解除与静止画面闪烁

在 south 的相机前放置洋红色不透明四边形，保持 60 帧后隐藏。每个配置另跑无四边形的同时间步对照，以及同配置 Forward+ 重复。中心 128×128 的显示裁剪记录遮挡帧和随后 64 帧。恢复帧是遮挡区域的残差 P95 首次低于阈值、且不再越界的帧。阈值是两个 8 位色阶与 Forward+ 重复噪声加一色阶的较大值。静止区是无挡板 Forward+ 序列中时间亮度标准差 ≤1 色阶的像素。

| 后端与模式 | Forward+ / Deferred 恢复帧 | Forward+ / Deferred 静止区逐帧亮度 RMS（色阶） | 两路径对遮挡的响应差异 P95，序列最大值（色阶） |
| --- | ---: | ---: | ---: |
| D3D12 DLSS | 18 / 17 | 0.166 / 0.167 | 1.0 |
| Vulkan DLSS | 15 / 15 | 0.156 / 0.155 | 1.0 |
| D3D12 TAA | 21 / 21 | 0.294 / 0.294 | 1.0 |
| Vulkan TAA | 21 / 21 | 0.274 / 0.274 | 1.0 |

[DLSS 遮挡响应逐帧](../data-collection/issue2251-deferred-gilded-march/original-history.json) · [TAA 遮挡响应逐帧](../data-collection/issue2251-deferred-gilded-march/taa-history.json) · `disocclusion-clips.zip`（采集原件）

## 复测与适用范围

预热后的独立路径诊断在两个后端、五个机位合计确认 600/600 帧进入 Deferred。画面采集的 walk 段存在时间戳因同步读回不可见的帧，逐帧记录保留 unobserved。首次遇到新几何 PSO 时允许暂时走 Forward+。本轮硬件覆盖 NVIDIA RTX 2070 SUPER，原项目的厂商超分实际为 DLSS SR。AMD、Intel、其他厂商超分及多视图没有同等级实测。默认继续使用 Forward+。

开发分支为 `codex/deferred-2251`。本轮源码、测试入口和此文档已同步到主工作目录，构建使用独立文件名，原《金岬荒境》工程按副本测试。文档中的文件哈希可用于确认复测版本。[设备、输入及证据哈希](../data-collection/issue2251-deferred-gilded-march/manifest.json) · [测试入口](../samples/deferred-benchmark/README.md) · [当前实现框架](godot-deferred-implementation-framework-20261129.md)
