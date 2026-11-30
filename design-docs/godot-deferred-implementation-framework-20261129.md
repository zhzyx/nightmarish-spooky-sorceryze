# Godot 桌面 Deferred 管线实现框架

本文记录桌面 Forward+ 不透明渲染分支，覆盖方向光、阴影、GPU 地形、天空、普通雾、混合不透明、时域、SSAO、局部反射探针和 SSR。需求 ID 为 `godot-deferred-pipeline-20261128`，类别为 `type:development`。[关联工单 #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251) · [首版五轮仲裁](godot-deferred-pipeline-20261128.md) · [阴影与地形扩展验收](godot-deferred-shadows-terrain-20261129.md) · [原画质集成](godot-deferred-gilded-march-implementation-20261129.md) · [SSAO 实测](godot-deferred-ssao-results-20261130.md) · [探针与 SSR](godot-deferred-local-reflections-ssr.md)

## 1. 入口与一帧的执行顺序

Deferred 是 `RenderForwardClustered` 内部可选的**不透明着色路径**。它沿用 Forward+ 的可见性结果、光簇、阴影图集、深度和场景 HDR 颜色。项目设置决定是否尝试 Deferred，渲染器再按当前视图、本帧实际绘制的内容和设备能力选择路径。可在 `project.godot` 中配置以下两项并重启项目，`opaque_shading` 的默认值为 `0`（Forward+）。[设置注册](../servers/rendering/rendering_server.cpp) · [视图入口与路径选择](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

```ini
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/opaque_shading=1
```

```mermaid
flowchart TD
    A["可见实例、灯光与不透明绘制队列"] --> B["深度/法线预通道、SSAO、SSR、阴影、接触阴影和含探针的光簇"]
    B --> C{"已请求 Deferred 且视图、资源和全部不透明绘制通过检查？"}
    C -->|是| D["Deferred GBuffer：按原序写标准表面或前向预着色结果，按需附带速度"]
    D --> E["Deferred Lighting：按表面模型延迟着色或复制预着色 HDR"]
    C -->|否| F["Forward Opaque：用原队列写场景 HDR"]
    E --> H{"厂商时域超分有独立动态颜色队列？"}
    H -->|是| I["动态物体写场景 HDR 与速度"]
    H -->|否| G["POST_OPAQUE → 按需绘制天空、复制屏幕纹理 → 前向透明 → 后处理"]
    I --> G
    F --> H
```

`_render_scene` 在不透明颜色阶段选择分支。请求 Deferred 时，先检查视图特性和灯光，再由 `DeferredOpaqueRD::Prepare` 准备本帧资源。`PrepareDeferredDraws` 遍历实际参与颜色阶段的绘制，核对材质、重复实例、顶点与索引资源、图形管线状态（PSO）和间接绘制参数，保存为 `DeferredDraw`。全部通过才开始写 GBuffer。任一项失败，整个视图的本次不透明阶段使用原 Forward+ 队列。透明物体仍在后续前向阶段按原顺序混合，可以与 Deferred 不透明表面共享深度。[准备与提交实现](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) 安全的特殊不透明可按原绘制顺序使用前向预着色变体。原生 TAA 将速度作为第六个颜色附件，时域超分则沿用原有动态颜色与速度队列。

## 2. 模块职责与源码入口

| 要查的行为 | 责任模块与关键入口 |
| --- | --- |
| 哪个视图或物体触发回退、最后提交了什么 | `RenderForwardClustered` 组织帧阶段。`GetDeferredViewFallback` 检查环境，`PrepareDeferredDraws` 检查绘制，`DrawDeferredGeometry` 提交几何。[渲染主流程](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) |
| 材质能否进入 GBuffer | `SceneShaderForwardClustered` 根据编译后的材质特性设置 `bDeferredSurface` 和 `bDeferredTerrainSurface`，通过 `PIPELINE_VERSION_GBUFFER` 选择几何变体。几何着色器先运行原材质表达式，再写五个附件。[材质判定](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp) · [GBuffer 写入端](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) |
| 纹理由谁分配、如何绑定、何时绘制光照 | `DeferredOpaqueRD` 检查设备附件上限和格式用途，向当前视图的渲染缓冲申请纹理，使用缓存取得帧缓冲与绑定集。`Lights` 携带同帧灯光、阴影与采样配置，`Frame` 保存本次提交所需的帧缓冲、管线和绑定集；`DrawLighting` 提交全屏三角形。[资源结构](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.h) · [资源与绘制实现](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp) |
| 为什么某个像素受光或处于阴影 | `deferred_lighting.glsl` 解码 GBuffer，重建视空间位置，按实例灯层与光簇累加光照，输出 HDR。局部光阴影与方向光级联均与 Forward+ 复用采样代码。[光照入口](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl) · [局部光](../servers/rendering/renderer_rd/shaders/scene_forward_lights_inc.glsl) · [方向光级联](../servers/rendering/renderer_rd/shaders/directional_shadow_cascades_inc.glsl) |

## 3. 几何与光照之间的数据契约

五个颜色附件属于当前视图的 `deferred_opaque` 资源上下文，按内部渲染分辨率分配和复用。几何阶段同时挂载视图深度，按是否执行过深度预通道决定加载或清除深度。光照阶段将该深度作为纹理采样，用逆投影重建位置，写入场景现有的 HDR 颜色目标。[附件与帧缓冲定义](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp)

| 槽位 / 资源名 | GPU 格式 | 几何写入、光照读取的内容 |
| --- | --- | --- |
| 0 · `albedo_specular` | RGBA32F | 模型 1 写底色与 `specular`。模型 2 写原前向材质完成光照和雾后的 HDR RGBA。 |
| 1 · `normal` | RG32F | 八面体编码的视空间着色法线，用于 BRDF 和法线贴图效果。 |
| 2 · `surface` | RGBA16_UNORM | 依次为粗糙度的低 16 位、金属度、环境遮蔽（AO）、AO 对直接光的影响。 |
| 3 · `emission` | RGBA16F | RGB 为经过曝光归一化的自发光，A 无损携带粗糙度高 16 位（加 0x0400 后按 FP16 位型写入）。 |
| 4 · `instance` | RG32_UINT | 第一字保存完整 32 位实例灯层掩码。第二字低 8 位为覆盖与着色模型标记（0 背景、1 标准表面、2 前向预着色），随后两个 12 位字段保存几何法线，用于阴影偏置。 |

粗糙度按 IEEE 754 单精度位型拆成两段。全屏光照用整数拼回原值，避免量化误差淹没很弱的 SSAO 响应。着色法线和几何法线分开存储，使法线贴图能改变高光而保持阴影偏置使用表面几何方向。几何阶段只清零第 4 个颜色附件；没有几何写入的像素标记为 0，光照阶段跳过这些像素，保留背景。五个附件合计 **48 字节/像素**，1920×1080 时约 **94.9 MiB**，此数按格式计算，未计共享深度、HDR、驱动对齐及其他资源。[编码端](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [解码端](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

## 4. 灯光、阴影与 GPU 地形

**光照与阴影。** 方向光逐灯检查实例灯层；点光（Omni）和聚光（Spot）使用当前视图的光簇。全屏光照合成 Burley 漫反射、GGX 镜面反射、受支持的环境光和自发光。方向光使用已有图集与级联分割、混合及距离淡出，支持 PCF、有限光源软阴影和屏幕空间接触阴影。Omni 与 Spot 读取局部阴影图集。无局部灯、单方向光、普通无阴影点光等组合有专门的着色器分支；例如，一盏投影太阳与 64 盏零尺寸无阴影点光共存时，点光仍可跳过局部阴影采样。[灯光分类与参数准备](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [光照着色器](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

**GPU 地形有两种提交入口。** 下表中的“外部注册”指缓冲由渲染器的调用方提供，与代码提交人无关。

| 入口 | 可见几何怎样写入 GBuffer | 阴影怎样处理 |
| --- | --- | --- |
| 产品内置 Terrain3D | 模块向渲染器登记 GPU 剔除调度。实际瓦片由间接 MultiMesh 提交，`IsNativeTerrainDraw` 匹配已登记的变换缓冲、命令缓冲和材质，再用原地形材质写 GBuffer。仅登记调度的记录不会重复画一次。 | 沿用地形针对阴影视图选择的瓦片和间接命令。[产品模块](../modules/terrain_3d/Terrain3DGPUDriven.cpp) · [原生绘制识别](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) |
| 调用方直接注册缓冲 | 调用 `gpu_driven_terrain_configure` 提供顶点数组、索引数组与间接命令。`RenderGpuDrivenTerrains` 将符合视图条件的绘制加入同一份预检清单。 | 调用方可提供独立的阴影命令缓冲与偏移。仓库基准用例分别提供颜色和阴影命令，验证两种提交均生效。[接口验收用例](../samples/deferred-benchmark/raw_terrain_fixture.gd) |

## 5. 支持边界与定位方法

方向光、Omni、Spot、受支持的阴影以及上述 GPU 地形都可以进入 Deferred。同一视图中出现以下任一条件时，仍可能触发整视图的不透明阶段回退。

| 检查层级 | 代表性触发条件 |
| --- | --- |
| 视图与环境 | 反射探针的六面捕获、多视图、MSAA、VRS、SSIL、独立镜面缓冲、VoxelGI／SDFGI、可见贴花和体积雾等仍会回退。普通相机可以采样已发布的探针和当前有效的 SSR。已接入 SSAO、天空图像照明、普通雾、原生 TAA 和经验证的时域超分组合。 |
| 灯光 | 出现面积光等未实现的灯型，或灯光带投影纹理。常规阴影图集和方向光接触阴影已有独立支持。 |
| 不透明绘制 | 特殊材质可在同一 GBuffer 绘制中执行原前向着色，透明沿用原有队列。模板、自写深度、部分变形实例、粒子、lightmap、材质链与淡入淡出等受门禁保护。视图中全部绘制均需前向着色时，直接使用原前向队列。 |
| 设备与资源 | 设备的同时颜色附件数少于 5（使用原生 TAA 的 GBuffer 速度变体需要 6 个）、附件格式缺少所需用途、深度不可采样，或当前帧所需管线与资源绑定未就绪。 |

排查时以 `--verbose` 启动，查找 `Deferred opaque viewport`。渲染器在首次判定或回退原因变化时输出视口 ID 和原因。GPU 时间戳出现 **`Deferred GBuffer → Deferred Lighting → Deferred Opaque End`** 才表示该帧实际执行 Deferred。仅出现 `Deferred Opaque Prepare` 表示尝试过该路径；若随后出现 `Forward Opaque`，应按该视口的回退原因定位。[回退条件与时间戳](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

## 6. 方向光、阴影与地形阶段的性能基线

以下为已有的 Windows Vulkan、RTX 2070 SUPER、1920×1080 验收数据。两条路径使用同一构建与场景，每组交替运行三轮，每轮预热 450 次并采集 300 个有效 GPU 提交。表格取各轮**完整视口 GPU 帧时 P50 的中位数**。

| 场景 | Forward+ | Deferred | Deferred 帧时变化 |
| --- | ---: | ---: | ---: |
| 普通网格，1 盏投影方向光 | 0.510 ms | 0.509 ms | 在重复测量波动内持平 |
| 原生 GPU 地形，1 盏投影方向光 | 2.099 ms | 1.339 ms | 降低 36.2% |
| 同一地形与方向光，再加 64 盏普通点光 | 8.213 ms | 4.956 ms | 降低 39.7% |
| 平板与金属球，64 盏普通点光 | 3.095 ms | 2.749 ms | 降低 11.2% |

地形、方向光和 64 盏点光的组合曾在通用光照分支耗时过高。按实际灯型和阴影配置特化后，Deferred 光照段由 7.634 ms 降至 3.150 ms。画质验收覆盖 16 组场景，非边缘线性 HDR 相对误差 P95 的最大值为 0.112%。复测时应同时核对实际路径标记、整视口帧时与 HDR 对照；这些数据的适用范围为上述硬件、分辨率与场景。[测试场景与复测命令](../samples/deferred-benchmark/README.md) · [结构化结果](../data-collection/issue2251-deferred-shadows-terrain/results.json) · `measurements.zip`（采集原件）
