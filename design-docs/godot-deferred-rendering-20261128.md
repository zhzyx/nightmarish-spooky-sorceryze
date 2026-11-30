# Godot 桌面 Deferred 渲染管线设计

| 项目 | 内容 |
| --- | --- |
| 需求 ID | `godot-deferred-rendering-20261128` |
| Issue / 类别 | 待创建 · `type:requirement` |
| 原始需求 | 分析本机 Unreal 的延迟渲染组织架构，结合 Godot 渲染框架，给出可实施的代码设计 |
| 源码基线 | Unreal Engine 5.8.0，`F:/UnrealEngine`，HEAD `04cc39a45f54`。Godot 4.8 beta，HEAD `aab89dc6` 加本地工作树，含 GPU 地形、虚拟纹理和时域放大改动 |
| 交付状态 | 源码分析与设计提案。下文的新设置、类型、着色器和性能目标均待实现、编译和 GPU 验收 |

**建议在桌面 Forward+ 内增加可选的不透明着色路径。** 选择 Deferred 时，已有几何和材质系统负责写 GBuffer；一个全屏光栅 pass 读取可见表面，使用 Godot 自己的光簇、阴影和 BRDF 计算 HDR 颜色。透明物体沿用现有前向绘制。这样用户可以在同一场景切换两种算法做对照，编辑器、剔除、阴影、天空和后处理沿用同一套入口。

本轮目标是打通 Vulkan/D3D12 上桌面单视图、单采样、标准 PBR 主视图的正常入口，交付可比较的画面、GPU 帧时和显存数据。首版范围之外包括 Unreal 的 Nanite、Lumen、Substrate 移植，Godot Mobile/Compatibility 的 Deferred 实现，以及 MSAA、XR 和任意自定义光照的延迟求值。后两类 Godot 功能由现有渲染路径承接。

## 1. Unreal 如何组织 Deferred

以下是本机 UE 桌面路径。具体 pass 随平台、材质、视图和功能开关变化。

| 层 | 源码中的职责 | 对 Godot 的启发 |
| --- | --- | --- |
| 视图与帧调度 | `SceneRenderBuilder` 按 shading path 为 view family 创建 `FDeferredShadingSceneRenderer`。`Render(FRDGBuilder&, …)` 协调可见性、可选深度预绘、Base Pass、光照、透明与后处理。RDG 由 pass 参数声明纹理读写和附件。 `Engine/Source/Runtime/Renderer/Private/SceneRenderBuilder.cpp:513` · `Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp:1728` · `Engine/Source/Runtime/RenderCore/Public/RenderGraphBuilder.h:218` | 让场景渲染器决定阶段顺序，资源访问交给 Godot RD 已有的依赖跟踪。 |
| GBuffer 契约 | `FetchFullGBufferInfo` 描述布局，`FSceneTexturesConfig` 得到各附件绑定，`FSceneTextures` 为视图族分配纹理并组装 MRT。该版本的 Base Pass 首槽为 SceneColor，其余槽取决于配置，Velocity 也有布局条件。 `Engine/Source/Runtime/RenderCore/Private/GBufferInfo.cpp:586` · `Engine/Source/Runtime/Renderer/Private/SceneTextures.cpp:876` | 由一份布局定义约束 framebuffer、几何 PSO、编码、解码和调试视图；Godot 自行选择附件内容。 |
| 材质生产端 | `FBasePassMeshProcessor::AddMeshBatch` 将材质和网格接入绘制命令。传统材质分支在 Base Pass 求值，将材质结果映射至 `FGBufferData` 后编码进 MRT。自发光、预计算贡献和扩展材质有各自分支。 `Engine/Source/Runtime/Renderer/Private/BasePassRendering.cpp:2002` · `Engine/Shaders/Private/BasePassPixelShader.usf:2340` | 在 Godot 原 spatial shader 里增加几何输出变体，保留顶点变形、材质贴图导数和裁剪。 |
| 光照消费端 | `GatherAndSortLights` 给灯分类。`RenderLights` 可把符合条件的一段交给 clustered deferred，其余走相应的标准逐灯路径。灯光像素着色器解码表面，结合光源和衰减求辐射亮度。 `Engine/Source/Runtime/Renderer/Private/LightRendering.cpp:1644` · `Engine/Shaders/Private/DeferredLightPixelShaders.usf:388` | 延迟着色与灯光遍历可以独立选择。Godot 已有 clustered light list，首版一次全屏绘制即可，不必引入逐灯体积绘制。 |
| 与其他效果组合 | 可在 Base Pass 前处理 DBuffer，或在 Base Pass 后、光照前处理相应贴花。间接光/AO、直接光和反射/天光分别调度；阴影生成位置受功能配置约束。透明和后处理有独立入口。 `Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp:2856` · `Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp:3352` · `Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp:3691` | 借鉴生产者和消费者之间的资源契约。Godot 可以继续在几何阶段应用 clustered decals，维持本身的屏幕空间效果时序。 |

## 2. Godot 的接入点

当前调用链是 `RendererSceneCull → RendererSceneRenderRD::render_scene → RenderForwardClustered::_render_scene`。RD compositor 已经创建材质、网格、纹理、光照等 storage，再按设备和渲染方法选择 clustered 或 mobile 实现。聚簇渲染器已有每视图的 `RenderBufferDataForwardClustered` 和自己的 shader/material factory。保留这条链可以直接复用 MeshInstance、MultiMesh、蒙皮和空间着色语言的绑定。独立 Engine Next 的 D3D12 实现可作行为参考，Godot 侧的接口全部建立在 RenderingDevice 上。[视图提交](../servers/rendering/renderer_scene_cull.cpp#L3759) · [RD 场景分发](../servers/rendering/renderer_rd/renderer_scene_render_rd.cpp#L1512) · [渲染器选择](../servers/rendering/renderer_rd/renderer_compositor_rd.cpp#L374)

建议新增项目设置 `rendering/renderer/forward_plus/opaque_shading`，枚举值 `0 = Forward`、`1 = Deferred`，默认 0，首版重启生效。启动方法仍为 `forward_plus`。这也保留了引擎多处按 `forward_plus` 判断的编辑器、着色器和放大器功能。诊断分别报告请求值、每视图实际路径和原因，例如 `Deferred → Forward / custom light() / 材质资源路径`。Mobile、Compatibility 和无头渲染走自身入口。[项目设置注册位置](../servers/rendering/rendering_server.cpp#L3801) · [方法枚举](../main/main.cpp#L2697)

现有代码中有三个直接影响实现的细节。

- `PASS_MODE_DEPTH_MATERIAL` 已输出 albedo、normal、ORM 和 emission，用于材质采集等专用绘制。它对 Alpha Hash 有把结果写入 alpha 的分支，深度输出也是专用布局。屏幕 GBuffer 需要独立 pass mode 和 PSO。[材质输出](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L3094) · [Alpha Hash](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L1402)
- `_pre_opaque_render` 已调度阴影和启用的屏幕空间效果，随后更新 light/decal buffer 并调用 `bake_cluster()`。GBuffer 放在该函数之后即可在原始三角形上采样贴花，光照也能读同一版光簇。[效果与光簇](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1838)
- OPAQUE 列表允许仅参与深度的条目。升频模式下一个动态表面还可能进入 MOTION 列表，通过 `color_pass_inclusion_mask` 路由实际颜色绘制。本地 GPU 地形另由 `_render_list_with_draw_list` 追加提交。筛选 Deferred 资格必须覆盖这三种情况。[列表填充](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1313) · [动态颜色绘制](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2494) · [地形提交](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L839)

## 3. 一帧如何执行

```mermaid
flowchart TD
    A[剔除、生成并筛选实际不透明绘制、初判视图资格] --> B[现有可选深度与公开 normal/roughness 预绘]
    B --> C[PRE_OPAQUE、现有阴影和屏幕效果、更新灯与贴花、构建光簇]
    C --> D{最终绑定与逐键 PSO 预检后的路径}
    D -->|Forward| E[原不透明颜色与所需运动输出]
    D -->|Deferred| F[材质与贴花写 GBuffer 和深度]
    F --> G[全屏 clustered lighting 写内部 HDR]
    E --> H[POST_OPAQUE]
    G --> H
    H --> I[天空、POST_SKY、按需合并独立镜面和复制屏幕]
    I --> J[PRE_TRANSPARENT、前向透明、POST_TRANSPARENT]
    J --> K[现有时域处理、放大与色调映射]
```

| 阶段 | 读写与约束 |
| --- | --- |
| 准备 | 在渲染线程用实际视图、已分类的可见表面、独立地形提交和效果需求决定路径。GBuffer 资源、PSO 和绑定在写入本视图颜色前整体准备；准备失败走完整 Forward 路径并记录原因。 |
| 深度与阴影 | 沿用 shadow atlas 和原预绘条件。无预绘时 GBuffer 清反向 Z 深度为 0，以 `GREATER_OR_EQUAL` 测试并写深度。有预绘时加载深度，沿用原 opaque 可见性、剔除、抖动及裁剪规则。阴影仍可与主视图使用不同 LOD。 |
| GBuffer | 五个私有附件在有效渲染区域清零。沿原顺序绘制参与不透明颜色的表面，绑定原始几何材质和实例数据。执行 normal map、alpha scissor、贴花和粗糙度限制；保留每材质的流送反馈次数。 |
| Deferred lighting | 结束几何 draw list 后，读取五张纹理和深度，输出到 `rb->get_internal_texture()`。创建**仅含颜色附件**的 framebuffer；现有 `get_color_only_fb()` 实际还绑定深度，同一 draw 中采样深度应避免这个组合。沿用原 HDR clear/load、render region 和 alpha 规则。无表面像素丢弃，保留天空、透明背景或已载入的 Canvas 颜色。[现有 framebuffer 构成](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L180) |
| 合成 | 完整不透明 HDR 先交给 POST_OPAQUE；天空在原位置执行。折射等屏幕读取材质继续在透明阶段读取原位置复制的屏幕颜色/深度。具有 reverse-depth/priority 排序的透明队列仅提交一次。[天空与回调](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2522) · [屏幕拷贝与透明](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2621) |

**第 2 轮冻结的附件操作。** 在本视图的 `render_region` 内，GBuffer 第一次 draw list 对附件 0–4 全部 CLEAR 为 0，再 STORE 供 lighting 读取；其中整型附件的两个分量均为无符号零。原预绘已执行则 LOAD depth，否则 CLEAR depth 为 0；两条路径均 STORE depth，沿用原 stencil 操作。几何保留原深度胜者。lighting 只绑定 HDR 颜色附件，按原 `load_color` 选择 LOAD（Canvas 拷贝后或 KEEP）或 CLEAR 到原 opaque 的 `clear_color`（含透明背景的 alpha），并 STORE。全屏 FS 仅在模型号非零时写颜色，区域外的 HDR 和深度保留。该设备若不能满足部分区域的 clear/load 保留语义，该视图回退。覆盖由模型号决定，`depth == 0`、`layer_mask == 0` 都不作空像素判据。[背景 load 判定](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2297) · [原 opaque 清除规则](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2459)

## 4. GBuffer v1 的二进制契约（第 2 轮冻结）

首版以核对画面为优先，使用桌面单视图、单采样、内部渲染尺寸。纹理同时具备 `COLOR_ATTACHMENT` 和 `SAMPLING` usage，lighting 以整数像素坐标和 LOD 0 读取。所有颜色为线性空间。布局版本进入 shader 缓存配置；C++ 的附件序号、着色器 location、CPU/GPU 解码测试一致。

| Location | RD 格式 | 每个像素的内容 |
| --- | --- | --- |
| 0 | `R16G16B16A16_SFLOAT` | 线性 albedo RGB、材质 `SPECULAR` 标量。基色和自发光分别保留。 |
| 1 | `R16G16_SNORM` | 最终**视空间着色法线**的八面体编码，已应用 normal map、双面规则和贴花。 |
| 2 | `R8G8B8A8_UNORM` | roughness、metallic、材质 AO、`AO_LIGHT_AFFECT`，各 8 bit。读回后沿用 Godot 的直接光与间接光 AO 计算。 |
| 3 | `R16G16B16A16_SFLOAT` | 材质加贴花的线性 emissive RGB、材质 alpha。曝光归一化和 pass alpha multiplier 在最终着色处各应用一次。 |
| 4 | `R32G32_UINT` | R 保存实例的完整 32 位 `layer_mask`；G 的 bit 0–7 为模型号（0 空、1 标准 PBR），bit 8–19、20–31 为两轴各 12 bit 的八面体几何法线。几何法线取现有 shader 的 `geo_normal`，供阴影 normal bias 使用。用整型输出和采样，关闭混合。[两种法线的来源](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L1343) |
| 独立纹理 | 现有 viewport depth；按阶段接入原 velocity | 深度保持 RD 反向 Z。lighting 用当前视图实际使用的逆投影从深度恢复视空间位置，正确处理内部尺寸、投影方向、抖动和子区域。模型号决定覆盖，有效且 mask 为 0 的物体仍可显示自发光。 |

五个附件共 **32 B/像素**，单视图 1920×1080 约 **63.3 MiB**，3840×2160 约 **253.1 MiB**。均为纹理有效负载估算，深度、HDR、公开法线、历史、对齐和驱动开销另计。4K 每帧完整写入并读回一次约 506.3 MiB 的逻辑访问量；实测时需结合覆盖率、压缩和 GPU 缓存。带宽和分配数据决定后续是否压缩实例标记、降低 albedo 精度或合并附件。

公开的 `normal_roughness` 继续由现有预绘产生。它使用 `RGBA8_UNORM` 和 `encode24`，并在 roughness 通道区分动态/静态；写入时机也早于本方案的贴花。SSAO、插件和 `hint_normal_roughness_texture` 可继续按原格式读取。两个法线资源须以各自的空间、编码和时序做对照测试。[公开法线输出](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L3112)

## 5. 代码拆分与接口

下表的 Godot 路径相对 `servers/rendering/`。标注“新增”的符号为提案。

| 位置 | 改动 |
| --- | --- |
| `rendering_server.cpp` | 注册启动设置。仅实际创建的桌面 clustered renderer 读取并应用；增加 GPU 时间戳和视图实际路径诊断。 |
| `renderer_rd/forward_clustered/render_forward_clustered.{h,cpp}` | 给原颜色绘制和新增路径共用一个实际 draw 筛选函数。排序及实例填充完成后生成当前视图的有序 draw 列表，用同一份列表判资格、预检 PSO、录制 GBuffer。扩展 `PassMode`、模板分派、mesh 预编译与 framebuffer format。原 opaque/motion 录制块作为 Forward 分支，compositor 回调在共同外层。 |
| 新增 `renderer_rd/forward_clustered/DeferredOpaqueRD.{h,cpp}` | 管理 lighting shader 和全屏 PSO；选择视图路径、检查能力、准备附件与绑定、录制 lighting。几何绘制仍由掌握实例列表的 `RenderForwardClustered` 负责。按需在 `RenderBufferDataForwardClustered` 中持有每视图资源状态。 |
| `renderer_rd/forward_clustered/scene_shader_forward_clustered.{h,cpp}` | `ShaderData::set_code` 保存编译器提取的材质能力；新增 GBuffer 的 shader/pipeline version、variant group 与 blend state。更新 shader-version 编号计算、`VERTEX_INPUT_MASKS_SIZE`、预热和 ubershader 分支；不能把新枚举直接插入并继续假定 color variant 基址为旧值。[变体与 key](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.h#L65) · [PSO 创建](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp#L331) |
| `renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl` | 增加 `MODE_RENDER_GBUFFER`。使用原 `VERTEX`、`FRAGMENT`、实例及材质绑定。写出位置在表面法线/裁剪/贴花/roughness limiter 完成之后、光照循环之前。GBuffer 变体要声明所需 varyings；深度/阴影变体保持原语义。 |
| 新增 `renderer_rd/shaders/forward_clustered/deferred_surface_inc.glsl` 和 `deferred_lighting.glsl` | 前者共享 pack/unpack、标志和布局版本；后者是全屏三角形 VS/FS。把已有 BRDF、阴影、环境和簇遍历中依赖隐式实例变量的部分改为显式参数，使两个路径能调用同一实现。沿用本目录的 `RD_GLSL` 生成规则。[现有逐光函数](../servers/rendering/renderer_rd/shaders/scene_forward_lights_inc.glsl#L466) · [着色器构建](../servers/rendering/renderer_rd/shaders/forward_clustered/SCsub#L6) |

以下 C++ 为拟新增接口草图。每次调用对应一个视图；`DeferredFrame` 保留有序 draw、最终选定的 PSO 和绑定的生命周期至录制结束。逐视图附件归属于 render buffers，lighting shader 和 PSO 缓存归属于 renderer。

```cpp
enum class OpaquePath { Forward, Deferred };

struct OpaqueDecision
{
	OpaquePath ePath;
	DeferredFallbackReason eReason;
	RID ridFirstUnsupportedMaterial;
};

class DeferredOpaqueRD
{
public:
	OpaqueDecision Prepare(const RenderDataRD &stView,
			const OpaqueRequirements &stRequirements, DeferredFrame &out_stFrame);
	OpaqueDecision ResolveDrawsAndBindings(const RenderDataRD &stView, DeferredFrame &out_stFrame);
	void DrawLighting(const RenderDataRD &stView, const DeferredFrame &stFrame);
};
```

```cpp
// 摘取自拟议的 _render_scene 阶段，名称代表待实现的内部方法。
// 列表、有效颜色路由和独立地形需求此时均已确定。
OpaqueDecision stDecision = stDeferred.Prepare(stView, stRequirements, stFrame);
RecordDepthAndPreOpaque(stView); // 包含原有回调、阴影与 cluster bake，只调度一次
if (stDecision.ePath == OpaquePath::Deferred)
{
	stDecision = stDeferred.ResolveDrawsAndBindings(stView, stFrame);
}
if (stDecision.ePath == OpaquePath::Deferred)
{
	DrawGBuffer(stView, stFrame); // 原几何 owner 绑定材质与实例，结束 draw list
	stDeferred.DrawLighting(stView, stFrame);
}
else
{
	DrawForwardOpaqueAndMotion(stView);
}
ContinueAfterOpaque(stView); // POST_OPAQUE 至帧尾走共同路径
```

**逐视图提交边界（第 2 轮冻结）**

1. `Prepare` 在排序和 `_fill_instance_data` 之后读取原 opaque color flags。共用筛选式为 `mask == 0 || (opaque_color_flags & mask) != 0`，同时处理零实例、空 mesh surface、实际颜色材质、LOD、repeat 和原 base index。保留原有序索引；仅参与 prepass 的 Alpha、转入透明的 fade 条目和仅供 motion 绘制的条目不进入当前 opaque draw。实际 GPU 地形另查相机图层和提交条件。资格判断、PSO 收集和 GBuffer 录制使用同一份有序结果；探测阶段不产生额外材质使用、流送反馈和重绘副作用。[实际颜色筛选](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L363)
2. `ResolveDrawsAndBindings` 在 cluster bake、光源缓冲更新、最终 specialization 和 opaque UBO 就绪后运行。对每个实际 draw 解析材质 shader 版本、GBuffer framebuffer format、primitive、真实 vertex format（含蒙皮/变形）、镜像与反向剔除、specialization、普通或 ubershader 变体，并保存 PSO、vertex/index array、绑定和 push constant 模式。相同 shader 版本和完整键可共用结果。ubershader 使用自己的输入 mask 和 vertex format；只有实现同一 GBuffer ABI 的有效变体才能采用。全屏 lighting 的 PSO、HDR framebuffer 和最终资源集也在此处确认。[运行时键构造](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L518)
3. 最晚在第一次 GBuffer clear/draw 前确认每个键并保留其实际 PSO。由渲染线程串行持有 shader/cache 版本到本次录制结束，延后其间热重载和 cache 清理；已提交 GPU 资源沿用 RD 退休机制。录制直接绑定保存的 RID，不再二次查键或因异步编译跳过某个表面。资源、格式、实际 PSO 或绑定缺失均在此界点前记录原因并执行完整 Forward；共用的 prepass/阴影和回调只执行一次。提交后遇到设备丢失等 GPU 故障沿用 RD 帧失败/恢复机制，禁止在部分写入的深度上重放 Forward。

全屏 FS 的核心控制流如下，函数名表示着色器契约。五张附件都用 `texelFetch` 的对应 float/uint 类型读取，视空间位置使用 RD 修正后的投影，传入与 Forward 一致的正反 Z、UV 和视图常量。

```glsl
ivec2 pixel = ivec2(gl_FragCoord.xy);
uvec2 identity = FetchIdentity(pixel);
if ((identity.y & 255u) == 0u) {
    discard;
}
DeferredSurface surface = LoadDeferredSurface(pixel, identity);
vec3 position = ReconstructViewPosition(pixel, FetchDepth(pixel));
ClusterAddress cluster = GetGodotCluster(pixel, -position.z);
LightingResult light = ShadeGodotLights(surface, position, cluster, identity.x);
out_color = ComposeOpaqueHDR(surface, light, scene_exposure, pass_alpha_multiplier);
```

**绑定与生命周期。** 几何 pass 使用原 set 编号和 instance buffer。lighting 从本视图的 scene/implementation UBO、光源 storage、cluster SSBO、两个 shadow atlas 和环境辐射取得输入，再绑定五个 GBuffer、深度及所需 LUT/sampler；按 lighting shader 的 layout 创建自己的 uniform set。像素位置 → tile → 深度分片沿用 Godot 的映射，方向光独立遍历，omni/spot 读取 cluster bitmask，并与像素的 layer mask 做按位与。首版投影灯整视图回退，因为原 `textureGrad` 使用三角形位置导数，全屏重建的邻像素可能跨越轮廓。[光簇寻址](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L1543) · [投影灯导数](../servers/rendering/renderer_rd/shaders/scene_forward_lights_inc.glsl#L918)

在 `RenderSceneBuffersRD` 的专用 context 按内部尺寸懒分配，使用 `FramebufferCacheRD` 和 `UniformSetCacheRD`。配置变更、尺寸变化、viewport 销毁时由 custom data 的 `free_data/configure` 清理 context，旧 RID 对应的绑定随之失效。准备阶段检查 `LIMIT_MAX_FRAMEBUFFER_COLOR_ATTACHMENTS >= 5`、各格式的 attachment + sampling 支持、深度可采样、shader 资源数和实际混合格式 framebuffer/PSO。先取得全部资源再发布可用状态；失败时回收本次新分配，允许后续配置变化后重试。依赖经不同 RD draw list 的实际附件和 uniform 读写传递，无需 CPU 等待 GPU。[缓冲接口](../servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.h#L220) · [重配置](../servers/rendering/renderer_rd/storage_rd/render_scene_buffers_rd.cpp#L155) · [RD 依赖跟踪](../servers/rendering/rendering_device_graph.cpp#L386)

## 6. 材质、视图与兼容策略

首版先保证任意现有项目选择 Deferred 后仍有正确画面。材质编译时从语法树/编译器标记提取能力，包括是否定义 `light()`、特殊输出和 render mode；shader 重载使 surface cache 与 PSO 一起失效。每视图再结合实例的 lightmap/GI、淡入淡出、实际颜色队列及 effect/viewport 条件。未知能力默认走现有路径。普通透明物体无需触发整视图回退。[材质编译入口](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp#L95) · [现有透明判定](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.h#L284)

| 可见内容 / 配置 | 第一个可发布版本的行为 |
| --- | --- |
| 标准逐像素 PBR、法线贴图、双面、普通自发光、Alpha Scissor | 不透明颜色走 GBuffer，方向光、Omni、Spot 和对应常规阴影走 lighting。环境支持常量环境光及验证过的非数组天空 IBL。支持常规 clustered decal，先在原三角形导数下更新材质，再打包；矩阵、天空能量和 DFG LUT 与 Forward 对齐。 |
| 普通透明、粒子透明、折射、屏幕/深度读取、因实例淡出而进入透明队列 | 继续使用原有前向透明排序、屏幕副本与贴图。只写预绘深度的透明表面沿用原 depth pass；从 GBuffer 颜色筛选中排除。 |
| 不透明自定义 `light()`、改写 `DEPTH/LIGHT_VERTEX/POSITION`、特殊 BRDF、unshaded、clearcoat、SSS、各向异性、bent normal、stencil、多 pass 材质链 | 首版对影响当前视图不透明结果的条目整视图回退。以有效表面分类，普通自定义 `fragment()` 仅写可编码的 PBR 输出时可进入 GBuffer。Alpha Hash、A2C 和时变 discard 待覆盖测试通过后逐项开放。 |
| 单材质 FOV Override、Z Clip Scale 或其他非标准投影 | 参与上述实际 opaque draw 且设置 `writes_modelview_or_projection`、`uses_z_clip_scale`、自定义裁剪位置/深度，或无法证明与该视图统一逆投影匹配时，该视图回退。BaseMaterial3D 的 FOV Override 会直接改写投影矩阵。标准透视/正交按其各自正确的逆投影验收；只作用于透明队列的自定义投影继续由透明 pass 处理。[材质生成](../scene/resources/material.cpp#L1455) · [写入标志](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp#L150) |
| 数组天空 IBL | 按实际 opaque 环境着色条件判断：当前使用 `USE_RADIANCE_OCTMAP_ARRAY` 布局，且任一入选材质会执行天空镜面采样或天空漫反射采样时，回退该视图。全局允许数组、仅绘制背景天空或仅绑定占位纹理均不单独触发。取与原 opaque 一致的 scene flags 和材质 ambient 模式；数组分支使用三角形上的方向导数选择 LOD，轮廓处的全屏导数会不同。[镜面采样](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L1716) · [漫反射采样](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L1750) |
| 烘焙 lightmap/capture、VoxelGI/SDFGI、反射探针贡献、AreaLight、投影灯、雾、SSAO/SSIL/SSR/接触阴影、独立 specular 输出 | 相关视图按实际启用或可见的功能回退，能力按后续阶段分别开放。单凭 GBuffer 的 albedo 和法线无法恢复实例 lightmap UV、bake mode 或材质特殊光照。 |
| MSAA、XR 多视图、VRS、探针捕获、特殊 debug draw，以及要求 motion 的 TAA/升频/插件 | 首版回退原视图，保留用户的抗锯齿、视图数和插件输出契约。普通单采样视图的色调映射、透明背景及标准后处理沿用原路径。 |
| GPU-driven 地形 / RVT | 该视图有符合原相机图层等条件的地形提交时，首版走 Forward。后续为间接绘制增加 GBuffer PSO，复用原 indirect args、裁剪和材质绑定，并验证纹理反馈、阴影和编辑器拾取视图。 |

**后续扩展有两处需要单独设计。** 第一，含少量特殊不透明材质的混合视图可引入“已着色”模型号：在同一有序几何提交中，仅对符合普通深度、无屏幕反馈约束的例外表面运行前向着色，写 HDR 与标记；全屏阶段直接透传该颜色。保留相同深度胜者与绘制顺序。遇到依赖 stencil、副作用或跨 pass 颜色的材质仍按视图回退，直至有对应契约。

第二，接入时域效果要同时覆盖现有两种 motion 路径。常规 TAA 可以在所有有效 GBuffer 几何上加可选第六附件，写原 velocity 格式、符号和清值；升频的分离 MOTION 路径要先做原静态清除/相机速度初始化，再由动态子列表写 GBuffer + velocity。两个子列表沿用原 inclusion mask、自己的 instance buffer 和索引；每个可见不透明表面只生产一次材质数据，lighting 在两者完成后执行。接回 reactive mask、相机切换和 `nHistoryGeneration`，Forward/Deferred 实际路径变化也触发一次相关历史失效。支持 MSAA 前须另行定义逐样本材质/遮挡和跨边界 resolve，禁止对模型号、mask 和法线做普通颜色平均。[现有 motion 初始化](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2473) · [本地时域输入](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2753)

## 7. 实施顺序与验收

| 增量 | 可以独立验证的结果 |
| --- | --- |
| A · 首个可实现且可测多灯的切片 | 从项目设置经正常 `_render_scene` 走通静态标准 PBR、五个冻结 MRT、原 cluster 位掩码的无阴影 Omni 直接光、常量环境、内部 HDR、原透明及后处理；按实际 draw 预检并实现整视图回退。先在本机可用的一种桌面 RD 后端，以同一相机、几何、曝光和内部分辨率对比 Forward/Deferred 的 1、64、256 个重叠 Omni。像素抽查遮挡、灯层、无灯自发光；预热后每档至少采 300 帧，记录实际路径、可见灯数、CPU/GPU 帧时和 GBuffer/lighting GPU 时间。实际走 Forward 的帧单列，只在两条有效路径的同配置数据间比较。 |
| B · 后续首版覆盖 | 在 A 上接入方向光、Spot、常规阴影、Alpha Scissor、贴花及非数组天空 IBL，补齐透明折射、背景和子区域验收。为 FOV Override、Z Clip Scale、数组 IBL 生效/仅背景、最后一个实际 draw 的 PSO 缺失各做正反例。验证回退视图在第一次 GBuffer clear 前结束选择，其他视图仍可走 Deferred。Vulkan 和 D3D12 分别通过才标为支持。 |
| C · 扩展现有项目覆盖 | 按实际回退计数优先接入分离镜面/屏幕效果、运动矢量/时域、GPU 地形、特殊不透明材质。每开放一个功能，同时加入正例、原路径回退例和混合视图例。 |

**验收证据**

1. **阶段和资源。** GPU 抓帧看到 GBuffer MRT → 全屏 lighting → 原透明绘制；检查同一光簇、阴影图集与 HDR RTV。背景像素、前后遮挡、Alpha Scissor 的洞和透明排序逐像素核对。透明 viewport、Canvas 背景、非零 render region、透视和正交投影分别覆盖。
2. **光照正确性。** 无灯但有自发光、mask 为零、高位 mask、方向/点/聚光阴影、强法线贴图下的 bias、金属/粗糙度阶梯、贴花跨轮廓及玻璃前后遮挡各有独立场景。固定曝光的非边缘标准样本建议以线性 HDR 相对误差 P95 ≤ 2% 为首轮目标，分母下限 0.05。另查轮廓、裁剪和层掩码的离散错误；均值不能掩盖错误受光。
3. **兼容与资源。** 单个视图内混入一个自定义不透明 `light()`，验证只该视图回退且仍执行原材质。两个 SubViewport 使用不同尺寸、模式和销毁顺序；叠加 resize、材质热重载、附件能力失败及资源准备失败。核对理由、错误帧、陈旧绑定和显存是否持续增长。下一阶段覆盖动态蒙皮、MultiMesh、地形及升频切换的 velocity/历史。
4. **开销与收益。** 在同一 GPU/驱动和画质下比较 Forward+ 与 Deferred。固定少灯、多灯重叠、高 overdraw、高透明占比四类场景，各跑 1080p、4K；预热 shader 后至少取 300 帧，分别记录 CPU 提交、GPU 帧时 P50/P95、GBuffer、lighting、透明、峰值显存和实际回退比例。保留纯 Forward 基线，报告 Deferred 变慢的场景。以上指标为验收设计，实际收益以实现后的测量为准。
