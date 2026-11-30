# Deferred SSAO 落地方案

SSAO 提前到簇贴花之前。第一版要让原来仅因开启 SSAO 而回退的桌面单视图，在保持同档 Forward+ 画质的前提下走完 Deferred。沿用已有的深度/法线预通道和 SSAO 计算，主要新增工作是让全屏延迟光照正确消费本帧 AO，并证实混合材质与运动队列上的遮蔽恰好应用一次。

| 项目 | 记录 |
| --- | --- |
| 需求 | `godot-deferred-ssao-integration-20261129`，`type:development`，关联 [Godot Deferred #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251)。原始要求为“SSAO 提前，给出落地方案与架构图”。 |
| 基线与范围 | 主工作区 `aab89dc65247` 加本地 v3.1 实现。覆盖 D3D12、Vulkan、标准及混合不透明、已支持的方向光/阴影/地形、原生 TAA 与已验证的 DLSS SR。其他功能保留各自的视口准入条件。[实现框架](godot-deferred-implementation-framework-20261129.md) · [v3.1 实测](godot-deferred-gilded-march-implementation-20261129.md) |
| 交付状态 | 十轮仲裁后已在主工作目录实现、构建并冻结 Windows 候选。双后端诊断及实景性能按场景记录。[实现与实测](godot-deferred-ssao-results-20261130.md) · [功能路线](godot-deferred-feature-roadmap-post-v31-20261129.md) |

## 帧内架构

![SSAO 开启时的帧内架构。实线表示执行顺序，虚线表示从同一张 AO 纹理读取。](godot-deferred-ssao-architecture-20261129.svg)

图中蓝色节点是新增光照逻辑。模型 1 指能写标准 PBR 参数的像素；模型 2 指按原有材质先完成着色、再把 HDR 存入附件的像素。可选的第三条颜色路径属于使用独立运动队列的动态不透明物体。三处可以同帧出现，只有负责该表面着色的阶段才把 AO 计入颜色。UE 的组合照明会根据法线可用时点安排 AO；本地的深度/法线在不透明颜色前已就绪，直接沿用这个时点。`Engine/Source/Runtime/Renderer/Private/CompositionLighting/CompositionLighting.cpp` · [本地帧调度](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

## 实施顺序

### 1. 把本帧 AO 结果交给视口选路

`_render_scene` 现有的 `using_ssao` 会强制深度/法线预通道。`_pre_opaque_render` 先降采样深度，再通过 `_process_ssao` 按视图调用 `generate_ssao`。最终资源 `RB_SCOPE_SSAO/RB_FINAL` 是内部渲染尺寸的单通道 `R8_UNORM`。沿用环境中的半径、强度、锐度、质量和中间分辨率设置，两条管线用同一个生产者。[帧调度](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [SSAO 分配与计算](../servers/rendering/renderer_rd/effects/ss_effects.cpp)

让该调用链返回本次视图的 AO 结果。在本帧的深度准备、纹理、最终 interleave 管线、描述符和计算列表通过 CPU 侧检查，并已调用最终 dispatch 后发布 RID。RD 的 dispatch 接口返回 void，GPU 是否产生正确遮蔽另由图像对照验证。结果仅在本次渲染调用有效，沿用 RenderingDevice 的写后读依赖。固定五级深度 mip 要求内部尺寸较长一边至少为 31；尺寸不足时跳过依赖该深度链的 SSAO/SSIL，保留阴影和其余阶段。

在消费端与测试就绪后，从 `_render_scene` 的组合回退条件中单独移出 `using_ssao`。预检在第一笔 GBuffer 写入前完成。请求 SSAO 但生产者未交出有效输入时，合格单视图记录 `ssao_input_unavailable`，转 Forward+ 并清除该帧的 SSAO 消费位。若生产者成功，仅 Deferred 的材质、PSO 或绑定失败，Forward+ 继续使用有效 AO。SSR、SSIL、独立镜面、GI、MSAA、XR 等保留原准入条件。SSAO 关闭时，Deferred 仍可直接进入已有路径。

### 2. 接通全屏光照的纹理与参数

| 修改位置 | 落地决策 |
| --- | --- |
| `DeferredOpaqueRD::Prepare` | 将 AO RID 加入 Deferred 自己的 uniform set。普通点光与完整光簇两套 set 1 都在 binding 27 绑定 AO，复用 binding 13 的线性夹边采样器。覆盖“点光快路径／完整光簇”与“普通环境／天空环境”组合成的四个现有着色器变体。关闭时允许绑定布局所需的默认纹理，以 UBO 标志跳过采样；开启时必须绑定本帧真实纹理。[资源绑定](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp) |
| `deferred_lighting.glsl` 中的 `ClusterLayout` | 现有 set 1/binding 1 仅声明共享 UBO 的前四个簇字段。按 CPU 和 Forward+ 的顺序补齐下一组 16 字节，即 `ss_effects_flags`、`ssao_light_affect`、`ssao_ao_affect`、填充；检查偏移 16/20/24/28。使用现有 SSAO 标志控制分支。首版沿用四个变体与现有 GBuffer 附件数。[CPU 布局](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.h) · [Forward+ 着色器布局](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered_inc.glsl) |
| 全屏采样 | 使用与 Forward+ 相同的内部像素中心 UV 和线性夹边采样。DLSS 输入 960×540、输出 1440×810 时按 960×540 定位 AO。验证两个独立视口及尺寸重建后描述符与输入 RID 匹配。[Forward+ 采样](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) |

### 3. 在表面实际着色的阶段应用 AO

| 表面 | 参与计算的位置 | 检查点 |
| --- | --- | --- |
| 标准不透明，模型 1 | GBuffer 保存原始材质 AO 和直接光影响系数。全屏光照在两个环境变体完成模型 0/2 分流之后、计算环境光与镜面遮蔽之前采样 SSAO。 | 普通点光、方向光/聚光及阴影、天空镜面和粗糙金属均走相同合并语义。保留天空纹理计算导数所需的现有顺序。 |
| 前向预着色，模型 2 | 用已有材质颜色路径按其现有规则应用 SSAO，将 HDR 写入附件。全屏阶段直接复制该 HDR。 | 同帧放相邻及重叠的标准材质与预着色材质，测接缝两侧和前后遮挡；背景像素继续交给原天空路径。 |
| 独立动态不透明颜色＋速度 | 厂商超分使用该队列时，在既有材质颜色通道消费 AO；原生 TAA 的 GBuffer 速度附件沿用原写法。 | 运动矢量、覆盖与 alpha 独立对照。普通透明按 Forward+ 自身的 pass 标志和深度预通道规则处理。 |

建议让两套着色器共用下述纯函数的前两行。标准材质从 `surface.b`、`surface.a` 读取初值；分别用合并结果计算已有的环境多次反弹、间接镜面遮蔽和直接光。材质中关闭环境光等分支遵循原有规则。[Forward+ 原公式](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl) · [Deferred 合成位置](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

```glsl
ao = min(material_ao, screen_ao);
affect = mix(material_affect, max(material_affect, ssao_light_affect), ssao_ao_affect);
direct_ao = mix(1.0, ao, affect);
```

在计算直接漫反射与直接镜面时使用 `direct_ao`。这能保留纯自发光项、背景天空与速度数据，也允许美术将 SSAO 对直接光的额外影响设为零。不要在最终 HDR 上统一乘一张 AO 图。

## 画质、路由与性能验收

每个后端、相机和画质配置运行四格。F0/F1 分别是 Forward+ 关/开 SSAO，D0/D1 是 Deferred 关/开 SSAO。锁定内部和输出分辨率、曝光、材质、相机轨迹、动画、抖动序列及 SSAO 设置。保存每格的有效配置、实际渲染路径、构建标识和驱动版本。

| 场景与证据 | 放行条件 |
| --- | --- |
| 固定镜头的墙角、箱体触地和平面，含粗糙金属、纯自发光、材质 AO 梯度，直接光与 AO 通道影响各取 0/1。保存公共预通道深度/法线、最终 AO 和色调映射前线性 HDR。 | F1−F0 必须有可见且非空的作用区。相同预通道输入下，静态非边缘区域 AO 差的 P95 ≤1 个 R8 码值。比较 D1−D0 与 F1−F0，作用区 IoU ≥0.95，非边缘有效作用的相对误差 P95 ≤2%。用同路径重复采样预先固定近零阈值，边缘单独报告。纯自发光与天空的无影响对照也须通过。 |
| 同帧混合三条颜色路径；加入裁切植被、透明玻璃、内置及外部间接地形、投影太阳与局部灯。分别跑原生 TAA 和 DLSS SR，测试横移、遮挡解除、双独立视口、缩放和 SSAO 开→关→开。 | 模型 1/2 接缝无重复变暗，动态物体接触区无亮洞；逐项对照 Forward+ 的预通道覆盖、alpha 与颜色。可信内点速度误差 P95 ≤0.5 内部像素。只有 SSAO 阻断的合格视口，D1 要同帧看到 `Process SSAO`、`Deferred GBuffer`、`Deferred Lighting`、`Deferred Opaque End`；构造失效输入及 SSAO+SSR 组合验证回退。 |
| RTX 2070 SUPER 的 D3D12、Vulkan；1080p 单灯与方向光投影＋64 点光地形压力场景，以及《金岬荒境》五机位。原工程跑关闭回归，在单独场景副本打开 SSAO。 | 同一候选至少四轮交错 A/B，加相同路径 A/A 估计噪声。用固定轨迹分别记录预热后的 CPU、视口 GPU、整帧墙钟 P50/P95，冷启动、截图和 GPU 回读另跑。记每一阶段的 GPU 时间、每机位尾帧以及额外纹理分配。[现有基准入口](../samples/deferred-benchmark/README.md) · [实景采集器](../samples/deferred-benchmark/run_march_trial.py) |

**性能判定。** 先比同画质的 D1 与 F1，再计算两条路径各自的启用代价 D1−D0 与 F1−F0。还要用 D0 对照 v3.1 关闭基线，检查快路径回归。若 D1 可重复慢于 F1 且超出同路径噪声，按深度/法线预通道、深度降采样、SSAO、GBuffer、全屏光照、动态颜色队列逐段定位。预通道超支先查重复绘制和地形提交，共享 SSAO 超支先核对尺寸、质量和每视图调度次数，全屏阶段超支先查模型分流、关闭时采样与实际纹理带宽。修复后用原场景、原画质和同一组四格重跑。目标机位仍有可复现的 GPU 或墙钟尾帧退化时，保持 SSAO＋Deferred 为实验组合，报告具体瓶颈与差值；结果落在噪声内记为持平。

## 十轮设计仲裁

提案使用 `gpt-6.2-sol`，评审使用 `gpt-6.2-astra`。每一轮均由同一对代理完成提案、独立质疑和回应。主代理核对了 SSAO interleave 与 RD 接口、单视图切片创建、UBO 布局、材质宏、地形预通道、纹理 mip 尺寸限制和原有基准入口。

| 轮次与议题 | Astra 的判断及依据 | Sol 的修订与仲裁 | 留给实现验证 |
| --- | --- | --- | --- |
| 1 · 当帧发布 | RD 的 dispatch 返回 void，仅检查纹理存在会读到旧图 | 采用局部输入和最终提交检查，返回本次调用的 RID，故障抑制旧图；采用“CPU 已调用”契约 | 故障及恢复时的真实图像 |
| 2 · 资源与 ABI | 四个变体都要绑定；切片格式及分流后的隐式导数容易出错 | 核实单视图资源归属；补齐 UBO 偏移 16/20/24/28，使用 linear clamp、内部 UV 和 LOD 0 | 双后端编译与 resize |
| 3 · 三条颜色路径 | 环境光禁用的材质受原宏控制，标准材质白名单已排除该模式 | 标准光照在两个模型分流结束后合并；预着色与动态颜色保留原材质条件 | 模型交界、禁用环境光与发光 |
| 4 · 回退归因 | `Process SSAO` 是入口标记，不能证明输出有效 | 区分公共生产失败与 Deferred 独有绑定失败，只对前者清消费位 | SSAO+SSR 和输入失败各自的回退 |
| 5 · 地形与动态绘制 | 预通道标记不能证明像素覆盖 | 保留现有 depth/normal 和运动队列，在覆盖区域对照深度、法线与 AO | 内置/外部地形、运动与显露区域 |
| 6 · 画质统计 | 双路径作用区交集会把漏算像素排除 | 由 Forward+ 独立定义参考内点，保留响应符号，IoU 用并集；零贡献区用绝对误差 | 逐区域样本数及边缘 |
| 7 · 生命周期 | 同尺寸视口若错绑，格式检查也能通过 | 两视口用不同遮蔽图案，分别关联帧和视口；新增开关和重建首帧 | 首帧及稳定帧各自归属 |
| 8 · 性能 | 重场景收益不能抵消轻场景退化 | 同画质四格交错，按场景和后端分别判定；持续超噪声的差距需阶段归因 | 独立 GPU、CPU、墙钟与噪声 |
| 9 · 小尺寸 | 五级深度 mip 依赖较长轴；整段提前退出会跳过其他渲染工作 | 在共享深度阶段检查尺寸，只停用受影响消费者 | 30×30 失败、31×30 与 30×31 恢复 |
| 10 · 放行 | 脏工作区内同一 Git HEAD 可产生不同二进制 | 冻结可执行文件及源码摘要，区分实测通过、持平、退化及未测项 | 逐配置出具证据 |
