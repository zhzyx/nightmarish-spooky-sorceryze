# 桌面 Deferred 局部反射探针与屏幕空间反射

在既有 SSAO 候选上分两步接入。第一步让普通主视口在全屏光照中读取已发布的反射探针，捕获探针的视图仍走 Forward+。第二步让标准表面的间接镜面使用本视口的屏幕空间反射（SSR）。每一步都保留一个单独的可执行候选及 Forward+ 对照。需求关联 [工单 #2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251) · [此前路线分析](godot-deferred-feature-roadmap-post-v31-20261129.md) · [SSAO 基线](godot-deferred-ssao-results-20261130.md)

```mermaid
flowchart TD
  capture["Forward+ 六面捕获"] --> filter["转八面体，生成粗糙度 mip，发布探针层"]
  filter --> probes["按当前视口光簇、对象层和盒投影累积探针"]
  sky["天空 / 环境颜色"] --> probes
  probes --> base["分别补足环境漫反射和镜面权重，应用材质 AO / SSAO"]
  history["本视口上次有效的透明后 HDR"] --> trace["共享 Hi-Z → SSR trace → 粗糙度过滤"]
  depth["当前深度和法线 / 粗糙度"] --> trace
  trace --> compose["在间接镜面上按预乘 alpha 合成"]
  base --> compose
  compose --> brdf["材质 BRDF → 场景 HDR → 透明"]
  brdf --> history
```

本地 Unreal 的组合照明将 SSR、局部捕获和天空作为间接镜面来源。Godot 的 SSR 在不透明着色前运行，输入是前帧的内部 HDR。实现沿用 Godot 的阶段、材质和曝光语义，避免引入重复的追踪器或 GBuffer 附件。`Engine/Source/Runtime/Renderer/Private/IndirectLightRendering.cpp` · `Engine/Source/Runtime/Renderer/Private/ReflectionEnvironment.cpp` · [Godot Forward+ 对照](../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

Unreal 的 `RenderDeferredReflectionsAndSkyLighting` 根据当前视图的反射方法决定是否调用 `RenderScreenSpaceReflections`，然后进入反射环境合成。像素着色器把剩余权重传给 `GatherRadiance`，按当前位置的捕获列表和粗糙度补上局部反射与天空。这决定了本方案的一项验收标准：有探针贡献、SSR 权重为零的像素应还原仅探针的结果；部分命中的像素应同时保留两种辐射来源。Godot 继续使用自己的八面体图集、HDR 历史和 BRDF，数值参照为同版本 Godot Forward+。`Engine/Shaders/Private/ReflectionEnvironmentPixelShader.usf` · `Engine/Shaders/Private/ReflectionEnvironmentComposite.ush`

## 实施与验收

实现、独立候选、机器参数及实测数据均留在工作目录。[实现与验收结果](godot-deferred-reflections-results.md)

**局部探针。** 使用本视口已发布的 atlas、光簇和探针 SSBO（set 0/binding 6）；atlas 为 set 1/binding 4。保留无探针快路径。与原路径共享逐探针求值、最大有效 mip、曝光、强度、层掩码和盒投影，按原次序遍历。镜面和环境漫反射分别累计 alpha 和环境剩余权重。采集之初尚无旧层时回到天空；同探针重捕六面时仍可读旧层，覆盖原图 mip0 后必须等待最后一级过滤。满槽先保护正在捕获与正被使用的实例。验证无灯、双探针重叠、负掩码、首次捕获、持续更新、释放复用和尺寸重建。[共享探针存储](../servers/rendering/renderer_rd/storage_rd/light_storage.cpp)

**SSR。** 每个 RenderBuffer 独立持有上一份成功提交的历史拷贝、变换、RID 和代际。切镜、场景切换、尺寸变化、开关变化后的冷帧使用探针/天空，透明后写入新历史。半分辨率生产者输出已经反解压的全内部分辨率图；全分辨率模式使用原始 mip 链和 R8 的粗糙度 mip 索引。SSR 在探针镜面遮蔽之后、BRDF 之前应用：`reflection * (1 - ssr.a) + ssr.rgb`。共同保留 0.60–0.70 的粗糙度过渡。SSR 自身未就绪时仍可使用 SSAO 与局部探针。SSIL、MSAA、XR 等保留已有准入条件。[SSR 生产](../servers/rendering/renderer_rd/effects/ss_effects.cpp) · [时序](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp)

**证据。** 两个后端各测全关、仅探针、仅 SSR、两者组合及同路径重复。锁定逐帧曝光、提交和抖动，用已知不同颜色的可见/屏外目标区分探针、天空与 SSR。记录上帧 HDR、当帧 trace alpha/mip、最终线性 HDR、材质与实际路径。显效内点目标为 IoU ≥0.95、相对误差 P95 ≤2%，未命中的容差参照同路径重复与图像精度；归属与速度独立检查。作用区为空时记录该用例的缺口。时间以同一二进制的交错重复为主，把稳态消费、探针捕获及更新尖峰、SSR 追踪和历史拷贝分别列出。正式计时关闭像素读回，CPU/GPU 嵌套阶段只用于归因。

## 十轮仲裁

提案为 gpt-6.2-sol，评审为 gpt-6.2-astra。每轮均经过原提案、评审和提案修订，主代理核对本地引擎源码后裁定。

| 轮 | 议题 | 评审依据与采纳的修改 | 实测待核 |
| --- | --- | --- | --- |
| 1 | 消费顺序 | 零直接灯时也可有探针贡献；按环境和镜面两种权重补足天空，SSR miss 还原这一结果 | 零灯、掩码负例 |
| 2 | 绑定与遍历 | 使用本视口实际准备的光簇计数、同序 SSBO 与 atlas；非零数量不能证明某个槽位已发布 | 同尺寸异色视口、零探针 |
| 3 | 探针生命周期 | 区分持有槽、六面 staging、原位覆盖、全 mip 可读；驱逐前清除前任反向索引 | 首捕、重捕、满槽 |
| 4 | SSR 历史 | 共享 SSLF 也可由 SSIL 填充；单 RID 无法证明历史属于本次 SSR 代际。同相机运动保留重投影 | 双视口反序、切镜冷暖 |
| 5 | 采样与合成 | 半分结果已经反解压，全分仍需解压；预乘颜色和 alpha 同时按粗糙度淡出 | 部分命中、高亮和奇数尺寸 |
| 6 | 材质归属 | 标准表面全屏着色，预着色直接复制，运动和透明执行各自原规则。保存旧 SSAO 验收原件 | 模型 1/2、动态、纯自发光与透明 |
| 7 | 四格比较 | 显效区域由 Forward+ 独立确定，记录前帧颜色和实际 trace，单列冷、首暖与稳定帧 | A/A、强作用、miss 与空集 |
| 8 | 性能归因 | 分 0/1/多探针，单列捕获及过滤尾帧；区分共享生产与全屏消费，按同路径噪声判断 | 单灯、多灯、时间尖峰 |
| 9 | 失效与恢复 | 共用输入失效和私有绑定失败分别处理。半分尺寸不足、真实槽位复用可验证恢复 | 设备故障若未注入独立标记 |
| 10 | 两道放行 | 探针和 SSR 分别绑定候选 SHA、真实路由及有效像素；无法复现或持续慢于 Forward+ 时按配置报告 | 分阶段结果与适用边界 |
