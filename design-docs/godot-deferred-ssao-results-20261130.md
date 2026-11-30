# 桌面 Deferred SSAO 实现与本机实测

开启 SSAO 的桌面单视图现在可以走 Deferred。两条管线共享 SSAO 的深度、法线与最终 R8 纹理，沿用同一套美术参数。项目仍通过 `rendering/renderer/forward_plus/opaque_shading=1` 选择 Deferred。运行位置为主工作目录的 `main`，基线 `aab89dc65247` 加本地改动。[工单 #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251) · [十轮设计评审和架构图](godot-deferred-ssao-integration-20261129.md) · [管线实现框架](godot-deferred-implementation-framework-20261129.md)

## 一帧中谁负责 AO

1. `_pre_opaque_render` 在当前视口的深度和法线就绪后生成 SSAO。最终交错合成的管线、描述符、计算列表和目标切片通过 CPU 检查，提交 dispatch 后才交出本次调用的 RID。GPU 结果另有读回验证。奇数尺寸的 compute 写入边界直接取目标图像的整数尺寸。较长轴不足 31 像素时，共享的五级深度金字塔无法建立，当前帧停用依赖它的 SSAO/SSIL，并继续其余绘制。[共享渲染阶段](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [SSAO 生成器](../servers/rendering/renderer_rd/effects/ss_effects.cpp) · [最终交错合成](../servers/rendering/renderer_rd/shaders/effects/ssao_interleave.glsl)
2. 普通点光和完整光簇的两套布局，都在 set 1/binding 27 接入本视口的 AO。普通环境及天空环境共四种着色器组合。关闭时跳过纹理采样。生产失败时报告 `ssao_input_unavailable`，Forward+ 清除该帧 AO 消费位；若 AO 已生成，随后因 Deferred 自身的条件回退，Forward+ 仍使用本帧的有效 AO。[Deferred 资源绑定](../servers/rendering/renderer_rd/forward_clustered/DeferredOpaqueRD.cpp)
3. 标准 PBR 表面在全屏延迟光照合并材质 AO 与屏幕 AO。前向预着色模型沿用原材质阶段，独立运动颜色队列也由自己的阶段着色。直接光按环境和材质系数调制。天空背景、纯自发光和速度均有独立对照。[共用混合公式](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_ssao_inc.glsl) · [延迟光照](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)

## 画质迭代与显存代价

原 GBuffer 的粗糙度 0.74 读回为 0.739746。对粗糙金属的微弱接触阴影，舍入会改变四格差分。只提高底色精度仍会丢失响应。全精度诊断建立参考后，最终版把粗糙度原始 FP32 位型拆进 `surface.r` 与 `emission.a`，照明前拼回，统一了与 Forward+ 对应的运算顺序。最终五个私有附件依次为 RGBA32F、RG32F、RGBA16_UNORM、RGBA16F、RG32_UINT。1080p 按格式折算约 **94.9 MiB**，比全精度诊断的 126.6 MiB 减少 31.6 MiB，比旧布局的 63.3 MiB 增加 31.6 MiB。这里按像素数和附件格式计算，驱动实际分配还涉及对齐、共享深度及其他资源。[历次精度对照](../data-collection/issue2251-deferred-ssao/precision-comparison.json) · [GBuffer 编码](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

固定场景用两个同尺寸视口和不同遮蔽图案，在每个后端对直接光影响、AO 通道影响以及视口各取两种配置，比较 `Deferred 开−关` 与 `Forward+ 开−关` 的线性 HDR。D3D12、Vulkan 共 **16/16** 组通过。遮蔽作用区 IoU 最低 1.000，非边缘有效区相对误差 P95 最高 0，最终 AO 差异 P95 为 0 个 R8 码值。纯自发光和天空均无响应。每后端 174 条路径观测覆盖视口交换顺序、开关、重建、30×30 失败、31×30 与 30×31 恢复，以及启用 SSR 的组合回退。Vulkan 日志中有主机 Epic Overlay 清单缺失消息，专项测试的渲染器错误数为 0。[逐组数据](../data-collection/issue2251-deferred-ssao/quality.json) · `pixel-evidence.zip`（采集原件）

![同一场景的 Forward+ 与 Deferred 实际抓图，以及 Deferred 关闭 SSAO 的对照和真实 AO 纹理](../data-collection/issue2251-deferred-ssao/contact-comparison.png)

图中灰色金属、前向预着色的青色表面和纯自发光的紫色表面同帧出现。四幅图来自上面专项夹具的一次 D3D12 抓取，黑白图直接显示最终 AO 的 R8 值。

## 1080p 受控性能对照

NVIDIA GeForce RTX 2070 SUPER，Windows 驱动 32.0.15.9159。两个后端共用可执行文件 SHA-256 `327d862badad0984ae75ae7da49b1707fb93f5cabc276544e8dd661ca386d702`。每场景用 Forward+／Deferred 各开关 SSAO，四轮轮换运行顺序，每次预热 150 帧、采 120 帧，合计 7,680 帧。下表是视口 GPU 毫秒，各次先取 P50、P95，再分别取四轮中位数。最后一列按 SSAO 开启时的两条路径计算，负数表示耗时减少。[构建与输入摘要](../data-collection/issue2251-deferred-ssao/manifest.json) · [分段、波动及完整四格](../data-collection/issue2251-deferred-ssao/performance.json) · `performance-frames.zip`（采集原件）

| 场景 | 后端 | 关：Forward+ P50/P95 | 关：Deferred P50/P95 | 开：Forward+ P50/P95 | 开：Deferred P50/P95 | 开：P50 / P95 变化 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 盏点光 | D3D12 | 0.573 / 0.725 | 0.587 / 0.718 | 0.863 / 0.969 | 0.871 / 1.073 | +1.0% / +10.7% |
| 1 盏点光 | Vulkan | 0.489 / 0.495 | 0.559 / 0.567 | 0.670 / 0.724 | 0.696 / 0.708 | +3.8% / −2.2% |
| 64 点光＋方向光阴影＋地形 | D3D12 | 6.846 / 7.838 | 5.120 / 5.970 | 8.161 / 9.521 | 5.837 / 6.736 | −28.5% / −29.3% |
| 64 点光＋方向光阴影＋地形 | Vulkan | 8.568 / 9.323 | 4.853 / 5.841 | 8.761 / 10.113 | 5.491 / 6.582 | −37.3% / −34.9% |

单灯场景能看到固定成本。D3D12 的 Forward+ 不透明阶段为 0.274 ms，Deferred 几何和光照分别为 0.175 和 0.106 ms；共享 AO 两路都是 0.253 ms。Vulkan 对应为 0.247 ms 对 0.183＋0.105 ms，共享 AO 为 0.173 / 0.163 ms。压缩前全精度诊断在 Vulkan 单灯上两轮测到 Deferred 0.740 ms，最终布局正式四轮为 0.696 ms；两个批次的 Forward+ 基线也有波动，不能把全部差值归于带宽。保留真实的单灯结果。重场景中，Vulkan 的 Forward+ 不透明阶段为 7.205 ms，Deferred 几何和光照合计 3.793 ms，分离几何与多灯着色在这里覆盖了额外的 GBuffer 成本。[旧构建及全精度诊断](../data-collection/issue2251-deferred-ssao/performance-references.json)

同批次的 D3D12 单灯 F1/D1 GPU P95 四轮极差分别为 0.594 / 0.341 ms，均大于两路中位 P95 的 0.104 ms 差值。Vulkan 单灯 P50 差 0.026 ms，F1/D1 四轮极差分别为 0.098 / 0.105 ms。多光源场景的收益则超过这些场景各自的同路径波动。开启 SSAO 的 64 灯场景中，D3D12 两路 CPU 记录时间 P50 为 0.276 / 0.311 ms，Vulkan 为 0.313 / 0.267 ms。合成夹具另存了批内 CPU 提交间隔；用户实际看到的整帧墙钟另用下方实景计时。

## 《金岬荒境》的时域与画质

对同一 `March.tscn` 副本在原设置启用 NVIDIA DLSS SR（实际输入 960×540，输出 1440×810），以及原生 TAA 的两种配置分别取四格。五个镜头含四个固定位置与一段行走。颜色取线性 HDR，使用 Forward+ 关闭时的颜色边界估算内点，按 0.001 的最大 RGB 差确定有效响应。这里的阈值用于描述实景；前面的专项夹具另有深度/法线边界和同路径重复对照。[实景四格、样本数及模型掩码统计](../data-collection/issue2251-deferred-ssao/scene-quality.json) · `march-numerical.zip`（采集原件）

| 配置 | 有可测遮蔽的镜头 | 两后端作用区域 IoU | 有效内点相对误差 P95 | 归属证据 |
| --- | --- | ---: | ---: | --- |
| DLSS SR | crossing、keep、south、walk | 0.99733–1.000 | 0–1.20% | keep 抽到 2 个实际响应的预着色像素；动态颜色队列与背景均可落到模型标记 0，单用此标记不能识别运动表面。 |
| 原生 TAA | 同上 | 0.99862–1.000 | 0 | 四个镜头均抽到有效预着色像素，行走镜头两端各超过 3,200 个。四格中的两条路径均保持相同 alpha 覆盖。 |

overview 的远景在两个后端、两种时域配置下均没有超过该阈值的 AO 像素，故单独列为空作用区。DLSS 的独立带标记运行中，两路均逐帧观测到所请求的不透明路径；共享 SSAO 阶段的机位 P50 中位数，D3D12 两路均为 0.111 ms，Vulkan 两路均为 0.058 ms。正式帧时在关闭 GPU 标记和读回后另测。

每个后端、路径和开关各四轮，每轮每机位预热 90 帧再采 120 帧。一轮先等权合并五机位的 600 个样本，再对四轮的分位数取中位。下表单位均为毫秒。五机位中没有出现开启 SSAO 后，Deferred 整帧墙钟或 GPU P95 在四轮内一致恶化且超过同路径重复波动的机位。多光源合成场景上的降幅没有在这个关卡的整帧时间中重现。[逐机位四格、CPU、GPU、墙钟及重复波动](../data-collection/issue2251-deferred-ssao/march-performance.json)

| 后端 | SSAO 开关 | Forward+ GPU P50/P95 | Deferred GPU P50/P95 | Forward+ 墙钟 P50/P95 | Deferred 墙钟 P50/P95 |
| --- | --- | ---: | ---: | ---: | ---: |
| D3D12 | 关 | 5.781 / 7.936 | 5.765 / 7.599 | 6.377 / 8.601 | 6.337 / 8.148 |
| D3D12 | 开 | 6.533 / 8.468 | 6.497 / 8.291 | 7.099 / 9.109 | 7.018 / 8.865 |
| Vulkan | 关 | 6.524 / 8.391 | 6.409 / 8.413 | 9.799 / 11.809 | 9.773 / 12.145 |
| Vulkan | 开 | 7.270 / 9.217 | 7.256 / 9.134 | 10.656 / 12.797 | 10.690 / 13.096 |

另外以 v3.1 冻结编辑器在**同一份** March 输入跑了四轮关闭对照。两个二进制分批运行时，五机位合并的 Deferred GPU P95 配对中位差为 D3D12 **+0.320 ms**、Vulkan **+0.344 ms**，超过各自的同路径跨度 0.237 / 0.246 ms；行走镜头分别为 +0.510 / +0.487 ms。同时 Forward+ 的两批 P95 也上移了 +0.483 / +0.075 ms。按原关闭回归门槛，这组结果未通过，批次漂移和 GBuffer 成本需区分。历史文档使用过另一版 March 场景，以上数据来自同场景复跑。[同源旧版与候选对照](../data-collection/issue2251-deferred-ssao/march-performance.json)

随后在同一台机器、同一输入上把旧版与候选四轮交错运行，每次都关闭 SSAO、选择 Deferred。五机位合并的 GPU P95 配对差为 D3D12 **−0.038 ms**、Vulkan **+0.166 ms**，各自同路径跨度为 0.294 / 0.326 ms。五个机位单列时，墙钟、CPU 和 GPU P95 均未复现上次的超跨度退化。Vulkan 仍有两个较小的中位数成本：总览 GPU P50 增加 0.013 ms，行走增加 0.032 ms，均为四轮同向且高于各自的同路径跨度。[新旧二进制交错原始结果](../data-collection/issue2251-deferred-ssao/march-interleaved.json)

## 扩展回归与复现

- 两个后端的原生和外部间接地形均实际投影、受影并显示 SSAO。缩略采样中双方都能看见地形上阴影的样本数，原生为 895，外部间接为 760。Very Low 全尺寸、Ultra 半尺寸、天空加点光及天空加方向光均做了遮蔽开关差分。第一版场景缺少足够强的接触面，Forward+ 和 Deferred 同时未达到既定显效样本数；复测在相同场景内增加接触墙角，保留原阈值。[各项配置、初次失效及复测](../data-collection/issue2251-deferred-ssao/integration.json)
- 混合不透明的四种前后/等深顺序均正确，只有前向预着色物体的视口按原规则走 Forward+。运动夹具的八个后端与状态组合锁定相同的提交帧和实际抖动；每后端八个已知运动中心均有 AO，全图内点作用区 IoU 为 1，活动像素相对误差 P95 为 0，同路径重复的 AO 差分最大差为 0。旧测试按 GPU 就绪时间决定拍摄帧，曾将抖动差异误记为运动颜色误差。[混合、运动、时间相位与 A/A](../data-collection/issue2251-deferred-ssao/scene-quality.json)
- 独立表面回读在两后端两种路径均通过，覆盖粗糙度 0 至 1（含 0.5 两侧）、强自发光、缩放重建和实例层过滤。[表面回读](../data-collection/issue2251-deferred-ssao/surface-readback.json)
- 方向光阴影与两层透明玻璃叠加的夹具，两后端分别有 655 个 SSAO 有效采样点，作用区 IoU 为 1，活动色差 P95 为 0，alpha 覆盖差为 0。[透明及投影对照](../data-collection/issue2251-deferred-ssao/integration.json)

运行方法与开关见基准目录。后续功能可能扩展准入边界；要原样复现这个阶段的 SSR 回退对照，使用留存的 SSAO 验收脚本和该阶段冻结编辑器。[本地运行命令](../samples/deferred-benchmark/README.md) · `ssao-acceptance.zip`（采集原件） · `renderer-sources-ssao.zip`（采集原件）
