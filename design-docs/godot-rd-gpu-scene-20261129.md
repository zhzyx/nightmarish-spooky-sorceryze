# 桌面 Forward+ 的轻量 GPUScene、自动合批与实例剔除

本次发布关联 [GitHub #2263](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2263)。范围覆盖普通网格自动合批和常驻实例数据、同视图 HZB、MultiMesh 逐实例剔除与 LOD，以及跨 MultiMesh 合批。

需求 ID 为 `godot-rd-gpu-scene-20261129`，类别为 `type:requirement`。本文记录 Unreal 源码分析、Sol 与 Astra 十轮讨论后的设计，以及阶段 A 和阶段 B 首个受限配置的实现。

## 仲裁结论

把 GPUScene 接在 **Godot 桌面 Forward+ 的不透明几何提交**。CPU 保留材质、实际 PSO、顶点与索引资源和绘制顺序的决定权。渲染线程管理稳定实例身份，GPU 从每批候选中剔除不可见实例、按原顺序写可见映射和间接绘制参数。现有多个普通 `MeshInstance3D` 即可自动进入一批，无需修改场景或转成 `MultiMesh`。

| 交付 | 候选从哪里来 | 能验证的结果 |
| --- | --- | --- |
| A．接通第一个颜色 pass | 保留 CPU 物体级可见列表。在已排序的不透明 surface 上，合并实际状态相同的相邻绘制。用可信的单个 surface 包围盒进一步裁掉整项 | 跨节点自动合批、原实例身份和 shader 语义、每批 GPU 可见数驱动真实 indirect draw。可用跨深度层和分离子网格两个夹具分别验收 |
| B．常驻场景与普通单 surface 实例剔除 | 在符合资格的视图中，CPU 只以空间组的保守包围盒取得候选。相交组成员直接进入 GPU 精裁 | 即使每个 mesh 只有一个 surface，也能由 GPU 从一组独立实例中留下可见子集。稳定帧只上传发生变化的常驻数据 |
| 扩展 | 按需接入深度、速度、Deferred GBuffer 和各阴影视图，再评估遮挡剔除 | 每个消费者单独证明可见性、顺序和历史一致，并用整帧数据决定启用范围 |

**A 是可独立交付的纵向验证，A+B 才是本方案的生产目标。** 老引擎已有相邻实例合批，也已在 CPU 上做视锥剔除。给既有批次换成 indirect 不会自动减少命令。在已有 CPU 结果上用相同包围盒再裁一次，也不会减少常规几何量。

## 阶段 B 实现与复现

场景以 16 个世界单位划格，按实例世界 AABB 中心分配唯一归属。每格缓存所有成员包围盒的并集。相机遍历格子，只对格盒做 CPU 视锥测试，逐项检查图层和材质资格。通过的整个格子进入已有的 Forward+ 不透明列表排序。对象登记、移格、隐藏与删除会使空间布局失效。首版在下次收集前重建整个布局，并借助已有场景 BVH 排除边界重叠的网格。[场景收集](../servers/rendering/renderer_scene_cull.cpp)

每个进入渲染的实例获得稳定槽，两个常驻缓冲分别保存世界 AABB 和完整绘制行。GPU 对当次视图的候选做六面测试，按输入顺序写入可见槽和间接参数的 `instance_count`；颜色通道从槽读取变换、材质实例参数及解码数据。对象释放时归还槽，新增对象在进入新绘制之前发布数据。静止帧可复用两张常驻表，CPU 仍需打包比较候选绘制行、排序及构建每视图候选和批次。缓冲增长会重新上传该表，RD 负责旧资源的在途退休。[常驻缓冲和上传](../servers/rendering/renderer_rd/forward_clustered/GPUSceneRD.cpp) · [Forward+ 提交](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

在单精度桌面 Vulkan 或 D3D12 测试项目中设置以下项目项并重启。加入 `renderer/forward_plus/gpu_scene_batching=true` 可同时跨原绘制批次合批。单独打开常驻剔除也可以工作。

```ini
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/gpu_scene_resident_culling=true
driver/depth_prepass/enable=false
```

首版只接单透视、不透明颜色通道以及包围盒互不重叠、无 LOD 的刚性普通单 surface 索引网格。带运动矢量、MSAA、CPU 遮挡剔除、额外几何预通道、原生 GPU Terrain 或 RVT 的视图回退。有其他空间对象、非可信几何边界、依赖原始 `INSTANCE_ID` 的候选等情况，也会使整视图走原收集与提交。间接资源准备失败时，颜色通道用 CPU 视锥过滤已扩展的候选，并重建常规绘制行。常驻开关默认关闭。[设置说明](../doc/classes/ProjectSettings.xml) · [功能和计时入口](../tests/servers/rendering/verify_gpu_scene_resident.py) · [设备验证及 demo 数据](../data-collection/gpu-scene-resident-20261129/README.md)

## 阶段 A 实现与设备验收

普通 `MeshInstance3D` 继续走引擎已有的物体级 CPU 可见性和排序。进入 Forward+ 不透明颜色 pass 后，兼容的相邻刚性索引绘制可跨深度层合并。每个候选保留源实例数据行和原绘制内的 `INSTANCE_ID`。开启剔除时，GPU 用每个 surface 的世界空间 AABB 测试六个视锥面，按输入顺序压实可见项，写入该批次的索引绘制参数。几何包围盒不可信时保留候选，包括通过公开 RD 接口取走顶点缓冲后可能发生的外部写入。[批次准备与颜色提交](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [RD 资源及 CPU 参考实现](../servers/rendering/renderer_rd/forward_clustered/GPUSceneRD.cpp) · [GPU 剔除与保序压实](../servers/rendering/renderer_rd/shaders/forward_clustered/gpu_scene_cull.glsl)

**启用方法。** 在测试项目的 `project.godot` 设置以下项并重启。两个开关独立，默认均为 `false`。适用范围是单精度 Vulkan 或 D3D12、单视图、无 MSAA、无运动矢量和时域抖动的原生 Forward+ 普通颜色通道。Deferred、阴影、探针及含顶点形变的材质继续使用原提交路径。[设置文档](../doc/classes/ProjectSettings.xml)

```ini
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/gpu_scene_batching=true
renderer/forward_plus/gpu_scene_culling=true
```

**图像与绘制。** 在 RTX 2070 SUPER 上使用同一份 Windows 编辑器分别跑 Vulkan 和 D3D12。小场景包含跨深度层的普通节点、部分可见的双 surface 网格，以及用原始 `INSTANCE_ID` 显色的材质。下表两后端结果相同，八次整图 PNG 的 SHA-256 一致。单独的顶点缓冲夹具从视锥外将顶点移入视野，两个后端开关前后的图像均相同，目标像素均由黑色变为品红。[候选程序与设备](../data-collection/gpu-scene-forward-20261129/final/candidate.json) · [Vulkan 绘制记录](../data-collection/gpu-scene-forward-20261129/final/vulkan-both.json) · [D3D12 绘制记录](../data-collection/gpu-scene-forward-20261129/final/d3d12-both.json) · [外部顶点写入夹具](../tests/servers/rendering/verify_gpu_scene.gd)

| 模式 | 颜色绘制 | 进入绘制的实例项 |
| --- | ---: | ---: |
| 原路径 | 6 | 11 |
| 仅自动合批 | 4 | 11 |
| 仅 GPU 剔除 | 6 | 9 |
| 自动合批与 GPU 剔除 | 4 | 9 |

另一个 `ArrayMesh` 夹具给同一 surface 配置两组互不重叠的几何，基础 LOD 是 6 索引方块，远处 LOD 是 3 索引三角形。近处方块、远处三角形、负缩放和材质覆盖的八个像素探针都符合预期。两后端各跑原路径与双开模式，四图 SHA-256 相同。两后端的独立 RenderDoc 回放都确认四条间接命令实际取 `6、3、3、3` 个索引，每条画一个实例。LOD、镜像和材质变化均保留了各自的绘制状态。[Vulkan LOD 记录](../data-collection/gpu-scene-forward-20261129/final/vulkan-both-lod.json) · [D3D12 LOD 记录](../data-collection/gpu-scene-forward-20261129/final/d3d12-both-lod.json) · [LOD 抓帧参数](../data-collection/gpu-scene-forward-20261129/final/renderdoc-lod.json)

RenderDoc 在两后端的主视图都捕获到一次 `4×1×1` 的 compute dispatch 和四条 indexed indirect draw。每条取 36 个索引，实例数依次为 `2、2、2、3`。回放确认同一份可见映射和参数缓冲分别从 compute 写入转为顶点读取和间接参数读取。Vulkan 抓帧包含诊断回读，D3D12 抓帧关闭了回读。[RenderDoc 事件、屏障和复现命令](../data-collection/gpu-scene-forward-20261129/final/renderdoc-main-view.md)

独立的设备测试直接编译生产 compute shader，对 208 个候选逐字比较可见映射、间接参数和哨兵区。六批的幸存数均为 `[0, 3, 0, 46, 17, 1]`，覆盖空批、全裁、跨 64 项分块、非零索引起点和负 base vertex。日常渲染直接消费 GPU 结果。测试时可用 `GODOT_GPU_SCENE_VERIFY=1` 读回计数，或在剔除开启时用 `GODOT_GPU_SCENE_CPU_REFERENCE=1` 替换成同粒度 CPU 判定。视口 primitives 统计仍按 CPU 候选估算，剔除量以间接参数为准。[设备测试](../tests/servers/rendering/verify_gpu_scene_compute.gd) · [Vulkan 结果](../data-collection/gpu-scene-forward-20261129/final/compute-vulkan.txt) · [D3D12 结果](../data-collection/gpu-scene-forward-20261129/final/compute-d3d12.txt)

**性能决策。** 1 万个节点、双 surface 部分可见场景中，CPU 同粒度参考与 GPU 均将 20,000 个候选压到 11,200，绘制从 6 次降到 2 次。下表是 960×540、关闭垂直同步时的实际帧间隔 P95，以毫秒计。每种模式交错跑两次，每次预热 90 帧、采样 180 帧。路径核对和计时分进程执行，计时关闭验证读回。[Vulkan 原始统计](../data-collection/gpu-scene-forward-20261129/final/vulkan-benchmark-summary.json) · [D3D12 原始统计](../data-collection/gpu-scene-forward-20261129/final/d3d12-benchmark-summary.json)

| 后端与场景 | 原路径 | 同键合批与 CPU 精裁 | 同键合批与 GPU 精裁 |
| --- | ---: | ---: | ---: |
| Vulkan，单 surface 全可见 | 2.026 | 3.656 | 3.023 |
| Vulkan，双 surface 部分可见 | 3.073 | 7.129 | 4.363 |
| D3D12，单 surface 全可见 | 2.009 | 2.995 | 2.800 |
| D3D12，双 surface 部分可见 | 2.959 | 6.496 | 4.437 |

本机这两种负载的帧间隔 P95 均上升，因此维持默认关闭。按当前数据布局，双 surface 场景每次颜色提交仅候选上传就有 `20,000 × 36 = 720,000` 字节。两个批次只派发两个工作组，由各组依次扫描每块 64 项。这两个成本可以从实现和批次数推算，各自占了多少毫秒仍需分项计时。进入 B 前，应分别测量候选准备、缓冲分配与上传、大批次的 GPU 利用率，再评估常驻槽和空间组能实际节省多少 CPU 工作。10 万节点、跨设备的启用阈值及阶段 B 的槽复用仍待验证。

在仓库根执行以下命令可重跑功能夹具与三路基准。第一个参数使用当前工作树编出的编辑器，第二个参数是本次新结果的输出目录。[测试入口](../tests/servers/rendering/verify_gpu_scene.py)

```powershell
py -3.11 tests/servers/rendering/verify_gpu_scene.py bin/godot.windows.editor.x86_64.exe .planning/gpu-scene-recheck
py -3.11 tests/servers/rendering/verify_gpu_scene.py bin/godot.windows.editor.x86_64.exe .planning/gpu-scene-recheck --benchmark
```

## 一、Unreal 源码如何把三件事连起来

本地读取 UE **5.8.0**，提交 `04cc39a45f54364d78a25b35e077a443dcc4bc5d`。下列链接指向本机检出的实现。Epic 的公开接口文档可用于异机核对阶段职责。[Epic Mesh Drawing Pipeline](https://dev.epicgames.com/documentation/unreal-engine/mesh-drawing-pipeline-in-unreal-engine) · [Epic FInstanceCullingContext](https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/Renderer/FInstanceCullingContext?application_version=5.8)

| 源码路径和符号 | 源码行为 | 本项目取舍 |
| --- | --- | --- |
| `FGPUScene::AddPrimitiveToUpdate / UpdateInternal / UploadGeneral`，`AllocateInstanceSceneDataSlots` | 以持久 primitive 索引记录 dirty 状态，为实例分配连续槽，按变化组织上传，并向 shader 提供场景缓冲 | 保留稳定槽、脏更新、资源依赖失效。普通 mesh 的一个渲染实例只占一条实例记录，共享网格的 surface 描述另存。[GPUScene.cpp](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/GPUScene.cpp:767>) · [分配入口](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/GPUScene.cpp:1825>) |
| `FMeshDrawCommand::MatchesForDynamicInstancing`，`FInstanceCullingContext::SetupDrawCommands` | 匹配 pipeline、stencil、shader bindings、顶点流和索引范围等。随后按相邻 state bucket、culling payload 和直接/间接绘制条件收缩命令 | 合批依据是本 pass 最终生效的绘制状态。mesh/material 同名或排序哈希相等都不充分。[绘制等价条件](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Public/MeshPassProcessor.h:1267>) · [命令合并](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/InstanceCulling/InstanceCullingContext.cpp:1546>) |
| `BuildRenderingCommands`，`InstanceCullBuildInstanceIdBufferCS`，`SubmitDrawCommands` | 为绘制准备 indirect 参数及 ID 输出区，compute 加载实例和 primitive，按 view 判断；支持视锥、条件式 HZB 和保序压缩路径。普通路径累加每条命令的实例数，提交端使用该命令的参数偏移 | 每批有自己的输出区及计数。首版做保序视锥剔除，省去 HZB、全局命令排序和跨 PSO 的 GPU 调度。[命令准备](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/InstanceCulling/InstanceCullingContext.cpp:691>) · [可见性和写出](<F:/UnrealEngine/Engine/Shaders/Private/InstanceCulling/BuildInstanceDrawCommands.usf:117>) · [保序路径](<F:/UnrealEngine/Engine/Shaders/Private/InstanceCulling/CompactVisibleInstances.usf:79>) · [提交](<F:/UnrealEngine/Engine/Source/Runtime/Renderer/Private/InstanceCulling/InstanceCullingContext.cpp:1729>) |
| `GetSceneDataIntermediates` 的 instance-culling 分支 | 用 draw 内实例号与输出区偏移查可见 ID，读 instance，再经 primitive ID 读 primitive 数据 | 复用这层间接寻址。物体槽号、颜色 pass 的数据行、shader 对外可见的 `INSTANCE_ID` 各自有明确含义。[SceneData.ush](<F:/UnrealEngine/Engine/Shaders/Private/SceneData.ush:1358>) |

## 二、当前引擎的真实接入点

目标为仓库根的 Godot **4.8.0 beta**，提交 `aab89dc65247612104c8e2ee951410968a91b57a` 加 2026-11-29 当前工作树中的 Deferred、地形与时域改动。仓内独立的 `engine_next` 有另一条 D3D12 cluster culling 路径，当前编辑器的 Forward+ 通过 RenderingDevice 提交，所以下面的改动归入 `servers/rendering`。[引擎版本](../version.py) · [独立运行时的剔除 shader](../engine_next/Rendering/Shaders/GeometryCull.hlsl)

| 当前调用链 | 对接入的约束 |
| --- | --- |
| `RendererSceneCull::_scene_cull` 用场景实例 AABB、图层、可见距离/父级、可选 CPU 遮挡等判断主视图几何。在同一函数维护可见通知、redraw、光照配对/捕获、阴影级联及 SDFGI 等工作 | A 阶段继续消费这份结果。B 抽出被接管的主视图颜色几何入口，逐项清点其他消费者，不能用一次循环级 `continue` 绕掉其副作用。[CPU 判断和几何入列](../servers/rendering/renderer_scene_cull.cpp#L2938) · [阴影与 SDFGI 分支](../servers/rendering/renderer_scene_cull.cpp#L3288) |
| `_fill_render_list` 逐实例确定深度层、fade、GI、motion、各 surface 的 LOD 与列表归属；`_fill_instance_data` 填写每个 pass 的行，再把连续的相同排序键、mirror 和 lightmap specular 条目压成 `repeat` | 保留原 pass 行，其中含前后帧矩阵、GI、图层、实例 uniform 偏移、压缩顶点解码参数、材质反馈等。原有 `repeat` 已能跨节点实例化。[列表与 LOD](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1565) · [实例行与 repeat](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1408) |
| `_render_list_template` 按最终 pass 配置取专用 PSO 或 ubershader、顶点数组和实际 LOD 索引数组，使用 `element_offset + i`，以 `repeat` 发 instanced draw。shader 将解析的实例行传给 fragment | 在开始 draw list 前构建有顺序的提交计划；复用或抽出既有绑定解析，不在 compute 里选材质。新旧模式都由同一处消费。[资源和提交](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L931) · [VS 入口](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl#L775) |
| `PrepareDeferredDraws` 逐成员验证 repeat，准备成功后才提交 GBuffer；Multimesh indirect、原生地形、raw terrain 已有专用命令和索引约定 | 请求 Deferred 的视图首版整体走现有分支，包括其回退 Forward 的情况。Terrain 的 RD compute 流程可参考，地形原始 instance record 和专用 draw 由原提交点持有。[Deferred 路由](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L2951) · [逐成员检查](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L546) · [地形调度](../servers/rendering/renderer_rd/TerrainGPUDrivenRD.cpp#L345) |

## 三、数据布局和更新所有权

以下是拟新增的逻辑结构。A 先使用现有 pass 实例缓冲，B 将跨帧公共数据拆入常驻缓冲。两阶段共用下述 ID 和绘制契约。

| 数据 | 粒度、字段和所有者 |
| --- | --- |
| 实例表 `SceneInstance` | 一个普通几何实例一槽。CPU 句柄为 `{slot, generation}`，标记 scenario 归属，保存 mesh 引用、变换、有效世界包围盒、图层、镜像/可见标志和修订号。B 的 shader 可直接查已拆出的公共字段；上传布局以显式 16 字节分组、C++ 偏移断言及 shader 读回夹具确定 |
| 共享 surface 表 | 以 mesh 资源版本、surface 和 LOD 标识共享几何，保存可信局部包围盒和各 LOD 几何范围。节点的 material override/overlay、材质变体及依赖版本另行解析。PSO、RID、指针留在 CPU 模板中，GPU 仅见数值索引 |
| 视图与 pass 数据 | A 使用原 `SceneState::InstanceData`；B 保留本视图实际 LOD、GI/光照图索引、fade、材质反馈、压缩解码等 pass/surface 数据，分离字段时逐项校验。候选携带实例引用、surface 引用、含 `element_offset` 的源行和旧 run 内 ordinal |
| 每批临时输出 | CPU 批记录包含最终绑定、候选起点与数量、`visibleBase`、`argsOffset`。可见表项为 `{sourceRow, originalOrdinal}`；B 由源行关联本帧发布的实例槽。每帧、每视图、每 pass 独立持有输出及绑定。未接管的 draw 继续读取原来的行 |

在 Forward+ 的 `geometry_instance_create` 分配身份，`set_transform`、历史重置、图层/可见性和 scenario 变更登记实例脏区；mesh、材质、shader 或 LOD 表重建使共享描述和所有关联模板失效。冻结帧快照前应用依赖更新，合并相邻脏区；上传发布成功后才确认对应版本。第二个视图只读同一帧的公共数据。对象移动、传送和停止后上一帧矩阵沿用现有更新时序。释放先移出候选、使旧句柄失效，GPU 完成最后一次引用后才能复用槽；扩容时作为一组发布新 buffer、绑定集和版本。取消帧、分配失败或设备重建时从 CPU 镜像恢复。[实例创建、变换与释放](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L5849) · [surface 依赖重建](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L5307) · [CPU 场景归属](../servers/rendering/renderer_scene_cull.cpp#L857)

## 四、自动合批规则

1. 按已有不透明列表遍历，先执行该 pass 的 inclusion mask、可见数与 shader 资格判断。仅接管普通、刚性、索引三角形的完整 run；任一成员超出覆盖范围，保留整个原 run，并在此截断合并。节点无需共用实例参数值，每个成员仍可从自己的数据行取值。
2. 比较**实际绘制状态**。须同 pass/视图、framebuffer 格式和 sample count、最终 PSO/特化、拓扑、stencil 与动态光栅状态、cull/winding、顶点格式和实际 VA、选中 LOD 的 IA 及范围、材质与所有生效的 set、非实例 push 数据。ubershader 的有效 specialization 与 cull mode 也要比较。保留 render priority 和材质 pass 链等顺序边界。哈希只用于筛选，最后按字段判等。
3. 沿原顺序合并相邻的等价 run，保留每个 run 内的成员次序与原始 ordinal。遇见不兼容绘制即结束本批。首版不作跨障碍重排。例：两片网格共用材质而索引范围不同，发两条 draw；同一网格的不同实例参数若均经源行取值，可以同批。
4. **可复现的合批夹具**：相机前放置两个相同 mesh/material/LOD 的节点，让它们分别落在相邻的四位 `depth_layer`，两者之间没有其他 draw，最终绑定完全相同。旧键含深度层，预期产生两条；新路径保持原序，预期一条、两个实例。另测同层场景，旧路径本来就只有一条，预期仍为一条。以抓帧的真实命令为准。[深度层计算](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1612) · [排序键定义](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.h#L609)

优先支持单视图 Forward Opaque、稳定的标准或经编译器证明兼容的材质。透明、alpha 排序/淡变、next-pass、overlay、stencil 副作用、用户深度/屏幕读写、顶点位置重写、骨骼/形变、粒子、点模拟、MultiMesh、地形、特殊调试模式及未适配的 shader 变体保留原路径。镜像由实际 winding 决定组别，非一致缩放按真实变换计算包围盒。专用管线未就绪时，只在等价的回退变体也经验证后接管。

## 五、Instance Culling 怎样获得有价值的候选

**A．CPU 物体粗裁 → GPU 逐个 surface 实例精裁。** 假设场景放置很多同款建筑，每栋有相隔很远的东、西两个 surface。整栋的 AABB 与视锥相交，CPU 把两者都送进列表；GPU 可以剔除完全在视锥外的西侧 surface 的那一个实例，同批其他建筑的西侧仍可见。这能减少颜色 pass 的实例和顶点工作。普通单 surface 使用与 CPU 相同的盒子时，把它当全通过对照。读取实际 `mesh_surface_get_aabb`，不能用 `InstanceData.compressed_aabb`，未压缩网格在那里填的是单位盒。[实际 surface AABB](../servers/rendering/renderer_rd/storage_rd/mesh_storage.h#L472) · [压缩解码数据的填充](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1499)

**判定式。** 局部盒中心、半轴为 `c, e`，仿射变换的线性部分和平移为 `M, t`。世界中心为 `C=M*c+t`，世界轴对齐半轴为 `E=abs(M)*e`，可处理负缩放、旋转和非均匀缩放。按 Godot 平面外侧为正的约定，对每个有效平面计算 `s=dot(n,C)-d`、`r=dot(abs(n),E)`。仅当某平面满足 `s-r > epsilon` 才裁掉，否则保留；CPU 参照使用完全相同的平面与容差。容差覆盖变换/量化误差，视锥须保守包含实际光栅化投影；无法覆盖 jitter、多眼或大世界精度时直通。custom AABB、extra margin、ignore-culling、位置可被 shader 改写、LOD 边界无法证明、非有限数据均走旧判定，不擅自缩小用户包围盒。双精度构建在相机相对坐标和高低位对拍通过前禁用精裁。[CPU 平面约定](../servers/rendering/renderer_scene_cull.h#L226) · [现有位置精度拆分](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L1461)

**B．CPU 空间组粗裁 → GPU 逐个普通实例精裁。** 在 scenario 侧维护空间组及成员，以拥有者 cell 给每个合资格实例唯一归属。组盒是成员有效世界 AABB 的并集，跨格物体可使组盒变大；超大物体退回逐物体路径。移动/移格、隐藏、删除和替换资源在同一版本发布成员、空间组盒和实例表。每帧按组盒对当前视锥分类。全外跳过该组颜色几何；全内成员通过几何测试；相交组的**全部合资格成员**成为 GPU 输入。三种结果都服从可见开关、scenario、图层和每项准入。cell 只找候选，最终绘制按原 pass 顺序和完整绑定条件分批。

首个可实施的 B 配置限定为单透视、单主视图、Forward Opaque，固定/无 LOD，关闭 CPU occlusion、额外几何预通道与依赖可见对象的额外 pass；普通静态单 surface 三角网格、可信 bounds、材质无顶点改写、discard、深度改写或原始 `INSTANCE_ID` 依赖。先用仅含同一类实例的专用视图，或经保守投影证明与其他绘制无顺序冲突的范围；同深交叠、混合材质顺序、visibility parent/range、可见回调/请求重绘、未完成的配对或历史状态进入旧路径。首测画面安排一部分实例在视锥外，而它们所属 cell 与视锥相交，验证 GPU 确实执行了逐实例选择。

B 在 `RendererSceneCull` 主视图几何收集之前选择候选来源，扩展视图到 RD 的内部输入以同时携带原几何和被接管组。接管成员只从**该视图该颜色 pass** 的旧几何提交中排除。需要传统列表的其他消费者可保留原收集，或者使整个视图回退。实现要保留 CPU 配对、通知、遮挡超时等原语义，尤其 `FLAG_IGNORE_ALL_CULLING` 可越过普通几何条件，首版直接交原路径。为每个 draw range 记录唯一提交者；准备或容量检查失败时，在开始画之前从保留的成员句柄重新执行该范围的旧几何选择和列表准备，已发生的场景副作用只执行一次。如果仍为其他 pass 逐对象判定或重做全量排序，只报告实测的几何/提交收益，不预记 CPU 剔除收益。[主视图条件](../servers/rendering/renderer_scene_cull.cpp#L2976) · [几何加入与后续消费者](../servers/rendering/renderer_scene_cull.cpp#L3283)

要扩大 B 的准入，先证明剔除后相对于旧列表的排序、原 run 的 ordinal、实例历史及 per-view 状态可恢复。对依赖旧 `INSTANCE_ID` 的 shader，未参与旧构表的新候选不能凭槽号推导旧 ordinal。这类材质留在 A 或原路径。Hi-Z 是另一个可独立衡量的后续项目；届时再定义可信深度来源、反向 Z、相机切换、时域遮挡和保守可见策略。

## 六、GPU 写出、shader 读取和 RD 同步

```text
CPU 解析有序绘制范围、批状态、候选及分段容量
  → 上传批描述/候选及已发布的脏数据
  → compute 按批检查每个实例，按输入次序压实
  → Visible[visibleBase ...] 与 IndexedArgs[batch]
  → CPU 为每个批绑定既有 PSO / VA / IA / uniform sets
  → draw_list_draw_indirect(list, true, args, argsOffset, 1, 0)
  → VS 用可见映射查实例数据，光栅化后 PS 使用同一源行
```

- **分配与算法。** 设一批有 `n` 个输入，为其预留恰好 `n` 个输出槽，各批用 CPU 前缀和分段。一批一个 workgroup，按固定宽度分块读取。各线程算保守可见位，共享内存 exclusive scan 求块内偏移，按“前面块的可见数 + 块内偏移”散写，累计总数。尾块越界线程贡献 0，仍参加所有组内 barrier；每次执行覆盖本批计数，零幸存写 0。超长批先拆成连续子批控制并行度，若剖析证明需要，再换多组的分块计数、批内前缀和、稳定散写。用原子抢位会打乱可观察顺序，首版采用保序算法。
- **间接参数。** 每个 indexed draw 占 20 字节，五个 32 位字依次为 `indexCount, instanceCount, firstIndex, vertexOffset(int32), firstInstance`。`indexCount` 取选中 LOD 的实际索引数；`firstIndex/vertexOffset` 与实际绑定的索引/顶点基址一致，避免子范围偏移计算两次。这个 mesh 创建路径的普通 LOD IA 从 0 开始。`firstInstance=0`，每批在 push constant 中显式给 `visibleBase`。用宿主 64 位检查范围、四字节对齐、`argsOffset+20` 和设备限额，才窄化给 RD。命令数量由 CPU 已知，每批一个，零幸存保留一条零实例命令，生产帧无同步读回。[LOD 数量与索引数组](../servers/rendering/renderer_rd/storage_rd/mesh_storage.h#L483) · [当前 IA 创建](../servers/rendering/renderer_rd/storage_rd/mesh_storage.cpp#L423)
- **两种 shader 身份。** 新变体执行 `v=Visible[visibleBase + gl_InstanceIndex]`。A 的当前/前帧变换、图层、GI、实例 uniforms 和材质反馈都由 `v.sourceRow` 取得，并将源行 flat 传给 fragment；B 在此基础上读取源行指向的稳定槽。材质编译器所见的 `INSTANCE_ID` 取 `v.originalOrdinal`。例如原两批各自的第 0 个成员合批后，材质仍看见两个 0。保留 MultiMesh、地形和模拟点图元各自的硬件实例号约定。添加显式变体、对应 descriptor 布局与 push 大小，在 `_setup_render_pass_uniform_set` 及使用同一 shader 接口的构造路径配齐真实或有效占位绑定；老路径仍使用现有索引约定。[材质内建映射](../servers/rendering/renderer_rd/forward_clustered/scene_shader_forward_clustered.cpp#L781) · [现有 pass 实例 SSBO](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered_inc.glsl#L379) · [绑定集构建](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L4284)
- **同步与生命周期。** 首版同一 RD 队列，在开启消费它的 draw list 之前结束 compute list；多次 compute 间有写后读时添加对应 barrier。args 以 storage buffer 加 `STORAGE_BUFFER_USAGE_DISPATCH_INDIRECT` 创建，compute 以可写绑定引用，draw 通过同一 RID 声明 indirect read；remap 以同一 RID 从 compute 写转为图形 shader 读。由 RD graph 跟踪实际绑定和访问，不以 CPU 全队列等待代替。每个在途帧槽按 view/pass 分开切片，扩容、热载和视图销毁走 RD 的完成/退休时序。捕获时检查 Vulkan 间接命令读取与 shader 读取的可见性，以及 D3D12 对应资源状态和 UAV 顺序。[RD 资源用法](../servers/rendering/rendering_device.cpp#L1529) · [draw 使用跟踪](../servers/rendering/rendering_device.cpp#L6360) · [图的间接读访问](../servers/rendering/rendering_device_graph.cpp#L192) · [Vulkan 提交](../drivers/vulkan/rendering_device_driver_vulkan.cpp#L5825) · [D3D12 提交](../drivers/d3d12/rendering_device_driver_d3d12.cpp#L5149)
- **空间预算。** 一个视图/pass 有 `N` 个候选和 `B` 个实际批时，两字可见映射与五字参数共 `8N + 20B` 字节；10 万候选、1,000 批约 0.82 MB（十进制）。另计候选、批描述、常驻表、上传、对齐和同时在途的切片。当前 `InstanceData` 已有成本单列，不能再算作本方案节省。候选数、所需切片或 GPU 能力超过预算，在录制前按完整范围回退。运行中 GPU 遇到不确定边界应保留该成员，不能在同一帧通过读回再补画一次。

## 七、实施顺序与启用条件

| 阶段 | 改动位置 | 进入下一阶段所需证据 |
| --- | --- | --- |
| 0．基线与 CPU 合批 | 在 `RenderForwardClustered` 抽取可复用的最终绑定解析，按原序生成普通绘制或合批范围。增加 remap 图形变体，先由 CPU 填可见映射并发直接 instanced draw。设置独立的合批、GPU 剔除和对拍开关 | CPU 对照路径保留每个旧 ordinal。真实 GPU capture 验证跨深度层夹具的 2→1；材质、LOD、winding 或绑定变化确实断批 |
| 1．GPU remap 贯通 | 新增内部 `GPUSceneRD` 及 compute shader，接入 RD shader 构建；把同样的映射改由 GPU 生成，再用间接参数提交 | 开启全通过模式，和原路径逐成员比对身份、顺序、属性与图像。设备无 compute/storage/间接读能力、PSO 不可用或容量不足时正常使用旧路径 |
| 2．A 的真实精裁 | 主视图原生 Forward Opaque 才使用。compute 执行 surface/实例包围盒测试；仅在本 pass 消费其结果 | Vulkan 和 D3D12 分别验证各 LOD 的 args、实际显存访问与 draw，产生零幸存、部分幸存和全通过三种结果。检查整帧净开销 |
| 3．B 的常驻数据与空间组 | 为 `RendererSceneCull` 增加受限颜色候选来源，为 Forward+ 生命周期增加槽和脏更新，新增视图快照输入 | 普通单 surface 重复节点夹具通过 GPU 精裁；空间组唯一成员、增删改、迁移、多个视图与多帧退休均正确。测得脏上传字节、被省去的 CPU 工作及帧时间 |
| 4．扩大 pass 与设备 | Deferred 在 `PrepareDeferredDraws` 全部验证成功后构建其计划，由 `DrawDeferredGeometry` 唯一消费；对深度/速度、阴影级联、探针和多视图分别设计 | 各 pass 独立判定 shader、几何范围、可见域和数据切片。摄像机外的投影物仍能进入光源视图，左右眼互不漏绘，同帧两个 viewport 互不覆盖。每种配置单独放量 |

首版旧深度预通道可以继续写完整深度，只在颜色 pass 剔除**完全不可能贡献像素**的 surface。独立速度 pass 保留原列表；颜色如需写尚未验证的 motion 附件，整个变体走原路。A/B 均通过实际路径开关回滚。CPU 合批和 GPU 精裁分别度量，允许某个设备只启用其中表现更好的路径。

## 八、验收矩阵与性能归因

**设计阶段的数值检查。** 取旧 run 的源行 `[40,41,42]` 和 `[43,44]`，原 ordinal 各从 0 开始。可见位 `10101` 应输出 `[(40,0),(42,2),(44,1)]`，参数中的实例数为 3。本次在 CPU 参考计算中穷举五个输入的 32 种可见掩码，分别以 1、2、4、8 为块宽，128 次分块压实与顺序过滤一致。另按源码的深度分层公式核算，透视相机 near/far 取 1/161、实例中心距相机 9 与 11、排序偏移为 0 时，深度层分别为 0 与 1。这两项只验证算法算例，真实绘制和图像仍按下表验收。

| 夹具 | 必须观察到的结果 |
| --- | --- |
| 两个相同节点跨/同深度层；材质、实际纹理或 uniform set 不同；正负缩放、不同 LOD | 兼容相邻项命令减少，原已合为一条者仍是一条，不兼容者保持分开。同深重叠表面维持旧图像。验证 shader 的 `INSTANCE_ID`、每实例颜色/变换和实例 uniforms |
| A 的建筑两翼；B 的普通单 surface 网格穿过空间组边界；视锥近平面、旋转、非均匀缩放 | 输入相同的 CPU 判定与 GPU 可见表逐项对拍，普通物体与 ID 图、线性颜色、深度相符；边界精度不确定可保守多留，必须记录原因且无可见像素丢失。B 捕获必须能看见 CPU 组候选中包含被 GPU 实际剔除的独立节点 |
| 原 run 序号 0、2、5 幸存；两个旧 run 合并；先全可见再全不可见；尾组、零候选、大批越界预检、非零 `element_offset` | 源行及旧 ordinal 完整；间接实例数逐帧正确、写区互不越界。含有 `INSTANCE_ID` 的测试材质在 A 显示原值，在 B 首版明确回退。无上一帧的残留实例 |
| 切相机、第二 viewport、开关 prepass/时域效果、物体传送、删除并复用槽、热换材质/LOD、移格、容量故障 | 前后帧矩阵、velocity 与原图一致，旧 generation 无法误引用，无重复提交；未覆盖的设备或 pass 给出明确的回退原因。检查离屏投影物、透明顺序、Deferred 回退及两条地形路径 |
| Vulkan 与 D3D12 GPU 捕获 | 同 RID 从 compute 写到 indirect / shader 两种读，args 五字与绑定 IA 一致，零实例几何确实不执行。仅测试模式允许异步读回已退休快照并标记帧、视图和 pass |

**至少三路 A/B 对照。** 用相同场景、视口、相机轨迹与暖机条件，对比 ① 当前 CPU cull + `repeat`；② 新完整键 CPU 合批 + 同粒度 CPU 视锥判定；③ 同键合批 + GPU 判定与间接提交。另做“只合批”和“GPU 全通过”消融。记录构建哈希、实际 renderer/后端、GPU/驱动、分辨率、活动 pass、开关和回退占比。可复用现有 benchmark 的独立抓图、交错轮次及 GPU timestamp 方法，新增适合实例重复和空间分布的场景。[金岬荒境的 GPUScene 基准](../data-collection/gpu-scene-gilded-march-20261129/README.md)

生产验收应采集 CPU 的 scene cull、构表/排序、上传字节和命令录制时间，以及 GPU 的 cull、opaque、整帧时间与显存峰值。分列候选实例、幸存实例、提交的真实 draw、非零 draw、选中 LOD 的索引/三角形工作量，计入零实例命令的 CPU 成本。目标矩阵覆盖少量对象、1 万与 10 万重复实例、全可见、部分可见、材质高度离散、相机快速移动。报告 P50/P95、重复轮次波动和有效路径。先要求正确性全部通过，再要求目标负载在完整帧上的净收益超过同路径测量波动，且退化场景可通过判定阈值或关闭路径守住预算。已采集部分见前文“阶段 A 实现与设备验收”。

## 九、十轮提案、评审与仲裁记录

| 轮 | Sol 提案 | Astra 质疑或修订 | 仲裁 |
| --- | --- | --- | --- |
| 1 | 在已有 repeat 后加 survivor 映射和 indirect | CPU 已裁，材质还能观察旧实例号 | 以现有 repeat 为基线，将性能与身份语义分别验证 |
| 2 | 先保留 CPU 副作用，用更紧的 surface 盒精裁 | custom bounds、形变、容差可导致误裁；CPU 也能做同粒度判定 | 接受 A，加入 CPU 同算法对照 |
| 3 | 暂用每帧、每视图的原 pass 实例行 | 未压缩网格的解码盒是单位盒；临时表没有常驻上传收益 | A 显式读取真 bounds；生产目标另设常驻表 B |
| 4 | 以完整 bindings 比较相邻 run，也讨论非相邻合并 | 无法普遍证明跨 draw 重排的可观察顺序 | 限相邻保序合批，需提供真实过度拆分夹具 |
| 5 | 每批一个工作组、分块稳定压实、五字间接参数 | 核对 LOD 数量、尾线程 barrier、偏移溢出及零实例 | 轻量路径先行，大批拆分或升级以实测为据 |
| 6 | 区分硬件 ID、源行和原 ordinal | 深度层进入排序键，可制造本来被拆开的等价 draw | 收入 2→1 夹具和含空洞的 ID 对拍 |
| 7 | 首个消费者限 Forward Opaque | Deferred 准备失败回 Forward 时也会双提交 | 录制前冻结唯一提交者，其他 pass 使用各自数据 |
| 8 | 复用 RD 队列、tracker 与帧资源退休 | args 与 remap 有不同读用法，多视图同帧也会别名 | 要求两后端分别抓实际依赖，按帧/视图/pass 分片 |
| 9 | 增加常驻槽、脏上传、空间组宽阶段 | 组迁移可能重复，CPU 副作用仍执行时不能声称节省 | B 采用唯一归属与同版本发布，分项采集实际 CPU 工作 |
| 10 | 分阶段启用，普通单 surface 进入 B 的受限批群 | 需证明旧次序、旧 ID、回退、真实可见数和整帧收益 | A 可进入实现；B 按本文受限视图与材质配置进入独立验证，设备验收前默认关闭 |
