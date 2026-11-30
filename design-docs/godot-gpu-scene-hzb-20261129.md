# 桌面 Forward+ 的 GPUScene 层次深度遮挡剔除

需求 ID 为 `godot-gpu-scene-hzb-20261129`，类别为 `type:requirement`，关联 Issue 待创建。目标是在已有 GPUScene 上增加 HZB，并在可重复的复杂三维遮挡场景中验证正确性与整帧代价。

## 仲裁结论

**只允许当前视图、当前绘制调用已经写下的深度决定剔除。** 对普通 GPUScene（A），复用已有单采样深度预通道；对常驻 GPUScene（B），把原有颜色绘制从完整批次边界切成前后两段。前段按原顺序写真实颜色和深度且只画一次，后段使用这份深度。这样开门、切镜、同一帧渲染两个视口时，都能从本次调用的真实深度开始。[颜色提交](../servers/rendering/renderer_rd/forward_clustered/GPUSceneHZBForward.cpp) · [既有 GPUScene 设计](godot-rd-gpu-scene-20261129.md)

| 路径 | 提供深度的工作 | 可以省掉的工作 | 失败时如何继续 |
| --- | --- | --- | --- |
| A，有可采样的实际预通道 | 已有 Forward+ 深度绘制；随后照常加载这个主深度 | 被遮挡的颜色实例，包括顶点处理。已有预通道的成本仍在 | 使用已备好的全视图原 GPUScene 参数 |
| B，原本无预通道 | 第一个完整原批的颜色和深度；保留原 PSO、LOD、采样格和实例行 | 后续批次中被前段挡住的实例 | 前段提交前可以整视图旁路；提交后始终加载原附件，仅执行预备好的后段 |
| 无有效来源、批次不可切或状态不兼容 | 继续原 A/B 或引擎路径 | 无 HZB 收益 | 维持原批次与像素语义 |

现有 B 的 depth shader 使用旧顺序实例行，color 的 resident 行按稳定槽寻址；直接解除 B 对预通道的限制会使两个 pass 读到不同实例。将私有遮挡物重画一次还需证明私有覆盖一定落在主深度的真实覆盖内，包括简化 shadow mesh、镜像和深度偏移。真实颜色前缀消除了这两项依赖，代价是一次 render pass 切换及附件 STORE/LOAD。只接受已有完整批，单大批场景保持原提交。[B 的资格与绘制行](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [常驻槽和旧行的 shader 选择](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered_inc.glsl)

## Unreal 源码与本引擎的对应关系

对照本地 Unreal Engine 5.8.0 源码，Git `04cc39a45f54364d78a25b35e077a443dcc4bc5d`。本引擎在 `aab89dc65247612104c8e2ee951410968a91b57a` 的工作树上已有 GPUScene A/B 改动。

| Unreal 的具体实现 | 这里采用的部分 |
| --- | --- |
| `BuildHZB` 按 ViewRect 计算物理尺寸，按需生成 furthest/closest，计算路径可一次生成多层；reverse-Z 下 furthest 用 min，closest 用 max | 遮挡只建 furthest R32F。首版每层独立 dispatch，便于取证与检查读写依赖。[建塔入口](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/SceneTextureReductions.cpp:111>) · [归约着色器](<F:/UnrealEngine/Engine/Shaders/Private/HZB.usf:276>) |
| `GetScreenRect`、`MipLevelForRect` 考虑量化后的 texel 对齐，`IsVisibleHZB` 在候选最近深度大于等于区域最远遮挡深度时保留它 | 用完整的闭区间覆盖选 mip；边缘、同深度、近裁面和数值不确定全部保留。[屏幕矩形和选层](<F:/UnrealEngine/Engine/Shaders/Private/Nanite/NaniteHZBCull.ush:40>) · [深度比较](<F:/UnrealEngine/Engine/Shaders/Private/Nanite/NaniteHZBCull.ush:195>) |
| 普通实例剔除可绑定 `PrevHZB`，用上一帧的实例和视图变换投影，跳过跨近裁面情形并向近端修正 FP16 深度。Nanite 另有 main/post 两阶段重测；两者是不同消费者 | Godot 首版在同一视图的有效深度上判断。后续若以历史猜测先画哪些批，猜测只影响预算；要按历史拒绝绘制，就必须在同帧对所有暂拒项做最终确认。[普通实例绑定](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/InstanceCulling/InstanceCullingContext.cpp:860>) · [实例投影与比较](<F:/UnrealEngine/Engine/Shaders/Private/InstanceCulling/BuildInstanceDrawCommands.usf:205>) · [按视图输出历史](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/DeferredShadingRenderer.cpp:499>) · [Nanite 两阶段](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/Nanite/NaniteCullRaster.cpp:6938>) |

Godot 现有 CPU 遮挡使用光线查询并维护 CPU 深度层次；SSAO/SSIL 还有自己的按效果组织的线性深度。它们的生产者、深度单位、布局和用途均不同。新的 GPUScene 路径直接采样当前 Forward+ 的设备深度。[CPU 遮挡层次](../servers/rendering/renderer_scene_occlusion_cull.cpp) · [光线查询](../modules/raycast/raycast_occlusion_cull.cpp) · [屏幕空间效果深度](../servers/rendering/renderer_rd/effects/ss_effects.cpp) · [Godot 设备深度约定](https://docs.godotengine.org/en/stable/tutorials/shaders/advanced_postprocessing.html)

## 深度与可见性契约

1. **建塔。** reverse-Z 近处为 1、远处及清屏为 0。首层用源深度每 2×2 个采样点的最小值，物理尺寸各轴取 `next_pow2(ceil(size/2))`；奇数边界的虚拟像素和 padding 清 0。源轴本来为 1 时复制唯一采样。更粗层继续取 min，直至 1×1。无效值按 0 处理。禁止线性滤波、平均、中央点抽样，均可能填平门缝。R32F 整棵塔的理论容量在 1920×1080 为 5.33 MiB、3840×2160 为 21.33 MiB，每个同时保有缓存的视口分别计算，不含驱动分配对齐。
2. **投影。** 用与实际 VS 相同的 FP32 view 和经 `set_depth_correction(flip_y)` 修正的 projection。投影可信世界 AABB 的八角；整个盒都在正 w、近远裁面安全区内时才计算区间。按保守包络外扩投影及像素边界，用候选可能的最大设备深度作最近深度上界。包围盒跨近面、相机在盒内、非常规数值、包络触及屏幕边或无法认证的数据均继续绘制。[上传到绘制 shader 的矩阵](../servers/rendering/renderer_rd/storage_rd/render_scene_data_rd.cpp) · [深度状态及 EQUAL 变体](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp)
3. **比较。** 对投影矩形先构造有符号闭区间，左右边采取向外的 floor 和 ceil。源坐标映射到塔第 L 层时右移 L+1 位；选择覆盖的 texel 在每轴至多两个的最细层，整数采样全部至多四个 texel 取 min。只有 `候选最近深度上界 + 安全裕量 < 区域遮挡深度下界` 才从列表移除。某个采样是背景时，其值 0 会保留候选。一个对象先前写过自己的深度时，相等也会保留。
4. **准入。** 限桌面单精度 Forward+、无抖动的单透视、单采样、完整内部视口、普通不透明颜色。需要原 GPUScene 视锥路径。若主深度在采样之后有机会被清除、被反向比较写远，或绘制具有 stencil、材质反馈等可观察副作用，整段旁路。只有可信未压缩刚性索引网格、受限变换和可认证边界参与拒绝。初始数值域限制局部坐标绝对值不超过 32、模型线性部分每个元素不超过 8、平移和相机坐标不超过 512；以此约束 FP32 世界盒与实际 model-view 乘序差，并在 view/clip 区间向外留余量。不符合数值域的对象仍参加原视锥处理。原 B 的场景限制保持有效，动态网格、深度改写、时间形变等场景不作为首版推广范围。

数学核对采用有限网格的逐像素枚举。7 组尺寸含 1×N、N×1、奇数边和非方形；分别使用恒定深度、中央单像素空洞、定种子随机深度。对 14,235 个闭区间和 9 个候选深度逐个对照，共 128,115 次比较，其中层次判定 20,204 次遮挡，全数满足逐像素严格条件。该检查只覆盖整数布局、归约及比较；浮点投影、真实深度附件和驱动同步另行实测。

## 执行接口与默认策略

- 每个 Forward+ 渲染缓冲持有自己的塔分配。一次渲染调用只接收当次成功建塔的视图凭据。分辨率/格式变化重新校验或分配，丢弃上一代凭据。两相机即使处于同一游戏帧，也不能相互借用塔。
- RD 顺序为深度写入 → sampled 深度 → 各 mip 的 storage 写和下一层读取 → 整链 sampled → 候选剔除 → remap 与 indirect args → 颜色情形下 LOAD 主附件。保持原候选布局、稳定槽、原 repeat 内 ordinal、每批 remap 起点、20 字节 indexed indirect ABI。已备好的视锥参数是独立资源，晚期失败时可直接消费。运行不需要 CPU 读回；验证模式另行读取间接参数。[RD 资源及派发](../servers/rendering/renderer_rd/forward_clustered/GPUSceneRD.cpp) · [实例剔除与压实](../servers/rendering/renderer_rd/shaders/forward_clustered/gpu_scene_cull.glsl)
- 项目开关为 `rendering/renderer/forward_plus/gpu_scene_hzb`，默认关闭。A 同时启用 `gpu_scene_culling` 并使用实际深度预通道；B 同时启用 `gpu_scene_resident_culling` 并满足其场景准入，两者都可与 `gpu_scene_batching` 组合。静态 GPUScene 数据零上传不等于 HZB 零成本；建塔、额外 dispatch、附件重载、预算不足导致的漏剔都计入整帧。

常驻路径自测使用以下 `project.godot` 设置。改动后重启项目。要试普通路径，将 `gpu_scene_resident_culling` 关闭，开启 `gpu_scene_culling` 和深度预通道。渲染器仍会按视图和材质逐次检查资格。

```ini
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/gpu_scene_batching=true
renderer/forward_plus/gpu_scene_resident_culling=true
renderer/forward_plus/gpu_scene_hzb=true
driver/depth_prepass/enable=false
occlusion_culling/use_occlusion_culling=false
```

## 十轮评审记录

主代理主持，`gpt-6.2-sol` 提案，`gpt-6.2-astra` 评审，原 Sol 每轮回应后计数。下表记录对最终设计有影响的决定。

| 轮 | 议题 | Astra 提出的检验 | Sol 回应与仲裁结果 |
| ---: | --- | --- | --- |
| 1 | 深度时序 | 现有 B 排斥预通道且两条路径实例行不同 | M1 只复用 A 的真实预通道，B 单独解决深度来源 |
| 2 | 反向深度、奇数边 | 孔洞、NaN、1×N、矩形跨 texel 对齐线可能误剔 | 取 min，奇边补 0、恒 1 轴复制、枚举全部覆盖 texel |
| 3 | 投影误差 | 28 字节常驻世界盒不能证明任意变换下的 VS 精度，EQUAL 也需保留平局 | 限定认证数值域，外扩 FP32 包络；超域按原路径处理；设备边界单列验证 |
| 4 | B 的遮挡物 | 私有网格的覆盖与原来的 shadow/color 覆盖可能不同 | 改用一次真实颜色前缀，保序、原附件 STORE/LOAD，只裁后缀 |
| 5 | 历史与重入 | 同一个游戏帧可能有两个相反视图 | 每调用验证生产者和资源代；首版只用当帧 |
| 6 | 提交与回退 | 前缀提交后整视图恢复会重复绘制；ordinal 在原 repeat 内 | 使用独立的原视锥参数和同一已备绑定，晚期失败只提交后缀 |
| 7 | RD 资源依赖 | shared mip 和整链读取必须建立真实 alias 依赖，建塔失败不可复用历史 | 每层显式资源、分视口缓存、成功后发布代号；两后端分别测 |
| 8 | 性能归因 | 建塔、额外 render pass 及低遮挡工况可能抵消可见数下降 | 比较同路径 HZB 关闭/开启，B 另设只切段对照；计时关闭读回 |
| 9 | 误剔检测 | 相同可见总数可能隐藏两个对象互换，颜色截图也不是原生深度读回 | 逐像素参照、门洞可见物、独立 mip oracle 分别验收 |
| 10 | 启用标准 | 同卡两个 API 没有覆盖其他驱动和 GPU | 正确性错误阻断，保留默认关闭，按后端和实际样本报告收益与缺口 |

## 设备验收与证据

在同一候选上分别验证 Vulkan 和 D3D12。先做正确性对照，再移除诊断做计时。使用带实墙、门洞和多排独立物体的可重放场景；同时保留开阔对照、动态遮挡、镜头变化及故障回退。A 比原 A，B 比原 B，并分开记录 B 只切段的成本。按进程配对和固定视图报告整帧、CPU、GPU 的分位数；逐项区分已执行与未覆盖。先前 10,000 节点的 6,488 个可见项只证明视锥剔除，不能作为 HZB 基准。[原 GPUScene 实测基线](../data-collection/gpu-scene-resident-20261129/README.md)

两条路径已接入并通过 Windows 编辑器实机验收。以 1,140 个网格的双库房作为可重放用例，闭门首帧将 571 个视锥内实例减至 274 个。RTX 2070 SUPER 的 Vulkan 和 D3D12 均通过颜色与可见片元深度对照、原生深度附件重载、逐 mip 回读、投影边界以及整视图/后段回退。低面数仓库虽然剔除了实例，GPU P95 仍上升；改用每货箱 3,072 个三角形，闭门时常驻路径 GPU P95 配对中位差分别为 −0.056 和 −0.055 ms。结论只覆盖这块卡和这些镜头，保留默认关闭。[自测报告、性能数据和复跑命令](../data-collection/gpu-scene-hzb-20261129/README.md)
