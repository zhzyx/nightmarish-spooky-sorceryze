# 桌面 Deferred 下一阶段接入方案

**裁决：先在《金岬荒境》原有画质下打通天空镜面反射和普通雾，再让地形与特殊不透明材质同帧共存，最后接入运动矢量与现有时域放大器。** 三项可分开验证，原画质的放行条件是三项同时工作。默认 Forward+ 仍作为画质与性能对照。若原画质长镜头首先暴露几何缺失或仅在运动时出错，按下文诊断先修对应阶段。

| 项目 | 范围 |
| --- | --- |
| 设计 ID / 类别 | `godot-deferred-next-integration-20261129` · `type:development` 技术方案。需求是结合 Unreal 源码和上一版工作细化接入与验收。 |
| 关联基础 | [既有实现工单 #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251) · [当前实现框架](godot-deferred-implementation-framework-20261129.md) · [上次画质与性能验收](godot-deferred-shadows-terrain-20261129.md)。下文描述的增量尚待实施和测量。 |
| 核对基线 | 本机 UE 5.8.0 `04cc39a45f54`。Godot 主工作区 `aab89dc65247` 加本地改动。已验收二进制的构建基线、哈希与设备另见[机器记录](../data-collection/issue2251-deferred-shadows-terrain/results.json)。 |
| 本次范围 | 桌面单视图、单采样。功能目标覆盖 Vulkan 和 D3D12。硬件、驱动、实际执行的超分实现各自记账。时域、混合或环境功能未通过的组合继续选既有路径。 |

## 1. 哪些证据决定了优先级

- **UE 给出了可查的通道边界。** 本机 `FDeferredShadingSceneRenderer::Render` 的主视图可定位到 Base Pass（2948）、光照前贴花（3087）、可选不透明速度（3263）、天空与反射（3376）、雾（3503）及透明（3691）。这些是条件调用位置。Godot 可借鉴各通道的输入输出，保留自己的天空、阴影图集、光簇和透明顺序。UE 的灯光分类解释了为何应保留我们现有的普通点光快速分支。`Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp` · `Engine/Source/Runtime/Renderer/Private/LightRendering.cpp` · `Engine/Source/Runtime/Renderer/Private/VelocityRendering.cpp`
- **关卡已经用到了三个独立的回退条件。** `March.tscn` 选择常量环境漫反射、天空镜面反射和普通雾，雾密度 0.00026，空中透视 0.27，天空受雾比例 0.22。草地由 MultiMesh 提交，顶点同时读取时间、主相机位置和高度/密度纹理，片元写 `BACKLIGHT`。河面使用随时间形变的**不透明**着色器。普通透明玻璃需用独立夹具覆盖。项目配置是 Auto、比例约 2/3，已有两后端记录显示实际选择 DLSS SR。[关卡环境（主线版本）](../samples/gilded-march/March.tscn) · `meadow.gdshader` · `river.gdshader` · `README.md`（采集原件）
- **已有数字只覆盖原来的负载。** RTX 2070 SUPER、Vulkan、1080p，地形＋投影太阳＋64 点光的完整视口 GPU P50 为 Forward+ 8.213 ms、Deferred 4.956 ms。普通网格＋投影太阳为 0.510 和 0.509 ms。前者适合保护多光源收益，后者适合发现新增固定开销。关卡原画质能命中多少 Deferred、混合通道的净成本，尚无本方案的实测值。[既有逐项结果](../data-collection/issue2251-deferred-shadows-terrain/results.json)

## 2. 三个里程碑与代码落点

### M1 · 天空反射与普通雾

**数据。** 在现有天空更新完成后，由 `RenderForwardClustered` 把本帧 radiance RID、布局、采样器和相应场景 UBO 交给 `DeferredOpaqueRD::Prepare`。同时覆盖纯 Omni 和混合光照变体。更新天空资源或布局时，重新选择对应绑定与 PSO。保持已有五个 GBuffer 附件和 32 B/像素格式。未启用环境光/雾的旧变体保留原成本。所需资源无效时在绘制前回退。[资源绑定](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp) · [光照消费端](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

**算式与顺序。** 抽出 Forward+ 的辐射图采样与普通雾计算供两条路径共用。分别读取环境漫反射和镜面来源标记，防止给本关卡额外加一份天空漫反射。保持天空逆变换、边界、粗糙度 mip、数组或二维 octmap 及曝光约定。跨三角形轮廓的屏幕导数可能改变 mip。在分支前准备合法导数，专测天空/几何和前后景不连续处。按反深度重建视空间位置，保留雾距离的 `length(vertex)` 与空中透视所用的视深等不同量。已覆盖的 Deferred 像素在线性 HDR、色调映射前计算 `C_out = C_lit × T + L_fog`，不改 alpha。例外不透明、天空和透明各用自身现有雾计算，避免边缘重复合成。体积雾独立保留门禁。[Forward+ 辐射图与雾实现](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

**放行。** 旋转天空，用镜面球和连续粗糙度球带检查高光方向与 mip。用斜视远山、近地草、天空轮廓和透明叠层检查雾。分别关反射、雾、空中透视，与同设置 Forward+ 做线性 HDR 差分。环境开关无效时不得用整帧均值掩盖问题。

### M2 · 安全混合不透明队列

**先分类，再提交。** 在 `_render_scene` 和 `PrepareDeferredDraws` 中保存原有有效颜色顺序与实例行。按实际 `ColorDrawIncludes`、surface、owner 及 `repeat` 各成员分类。标准 PBR 和已识别的地形走 Deferred。能忠实重演深度/裁剪的特殊不透明交给原前向材质。连续同路成员可重组 draw，保留原 material、base index、实例 ID、灯层和阴影。带链或 overlay 的 owner 整体判断。用户 stencil、改写深度、屏幕读写依赖、不可重现的副作用或不明的间接命令，保留整视图回退。没有可延迟绘制项时用纯 Forward+。全部可延迟时保持原纯 Deferred 开销。[当前路由、实例检查与提交](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [深度比较与材质变体](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp)

**解决跨队列共面遮挡。** 仅混合视图增加一次按原颜色顺序的归属预通道。使用与基线相同的起始深度、视口区域、反向 Z 比较、剔面、顶点变形和裁剪，把获胜样本的类别写入独立的 `R8_UINT`（背景、Deferred、Forward）。已有预深度、接触阴影、地形阴影视图的依赖照旧。只有证明初始深度与逐片元覆盖等价，才可合并预通道。随后两路在最终深度上做 EQUAL 和类别检查，队内保留原有等深胜者顺序。普通透明仍走原流程。若特殊深度比较或依赖关系使原可见性无法重演，该组合保留整视图回退。该纹理按内部尺寸单采样，1080p 约 1.98 MiB。另计清除、写读带宽与额外顶点工作。纯路径不付这笔费用。

**一次混合帧的依赖顺序**

```text
共享可见性、阴影、按需深度预通道 → 本帧路由与所有资源预检
→ 混合视图按原序确定最终深度与逐像素归属
→ Deferred 胜者写 GBuffer → 全屏光照及普通雾写 HDR
→ Forward 例外以 LOAD 写同一 HDR，使用原材质与雾
→ 按模式补齐不透明速度 → POST_OPAQUE → 天空与既有屏幕复制
→ 透明与其原有速度/反应值 → POST_TRANSPARENT → TAA 或有效超分后端
```

地形维持两种入口。原生 Terrain3D 的 GPU 剔除钩子和间接 MultiMesh 合起来只贡献一次颜色绘制。直接注册的外部缓冲使用调用方的颜色、阴影命令及偏移。本帧归属、几何和速度需要引用同一次相机剔除结果及其资源版本，阴影使用独立视图的快照。无法冻结、重放或证明缓冲同步的组合应在提交前回退。[原生地形](../modules/terrain_3d/Terrain3DGPUDriven.cpp) · [外部间接地形用例](../samples/deferred-benchmark/raw_terrain_fixture.gd)

**放行。** 检查草与岩石前后遮挡互换、共面物体交换提交顺序、同 owner 多 surface、repeat 中段例外、实例灯层、两类地形和后续玻璃叠层。最终像素颜色、深度、覆盖、阴影和透明排序都要与 Forward+ 对齐。单凭材质标志推断哪些几何会共面无法放行。

### M3 · 从颜色归属接到速度和时域历史

| 位置 | 现状与拟变更 |
| --- | --- |
| 构建绘制队列 | 原生 TAA 和启用时域放大器的队列组织不同。后者会把部分动态不透明颜色项放入 `RENDER_LIST_MOTION`，随后仍用颜色 pass 绘制。构建归属计划时重建**旧管线实际颜色执行顺序**，含普通队列与后续运动队列。先为每个颜色项确定唯一 HDR 写者，再拆出只写速度的重放。逐项验证静态与动态共面时谁最后获胜。同类内只重放动态物体会产生错误速度，须按胜者重放（含静态覆盖）或增加经验证的所有者标记。 |
| 速度纹理 | 复用内部尺寸 RG16F。遵循引擎 shader 的 `prevUV − currentUV` 且扣除两帧 jitter。仅在 SDK 边界按内部尺寸换成像素。vendor 路径保留精确的 `(-1,-1)` 空值。`POST_TRANSPARENT` 后只对空值按最终深度补相机运动，从最终 HDR alpha 生成现有 R8 reactive（上限 0.9）。独立原生 TAA 需要有效的颜色、深度及当前/前一帧速度。单独验证其背景、静止和动态边界。 |
| 风动与地形 | 核对草与河的前帧时间、模型/实例变换、相机基底及被采样纹理版本。地形几何不变时可用最终深度重投影相机运动。发生高度编辑、LOD 裂合或流送替换时，优先用稳定瓦片/世界坐标对应。GPU 压实列表中的槽位可随可见集改变。缺少对应时产生失效信息，不能合成看似有效的速度。 |
| 历史生命周期 | 按 viewport、view、尺寸和 history generation 保存，切镜、resize、失效资源或不兼容的路径/后端切换要使旧历史失效。原生 TAA 同步作废颜色 history 与 prev_velocity，首帧从当前帧建立历史。局部拒绝历史属于需实现的接口。DLSS 的 bias/reactive 遮罩仅可提高当前帧权重。局部提示、整视图 reset 与降级分别计数。若经常重置才可消除拖影，则该场景时域组合不放行。 |

[颜色与运动队列](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [前帧顶点和速度编码](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [相机速度与反应遮罩](../servers/rendering/renderer_rd/shaders/effects/motion_vectors_store.glsl) · [原生 TAA 历史](../servers/rendering/renderer_rd/effects/taa.cpp) · [SDK 封装与降级](../servers/rendering/renderer_rd/effects/TemporalUpscaler.cpp) · [Epic 时域重投影说明](https://dev.epicgames.com/documentation/en-us/unreal-engine/temporal-super-resolution-in-unreal-engine)

**放行。** 先静相机只加抖动，再分别平移相机、移动刚体、固定镜头吹动草/河、穿越地形 LOD、从柱后移出、切镜和调整分辨率。交错运行两个单视图 viewport 验证历史隔离。记录实际实现、输入输出尺寸、无遮挡区域的重投影残差、草尖拖影和高频重置引发的闪烁。Auto 运行时退到 FSR 2.2 的结果另列，不能计入 DLSS 通过数。

## 3. 运行时边界、落地顺序与后续功能

**资源和失败边界。** 由场景渲染器持有本帧不可变的绘制清单，`RenderSceneBuffersRD` 持有视图纹理与历史，`DeferredOpaqueRD` 管理对应 PSO、帧缓冲和绑定。开始写共享深度/HDR 前，全部必要 PSO、纹理用途（含 R8 整数渲染与采样）、间接命令、材质绑定和资源代际均须可用。跨通道显式建立 GPU 写读依赖，在途资源保留到 GPU 完成。冷启动或预检失败时按原因选原 Forward+。首条写入后若设备/录制出错，遵从已有设备错误或弃帧流程，下帧重新选择并使受影响历史失效。在已写目标上从头再画会重复颜色或触发副作用。

**工程拆分。** 建议先提交路径诊断和可重复的原画质回放，再按 M1 → M2 → M3 分别交付。每步有独立能力开关和同构建对照，共用现有 `opaque_shading` 总开关。只有当前组合实测通过才扩大默认准入。保留 MSAA、多视图/XR、体积雾、未接入的屏幕空间效果、非标准深度/模板等既有门禁。双独立 viewport 是隔离测试，与 XR 多视图支持分开。

| 后续候选 | 具体依赖与提前接入条件 |
| --- | --- |
| 贴花 | 优先复用已有簇、图集和材质混合，在几何材质求值时写入 GBuffer。检查接收层、叠放顺序、法线/ORM/自发光，以及几何法线阴影偏置。若关卡可见贴花是主要回退原因，且复用方案不能保持混合语义，再评估 UE 的 DBuffer 或光照前投射方案。[现有材质逻辑](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [Epic 贴花管线](https://dev.epicgames.com/documentation/en-us/unreal-engine/decal-materials-in-unreal-engine) |
| SSAO → 局部反射探针 → SSR | 首先让深度/法线覆盖两种不透明像素，分别核对材质 AO、屏幕 AO 及其对直接光的影响。探针沿用簇、图集、盒投影、重叠及室内/天空权重，探针捕获继续走现有路径。SSR 还需要混合后的全视口法线、粗糙度与镜面贡献，以及离屏/追踪失效的探针或天空来源。遇到上述单项导致的大面积回退或明确画面缺口时调整顺序。[屏幕空间效果](../servers/rendering/renderer_rd/effects/ss_effects.cpp) |
| 常驻 GPUScene／间接 GBuffer 提交 | 待冻结绘制与实例行语义稳定后，将受支持的批次接入 GBuffer。单独测 CPU 提交、实例重映射、上传与整帧 GPU。现有五机位在 Bilinear 下曾减少 draw 而未获得稳定整帧 P95 收益。只有真实 CPU 或提交瓶颈支持时才提前。`README.md`（采集原件） |

## 4. 验收矩阵与性能判据

**基线分两组。** 美术母版保留关卡原有天空、雾、材质和 Auto。用同一候选二进制、同一后端分别开 Forward+ 与 Deferred，固定资产、输入输出尺寸、镜头轨迹、曝光、动画时间步、jitter 序列和预热。另做同内部尺寸的空间采样诊断，逐项打开环境、混合和时域定位差异。已有运行日志仅证明原画质的有效超分和尺寸，不能外推候选的执行路径或帧时。`auto-default-both-audit.log`（采集原件） · `vulkan-default-both-audit.log`（采集原件）

| 测试 | 需要归档的输出与判据 |
| --- | --- |
| 关卡回放 | D3D12 和 Vulkan 均跑 south、overview、crossing、keep 四个定点及 walk 移动段，原测试设备为 RTX 2070 SUPER，原 DLSS 输入/输出 960×540 → 1440×810。保存每机位实际 provider、尺寸、视图路径、两队列数量、Deferred 像素占比、全视图回退原因。专门审查天际线、草尖、河岸与遮挡解除。`run.py`（采集原件） |
| 确定性图像 | 读取色调映射前的线性 HDR、深度、覆盖和阶段标记。输出最终显示画面作美术对照。对天空、雾、灯和投影逐项开关，使用前版作用区 IoU ≥ 0.95、非边缘有效区域相对作用量 P95 ≤ 2% 作初始门槛。几何覆盖的确定性夹具要求逐像素一致。近零作用量用绝对误差或单列。天空轮廓和亚像素草边单列，避免被排除边缘的口径掩盖。 |
| 时域正确性 | 刚体解析平移、纯相机和静止抖动夹具独立检查方向、单位与是否重复扣抖动。建议可信内点的速度向量误差 P95 ≤ 0.5 个**内部像素**。切镜首帧核对旧历史是否参与。关卡逐序列输出遮挡解除后的残影持续帧数、静止区域亮度闪烁与历史 reset 次数，与同后端 Forward+ 重复运行的波动比较。此阈值是设计验收建议。 |
| 成本与退化归因 | 同构建四轮以上交错 A/B，以匹配机位和轮次做配对。同时跑 A/A 建立同路径波动。分开报告墙钟整帧、视口 GPU、CPU 提交的 P50/P95，以及预通道、GBuffer、延迟光照、例外不透明、速度与超分的 GPU 时间。保留完整帧总体，并单列冷 PSO、回退帧和各模式。计时关闭截图、同步回读与统计探针。对单太阳及地形＋64 灯重跑既有 1080p 夹具。影像诊断与计时运行关联相同二进制、配置、机位与路线。[现有 Deferred 基准](../samples/deferred-benchmark/README.md) |

**如何判断接通和收益。** 先冻结路线、可见地形/草/河的参考区域、测量口径以及 A/A 噪声线，再运行候选。功能专跑逐帧保存路由/覆盖诊断。正式计时使用无同步回读的轻量路径标记，视口 GPU 时间戳覆盖 SDK 提交和相关队列汇合。将记录的整帧百分位与 GPU 百分位分开。两种后端分别按下列条件判定。

1. **原画质已接通**要求同一原画质、同一有效 provider，五段全部有结果，预先标出的地形区域确有 Deferred 像素，可见特殊不透明区域有正确的前向像素，所有必测阶段与画质门槛通过。统计每个机位稳态命中与意外回退帧。不以短暂命中或另一个 provider 的成绩代替。关卡本身没有的特性标为夹具验证。两路径共有的既有伪影单列。
2. **有可复现性能收益**要求同画质下完整帧的改善大于配对 A/A 噪声，且不能靠少画、换分辨率、关闭效果或漏计 SDK 达到。结果在噪声内记为持平。若分机位结果相反，逐机位报告。速度夹具和运动 ROI 都报告数值，例如重投影误差、恢复到基线所需帧数、亮度闪烁 RMS。不以单帧截图判定时域质量。
3. **默认启用资格**独立判断。若 P95 超噪声退化，按归属预通道、几何、光照、前向例外、速度、SDK 与内存流量定位。优先消除重复顶点/颜色工作和空队列固定开销，再跑相同 A/B。高频整帧回退或历史 reset、画质不过、成本仍高时，保留实验开关，关闭最小不合格组合并使历史失效。只在已验收的后端/模式发布。默认配置的变更需要新的实测决定。

## 5. 十轮双代理评审记录

提案模型 `gpt-6.2-sol`，评审模型 `gpt-6.2-astra`。两名代理沿用各自上下文，主代理逐轮传递提案、评审与修订，独立核对 UE 调用位置、Godot 队列和着色器、实际关卡材质、超分运行日志与原性能数据。下表记录了十次完整往返，末列列出转入实施阶段的验证项。

| 轮次与议题 | Astra 判断及依据 | Sol 修订或保留理由 | 待验证 |
| --- | --- | --- | --- |
| 1 · 原画质与路线 | 关闭超分或改分辨率会混淆图像来源。先识别静态和运动误差。 | 保留原项目全开母版，加同内部尺寸因果对照。按残差可调整优先级。 | 五机位原画质重新采集。 |
| 2 · 天空和雾 | 普通雾距离与空中透视深度不同，数组辐射图还依赖导数。 | 共享两种布局的现有算法，专测天空轮廓、斜视和旋转。失败布局继续回退。 | 轮廓导数、反射 mip、透明边缘。 |
| 3 · 混合准入 | 材质标志无法可靠识别跨物体共面，按两队直接重排会改变胜者。 | 放弃用材质推断几何重叠。保留原实例行、拆分 repeat，增加像素归属。 | 同 owner、多 surface、共面互换。 |
| 4 · 深度与归属 | 归属预通道须复现真实颜色阶段的深度初态和比较。间接命令可能变化。 | 冻结地形命令，保留已有预深度和区域语义。混合独付 R8 与重放成本。 | 等深胜者、外部命令实际可重演性与净成本。 |
| 5 · 速度与颜色 | 原 MOTION 队列会写 HDR，vendor 从最终 alpha 取 reactive，原生 TAA 有双历史。 | 归并旧颜色归属，再拆速度专用绘制。同时作废 TAA 的颜色与速度历史。 | TAA、DLSS 的首帧、透明叠层和动态覆盖。 |
| 6 · 草、河和地形 | 前帧时间不能代替前相机或纹理。压实槽不稳定，DLSS 遮罩属于提示。 | 引入稳定空间对应和版本。将局部拒绝、提示、整图 reset 与降级分别验收。 | LOD、流送、风动和双视口的连续帧。 |
| 7 · 后续效果 | AO 必须覆盖两类像素，探针/贴花有重叠与次序语义。少 draw 未证明 GPUScene 获益。 | 按真实回退原因、画面缺口和 CPU/GPU 瓶颈排序，各功能独立验收。 | 关卡关闭单项的差分与成本。 |
| 8 · 失败与恢复 | 首条写入前后恢复策略不同。原目标重放可能重复副作用。 | 预检失败回 Forward+。提交后沿设备错误流程处理，下帧重选，资源保留至退休。 | 注入前后故障、冷热 PSO、双视口 resize。 |
| 9 · 量化验收 | 回退帧、SDK 降级、异步未收敛及同步读回都能制造假收益。 | 预冻结图像/速度阈值，四轮交错如 ABBA，加 A/A，保留全体与分层统计。 | 同后端噪声、拖影衰减与闪烁 RMS。 |
| 10 · 发布与回滚 | 真 SDK、原场景覆盖和帧尾成本均需独立证据。能运行与应默认启用是两个决策。 | 分后端给出兼容、收益和默认资格。高频回退或 reset 关闭最小不合格组合。 | 两后端完整实测及最终发布决定。 |

本轮交付到详细设计与验收方法。十轮结束时双方对主线和门槛达成一致。混合预通道的实机净成本、跨 LOD 的时域质量及真实关卡 P95 是最可能改变发布结论的三个未知量。
