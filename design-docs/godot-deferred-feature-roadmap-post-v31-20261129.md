# Deferred v3.1 之后的功能接入路线

**v3.1 之后已依次接入 SSAO、局部反射探针与 SSR。** 下表保留最初排期时的判断。当前实现与两后端性能分别记在专项文档中。[SSAO 实测](godot-deferred-ssao-results-20261130.md) · [局部反射探针与 SSR 仲裁](godot-deferred-local-reflections-ssr.md)

| 项目 | 记录 |
| --- | --- |
| 需求 | `godot-deferred-feature-roadmap-post-v31-20261129`，类别 `type:development`，关联 [Godot Deferred 工单 #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251)。用户要求用双代理、结合 Unreal Engine 分析下一步功能。 |
| 基线 | Godot 主工作区 `aab89dc65247` 加本地改动。v3.1 编辑器 SHA-256 前缀 `226410c2`。本轮逐项核对发布清单列出的 29 个源文件，当前内容全部匹配。UE 本地源码为 5.8.0、`04cc39a45f54`。[发布清单](../data-collection/issue2251-deferred-gilded-march/manifest.json) · `Engine/Build/Build.version` |
| 交付 | 本文给出候选顺序、实施切片和放行条件。数值来自上一轮留存的测量。本轮进行了源码、资产、结果文件核对与双代理评审。[当前实现框架](godot-deferred-implementation-framework-20261129.md) · [v3.1 实施与实测](godot-deferred-gilded-march-implementation-20261129.md) · [上一版详细设计](godot-deferred-next-integration-20261129.md) |

## 哪些需求已经满足

- 当前路径已有标准不透明 GBuffer、同序前向预着色材质、方向光和点光/聚光及支持的阴影、间接 GPU 地形、天空漫反射与镜面、普通雾、运动矢量、原生 TAA 和已实测的 DLSS SR。透明保留原颜色队列。原生 TAA 可有第六个速度附件；厂商超分下部分动态不透明物体在延迟光照之后写颜色和速度。单看 GBuffer 不能判定这些动态物体缺失。[实现框架](godot-deferred-implementation-framework-20261129.md) · [混合与时域实测](godot-deferred-gilded-march-implementation-20261129.md)
- 《金岬荒境》两后端、五机位的预热后独立诊断共 600/600 帧进入 Deferred。RTX 2070 SUPER 上，原画质 D3D12 的整帧墙钟 P95 从 8.094 到 7.838 ms，Vulkan 从 11.712 到 11.612 ms，后者小于同路径的 0.138 ms 波动。1080p Vulkan 地形、投影太阳与 64 点光的视口 GPU P50 从 8.092 到 4.735 ms；普通网格单太阳约 0.511 ms，两路持平。多灯收益和移动段尾帧要分开判断。[实景分位数](../data-collection/issue2251-deferred-gilded-march/original-performance.json) · [同路径噪声](../data-collection/issue2251-deferred-gilded-march/forward-noise.json) · [移动段加测](../data-collection/issue2251-deferred-gilded-march/vulkan-walk-repeat.json) · [组合灯光测量](../data-collection/issue2251-deferred-gilded-march/combined-timing.json)
- 主代理扫描了原始 March 工程的 `.tscn/.tres/.gd/.godot` 文本，排除 `.godot/` 导入缓存，共 6 个文件、1 个手写场景。关卡明示开启普通雾；未检出直接声明的贴花、局部反射探针，或显式开启 SSAO、SSR、SSIL、SDFGI、体积雾的配置。动态加载、二进制资源、其他镜头和其他产品关卡仍要靠运行时采样。当前证据支持把这些功能列为扩展候选，无法把任何一项列为该已测路线的缺陷。[原始关卡（主线版本）](../samples/gilded-march/March.tscn) · [项目画质配置（主线版本）](../samples/gilded-march/project.godot)

## 从 UE 借鉴什么

| UE 5.8 源码中的分工 | 对本引擎的决定 |
| --- | --- |
| 主视图在 `DeferredShadingRenderer.cpp` 2856、2948、3087 分别可调度 Base Pass 前组合、Base Pass、光照前贴花。`CompositionLighting.cpp` 628–645 区分光照前贴花、发光等阶段，并显式考虑 AO 对法线的依赖。 | 先决定贴花应改变哪些材质输入，再选择写入点。Godot 已有簇、图集和接收层语义，首版沿用材质片元中的混合。独立 DBuffer 会增加纹理读写和一个生产阶段，另用证据立项。`Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp` · `Engine/Source/Runtime/Renderer/Private/CompositionLighting/CompositionLighting.cpp` · [Epic 对两种贴花路径的说明](https://dev.epicgames.com/documentation/en-us/unreal-engine/decal-materials-in-unreal-engine) |
| 同一主调度中，间接光/AO、直接光、环境反射和雾各有条件调用。`IndirectLightRendering.cpp` 分别实现漫反射间接光和环境镜面，并能调用屏幕空间反射。 | 拆出 AO、环境镜面、SSR 命中与缺失时的贡献归属。Godot 的屏幕效果生产发生在不透明颜色之前，接入应服从本地资源实际写入顺序。`Engine/Source/Runtime/Renderer/Private/IndirectLightRendering.cpp` · `Engine/Source/Runtime/Renderer/Private/ScreenSpaceRayTracing.cpp` · [Godot 帧调度](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) |
| UE 独立分类带 Light Function 的灯，管理光照函数图集；体积雾生产和最终雾合成也可分开调度。 | 将投影纹理、面积光和体积雾分别验收，给普通点光继续保留快路径。Godot 的投影纹理、LTC 和雾体积已有 Forward+ 生产者，可以核对两路采样相同资源。`Engine/Source/Runtime/Renderer/Private/LightRendering.cpp` · `Engine/Source/Runtime/Renderer/Private/LightFunctionAtlas.cpp` · `Engine/Source/Runtime/Renderer/Private/VolumetricFog.cpp` |

## 先处理回退观测

`GetDeferredViewFallback` 把可见贴花和反射探针合为一个原因，`_render_scene` 又将屏幕效果、独立镜面和 GI 合并，`PrepareDeferredDraws` 会在首个不安全实例处返回。已有日志在路径或原因改变时输出，适合定位单次切换，不能直接统计每个功能损失了多少帧。[视图与逐绘制检查](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

建议让诊断输出每次请求的视图、后端、有效超分、冷暖、实际路径、首个阻断原因，以及可以安全读取的各项状态：已命中、已检查未命中、未检查。区分主相机、探针捕获和其他视口。上游短路后不为补统计分配图集、编译 PSO 或同步读回。用时间戳区分已观察路径和缺失样本；有材质标记采样时附上模型 0/1/2 与独立动态队列，记录采样步长。

冻结 March 五段和下一个实际要交付的关卡/镜头。按视图提交统计独占阻断、共同阻断、未知和帧时，记录使用灯或效果的对象在画面里的可见作用。**例如 100 帧中若 90 帧同时被贴花和探针拦住，单独打通贴花只能把剩余至多 10 帧列为可解候选。** 关闭效果得到的差分用于确定视觉贡献；只有保持效果开启、移除该项阻断并观察到真实 Deferred 标记时，才计为已解锁。没有目标资产时，以下夹具提供兼容性证据，生产需求排序继续保留条件。[可复用的关卡采集器](../samples/deferred-benchmark/run_march_trial.py)

## 候选功能与最小接入范围

| 功能 | 何时优先 | 第一版做到哪里 |
| --- | --- | --- |
| **屏幕空间环境遮蔽（SSAO）** | 已排首项，以墙角、物体触地及开启效果的实景副本验收 | 复用已有预通道与 AO 图，接通三条颜色路径 |
| **簇贴花** | 排在 SSAO 之后，以路面标线、墙污、弹痕等场景验证 | 在标准材质写 GBuffer 前使用现有贴花混合；同一像素只应用一次 |
| **局部反射探针** | 室内金属、由室内走向室外或局部环境光是主要缺口 | 先接主相机采样已发布图集，捕获视图沿用 Forward+ |
| **屏幕空间反射（SSR）及间接光（SSIL）** | 屏幕中动态倒影，或漫反射颜色传递，有对应画面要求 | 分开实现、分开验收。SSR 可先用天空验证 miss；使用探针的目标场景再验探针组合 |
| **投影纹理灯、面积灯、体积雾** | 投影灯纹理、面光高光或空间雾体本身是美术交付项 | 三个独立切片。只解锁对应灯型、资源和视图组合 |
| **变形角色、烘焙资产、MultiMesh GPU LOD／GPUScene** | 角色或烘焙物体是首个整视口阻断，或实测瓶颈是三角形、实例提交或剔除 | 按几何正确性或性能问题分别立项；地形已支持的间接绘制继续作对照 |

### 1. SSAO：先有法线和深度，再有遮蔽结果

当前 Godot 会为 SSAO 强制深度预通道、准备法线/粗糙度，并在 `_pre_opaque_render` 中生成 AO。标准 Deferred 应在全屏光照时，用同一张单通道 AO 图与材质 AO 取较小值，并复用 `ssao_light_affect`、`ssao_ao_affect` 对直接光影响量的混合。模型 2 在预着色时应用，厂商超分的动态物体在原颜色＋速度队列应用。普通点光与完整光簇两种光照变体都要覆盖。可先把相应计算抽成着色器共享函数。用 GBuffer 向同帧预通道提供数据会造成先后依赖倒置。[AO 生成及门禁](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [Forward+ AO、镜面遮蔽与多次反弹](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [Deferred 光照消费端](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

**放行样例。** 保存预通道深度/法线、AO、中性参照及线性 HDR。接缝、平面、近远裁面、粗糙金属、几何遮挡边缘分别测；材质 AO 与光照影响系数交叉取 0/1。检查 alpha scissor、开启 alpha 深度预通道的材质、普通透明玻璃、两种 GPU 地形、暗环境、bent normal 预着色材质和关闭环境光的材质。颜色接收遮蔽与向预通道提供遮挡是两件事，透明按 Forward+ 的相同配置比较。若某类几何在两种路径的共享输入中均缺失，单列原有覆盖限制。

### 2. 贴花：复用材质阶段，保护混合顺序

`scene_forward_clustered.glsl` 1529 处现在排除了标准 `MODE_RENDER_GBUFFER` 的贴花块，1666 处才把材质写入附件。可在粗糙度限制与 GBuffer 编码之前，复用已有簇遍历、接收层、线性/色彩图集、衰减与导数采样。保留单独编码的几何法线供阴影偏置使用。预着色模型 2、独立动态颜色队列和透明材质继续沿它们原有的着色点应用贴花。首版不增加颜色附件；内置 Terrain3D 与调用方直接注册顶点/命令缓冲的地形分别验证。后者的材质、接收层或布局未通过时，保留相应组合回退。[几何材质和 GBuffer 编码](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [场景资源绑定及预检](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

**放行样例。** 用跨过 32 个簇索引的重叠贴花，其中两张颜色混合不满足交换律。分别交换创建顺序，与同顺序 Forward+ 比最终像素。加测接收层排除、斜角 mip、模型 1/2 共面、动态草、地形及投影偏置。源码中 normal/ORM 混合位于有效 albedo 矩形分支内，emission 可以单独生效；这两种资产不能共用一个预期值。无贴花镜头单测旧快路径成本。若独立 DBuffer 能解决已证实的混合限制或成本，再与现有五附件方案配对测量。[Forward+ 贴花语义](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

### 3. 局部反射探针：先解决主视图消费

将门禁拆为“捕获视图”和“主视图有可见探针”。标准 Deferred 光照重建位置，按已有簇顺序、实例层、盒投影、有效粗糙度 mip、曝光、强度和淡入距离，分别累计环境漫反射和镜面权重。保留各自未被覆盖的天空贡献，只有两路都饱和才能提前结束。模型 2 和动态颜色沿用原材质计算。沿用 Forward+ 本帧已发布的探针数据与 atlas，首捕获、槽位更新、驱逐复用按实际可读资源处理。捕获本身保留前向路径，单独计数。[Godot 探针采样函数](../servers/rendering/renderer_rd/shaders/scene_forward_lights_inc.glsl) · [簇顺序与天空剩余权重](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [Epic 对反射捕获与 SSR 的区分](https://dev.epicgames.com/documentation/unreal-engine/reflections-environment-in-unreal-engine)

**放行样例。** 同场景放两个异色探针，相机穿越盒边缘与重叠区。测试 ambient 禁用、环境与指定颜色三种模式，独立改变强度、层、粗糙度及零淡入距离；在捕获更新和图集槽复用时逐帧对照。探针存在、图集可读、主视图像素确实收到贡献，需要分别留证。

### 4. SSR 和 SSIL：共享历史基础设施，各自验证合成

本地 `_process_ssr` 读取深度、法线/粗糙度和对应帧历史，预不透明阶段已生成 SSR 结果；末尾在透明绘制后、POST_TRANSPARENT 合成器回调前复制给下一帧。标准 Deferred 应在间接镜面项上按预乘 alpha 混合当前 SSR 结果，保留 miss 的环境贡献，以及 resolve 模式、mip 和 0.6–0.7 粗糙度过渡。模型 2 和独立动态颜色按原材质应用一次。**先前设计中的“镜面贡献”是合成时的光照分量。当前源码用 SSS 或合成器请求触发独立镜面附件，接 SSR 没有强制增设该附件的依赖。** SSIL 则按其颜色和 alpha 改变环境漫反射，独立处理上帧投影/变换与资源失效。[本地 SSR/SSIL 调度和历史复制](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [SSR 与 SSIL 的两处材质合成](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

**放行样例。** 取亮物入屏、离屏、被遮挡及恢复，测试完整/半分辨率、resolve 开关、粗糙度渐变、切镜、尺寸变更及两个独立视口。分别记录命中权重、未命中采样来源、有效历史和最终 HDR。透明背景下 Forward+ 自行禁用 SSR 的组合记为“请求开启、实际关闭”。SSIL 使用彩色墙面对中性接收面的染色夹具，另测尺度变化、遮挡和残影。两种效果都需和单独的 Forward+ 历史抖动对照。

### 5. 灯型与体积雾：按内容独立排期

- **点光/聚光投影纹理。** Forward+ 已有投影图集与两类投影采样。当前 Deferred 给通用局部灯函数传入的视空间位置导数为零，有 mip 的投影纹理依赖这些导数。首版应恢复同表面可验证的采样足迹，薄面、深度跳变处按受支持的组合处理。对照斜投图案、近远 mip、层、图集更换与投影加阴影；同时复测零投影的 64 灯快路径。[本地通用灯光函数](../servers/rendering/renderer_rd/shaders/scene_forward_lights_inc.glsl) · [Deferred 调用点](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)
- **面积灯。** 为面积灯簇增加遍历与绑定，复用已有 LTC 面积积分、查找表、专用面积灯图集，以及 Forward+ 对支持的阴影/纹理组合的规则。以粗糙度梯度上的高光宽度、不同灯尺寸、层与接收面背侧作对照。普通 Omni/Spot 的简化分支继续独立计时。[Godot 面积灯求值](../servers/rendering/renderer_rd/shaders/scene_forward_lights_inc.glsl) · `Engine/Shaders/Private/RectLight.ush`
- **体积雾。** Godot 已有雾体素网格、光照注入、历史和采样器。先接标准 Deferred 的雾体积消费，把散射和透射按原规则与普通雾组合；模型 2 储存已雾化的 HDR，天空与透明各走既有合成位置。测试 legacy/modern 两种混合、雾体前后边界、体积灯光、透明轮廓、切镜、分辨率重建和 HDR alpha。若目标是山谷雾束或室内光柱，这项可排在反射之前。[雾生产者](../servers/rendering/renderer_rd/environment/fog.cpp) · [现有体积雾采样和组合](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

### 6. 角色、烘焙与几何提交：先辨别是哪一种瓶颈

**角色与特殊材质。** `PrepareDeferredDraws` 只检查实际属于该颜色通道的实例。无时域、原生 TAA、厂商超分要分别测：同一个动态角色可能在标准 GBuffer、模型 2、原动态前向队列之间有不同归属，也可能因变形实例、叠加材质或 next pass 触发整视图回退。特殊高光/自定义光照若已由模型 2 正确输出，可以先保留。首个角色切片用根节点静止、只动骨骼或表情的模型，检查首次出现、重生、暂停、重新播放、剪影、阴影和透明头发；按关节标记点看前后帧投影及速度。能否绘制、时域是否正确、能否节省前向工作须分别证明。[材质资格判定](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp) · [颜色队列与变形实例门禁](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · `Engine/Source/Runtime/Renderer/Private/VelocityRendering.cpp`

**烘焙光照。** 如果室内烘焙网格是独占阻断，先验证以模型 2 运行原烘焙材质能否保住同视图的其他 Deferred 绘制。需要真正传入 lightmap 管线变体、图集、每实例 UV2 变换与切片、曝光及镜面特化。SH capture 使用另一套输入，单独验收；烘焙阴影遮罩要测 ONLY、REPLACE、OVERLAY 和距离渐变。只有统计证明预着色占比过高，才评估编码烘焙间接光的新布局。[实例门禁与 PSO 键](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [光图、SH 与阴影遮罩着色](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

**通用 MultiMesh GPU LOD 和 GPUScene。** `RenderForwardClustered` 构造时在 6556–6566 附近，仅在单精度桌面后端且未请求 Deferred 时读取相应开关；请求 Deferred 后，即使某帧回到 Forward+，也不会为该帧重新开启。已验收的 Terrain3D 间接瓦片有独立入口。若目标路线受顶点/三角形数限制，先移植通用 MultiMesh 的逐实例选级、索引与实例行映射；若受 CPU 提交限制，再评估 GPUScene 批处理或常驻实例数据；只有遮挡节省足以覆盖建层级深度图与剔除成本时才加 HZB。依照 UE 的实例数据与绘制命令分工，显式约定每视图源实例身份、间接参数和历史生命周期。[开关与绘制](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · `MultiMeshLOD.cpp`（原分析时的本地候选） · `Engine/Source/Runtime/Renderer/Private/GPUScene.cpp` · `Engine/Source/Runtime/Renderer/Private/InstanceCulling/InstanceCullingContext.cpp`

复用 135 个异色实例、2 个 surface、3 级 LOD 的现有夹具，在 Deferred 同时核对颜色、预深度、速度所用的源行；阴影视图按其相机独立选级。增加非均匀缩放、可见前缀、开门后重新可见及双视口。现有 Forward+ LOD 合成测试显示混合距离时可省 GPU；March 的 Bilinear GPUScene 测试虽减少 draw，五段均未多裁掉实例。两份结果各自有适用场景，不能代替 Deferred 上的交叉配置测量。`README.md`（采集原件） · `README.md`（采集原件） · `README.md`（采集原件）

## 哪些功能需单独立项

| 候选 | 立项触发条件与必须解决的输入 |
| --- | --- |
| 次表面散射（SSS）、合成器独立镜面 | 皮肤或合成器确实需要跨像素扩散或独立光照输出。当前 Forward+ 会在漫反射 alpha 存带符号的散射强度、镜面 alpha 存金属度，再合成镜面；模型 2 的最终 HDR 单色无法重建这些输入。以皮肤接缝、前景遮挡和透明背景有效配置验收。[着色输出](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [镜面合并](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) |
| VoxelGI、SDFGI，更远期的 Lumen 类动态 GI | 先找到静态烘焙、探针和 SSIL 无法交付的动态间接光目标。先评估本引擎既有 GI 的资源、探针/体素更新、遮挡变化、曝光和 CPU/GPU 预算，再决定接入哪种主视图消费。Lumen 的屏幕探针收集与反射是独立系统，需单列资源和平台预算。[Godot GI](../servers/rendering/renderer_rd/environment/gi.cpp) · `Engine/Source/Runtime/Renderer/Private/Lumen/LumenScreenProbeGather.cpp` |
| 大规模阴影、Virtual Shadow Maps | 现有方向光级联、局部灯阴影和支持的接触阴影已经工作。只有投影灯数量、图集容量、更新时间或画质误差成为实测瓶颈，才比较已有阴影缓存优化与虚拟分页方案。记录页需求、失效/重画、动态投影物和显存峰值。[当前阴影验收](godot-deferred-shadows-terrain-20261129.md) · `Engine/Source/Runtime/Renderer/Private/VirtualShadowMaps/VirtualShadowMapCacheManager.cpp` |
| 多模型 GBuffer、Substrate 类材质 | 只有现有模型 2 在目标内容产生大量已证实的重复或过高着色成本，且某类材质可用紧凑参数表达时，才增加材质模型。先统计受影响像素、带宽、着色器变体和模式 1 回归，再决定是否扩展附件。[当前附件布局](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp) · `Engine/Source/Runtime/Renderer/Private/Substrate/Substrate.cpp` |
| XR 多视图、MSAA、VRS | 有对应的出货平台和硬性画质目标再立项。两个独立 Viewport 可以验证资源隔离；立体多视图另验每眼层、投影和历史。MSAA 另验每样本材质归属、边界与 resolve，VRS 另验着色率、导数和屏幕效果。当前普通 Deferred 需 5 个颜色附件，原生 TAA 的速度变体需 6 个，需逐设备核对格式及带宽。[设备与纹理创建](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp) |

## 验收与改判

1. **兼容性。** 每个候选先在 D3D12、Vulkan 各跑 Forward+ 与 Deferred，保证有效画质、内部/输出尺寸、曝光、轨迹、动画、时域模式、资源代次一致。用 Forward+ 效果开/关产生非空作用区，再比较两条路径的作用差。可沿用首轮参考线：作用区 IoU ≥0.95，非边缘有效区相对作用误差 P95 ≤2%。冻结每项自己的可见信号下限、边缘误差、近零绝对误差和 alpha/几何覆盖约束。没有有效作用的样本只证明零贡献对照；无法观察路径的样本记未知。同帧有标准、预着色、动态物体的样例必测。涉及运动时，可信内点速度误差 P95 参考 ≤0.5 个内部像素；遮挡解除另量恢复帧及静止区闪烁 RMS。[既有画质与时域测量口径](godot-deferred-gilded-march-implementation-20261129.md)
2. **收益及代价。** 固定构建和场景，以至少四轮交错 A/B 配同路径 A/A，分别报告 CPU、视口 GPU、墙钟 P50/P95，以及每机位、每轮次的方向和波动。正式计时关掉截图、同步回读和全量探针；独立诊断覆盖首见 PSO、冷启动、资源重建和回退，保留并报告失败。区分“新增功能相对禁用该特性的成本”和“同样启用特性时 Deferred 相对 Forward+ 的成本”。另记临时纹理峰值与带宽。当前五个材质附件的格式合计约 32 字节/像素，1920×1080 单采样名义容量约 63.3 MiB，未含深度、速度、对齐或压缩。评估新增常驻附件时应量实际设备占用；这项估算不能当作 GPU 时间。[附件格式](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp) · [已有复测入口](../samples/deferred-benchmark/README.md)
3. **发布资格。** 能正确显示一个效果、能在目标关卡可靠提速、可以对所有玩家默认开启，各自作决定。分机位结果方向摇摆或差值在同路径噪声内，结论记为持平或不确定。重要路线出现可复现的尾帧退化，保留该组合实验开关并定位阶段。既有实测覆盖 RTX 2070 SUPER；扩到 AMD、Intel、其他超分提供方或设备能力时按目标配置补测。保持 Forward+ 默认与故障回退，避免单张显卡或单个压力场景决定默认值。

**能改变先后顺序的证据**包括：一个即将交付的真实镜头有明确美术需求且该项能独立解锁视图；两个常常共存的门禁必须一起移除才产生价值；或 CPU 提交、几何量、阴影页面更新等被测到是限制因素。遇到第一种情况优先该功能，第二种按组合估算，第三种转入对应性能专项。本次已明确先接 SSAO，随首版一并验证回退与性能；簇贴花是其后的候选。下方十轮记录保留当时的讨论顺序。

## 十轮仲裁记录

提案人为 `gpt-6.2-sol`，评审人为 `gpt-6.2-astra`。主代理负责交接和独立源码核对。下列每一轮均完成提案、评审与原提案人的回应；第十轮收敛于验收方法。

| 轮次与议题 | Astra 的判断及依据 | Sol 的修改或保留理由 | 未决项 |
| --- | --- | --- | --- |
| 1 · 优先级 | 暖态 600/600 已接管；尚无证据说明 March 需要贴花 | 贴花降为首个兼容性验证候选，实际交付按内容排序 | 目标关卡/美术镜头 |
| 2 · 回退观测 | 上游短路后为列举原因编译 PSO 会改变被测行为 | 只读取现成事实，首因与已知共因分列，未检查记未知；按视图提交计数 | 各门禁独占占比 |
| 3 · 贴花 | 跨 32 项簇掩码、重叠顺序和单独 emission 是反例 | 增加顺序、接收层、无 albedo 的 normal/ORM、导数及无贴花回归 | 直接注册地形接收契约 |
| 4 · SSAO | 单通道 AO 无法还原 bent normal；透明接收光照不同于贡献预深度 | 增加 AO 中间图和 HDR 双检，逐一测三条颜色路径、alpha 类型和光照影响 | 真实遮挡输入覆盖 |
| 5 · 局部探针 | 片元可见一个探针时，该槽未必已经发布；环境和镜面权重会分别饱和 | 主视图消费与 capture 分开，测旧槽、异色槽重用、缺省及混合边界 | 动态更新同帧可用性 |
| 6 · SSR／SSIL | 当前 SSR 在不透明前准备，半分辨率、预乘权重和帧末历史决定结果 | 修正对独立镜面附件的依赖判断，补粗糙度渐隐、透明背景 effective-off、切镜与历史 | 两种效果分别验收 |
| 7 · 灯与雾 | 投影纹理的零梯度、深度边缘和两套雾混合都可能造成仅局部可见的误差 | 投影灯、面积灯、雾分开；采样足迹不可靠处保守降级，检查透明与预着色 | 资产需求和每项净成本 |
| 8 · 角色与 GPU 几何 | 动态颜色队列可绕过该次不透明预检；构造阶段已将通用 GPU LOD 与 Deferred 排他 | 角色增加根不动的骨骼动画；LOD 验源实例身份，HZB 验解除遮挡，按实际瓶颈择项 | 动画实例、顶点或提交瓶颈 |
| 9 · 烘焙与平台 | SH capture 不等同光图；SSS 的强度和镜面数据无法从最终颜色拆回 | 将变体、UV2/实例切片、阴影遮罩和扩散边界纳入验证，平台按每眼/每样本独立验收 | 烘焙、皮肤或 XR 产品目标 |
| 10 · 发布决策 | 空 ROI 的一致和噪声内的快慢都可能误判 | 冻结 Forward+ 非空作用区，近零与未知单列，兼容、性能、默认资格分别签字 | 后续实测与跨设备覆盖 |
