# Godot 桌面 Deferred 管线开发方案与性能验收

| 项目 | 内容 |
| --- | --- |
| 需求 ID | `godot-deferred-pipeline-20261128` |
| Issue | [#2251](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2251) |
| 类别 | `type:development` |
| 设计、评审、仲裁 | 渲染管线开发、渲染管线方案评审、当前仲裁会话 |

2026-11-29 扩展版已接入方向光、阴影与 GPU 地形。当前支持范围和新硬件实测见[方向光、阴影与 GPU 地形开发及验收](godot-deferred-shadows-terrain-20261129.md)。本页保留 11 月 28 日首版的五轮裁决与原始测量基线。

## 原始需求与交付

在 Godot 桌面渲染框架内设计可选的 Deferred 管线，参考 Unreal 的阶段组织。由指定设计方与评审方迭代五轮，仲裁定案后实施，并自建多光源场景开展本机对照测试。

五轮仲裁已经结束。本文记录已实施的渲染分支、可重跑的多光源场景，以及同一 Windows 构建上两条路径的实测帧时和适用边界。

若 Deferred 落后，用阶段 GPU 时间、场景覆盖率和画质对照定位瓶颈，实施针对性优化后，以相同配置重测。记录优化前后数据、仍然落后的配置及证据。

## 技术基线

以本仓 Godot 的桌面 Forward+、RenderingDevice、现有材质与光簇为集成对象。同一视口的不透明几何向 GBuffer 写入材质，全屏阶段读取这些像素并按光簇着色，随后绘制原透明队列。

## 五轮仲裁记录

| 轮次 | 设计方提案 | 评审发现 | 裁决与落实条件 |
| --- | --- | --- | --- |
| 1 · 架构 | 在 Forward+ 内增加两道 pass，共用剔除、深度、光簇和透明队列。 | OPAQUE 中可能有仅写预绘深度的透明表面。材质自定义投影、天空数组导数和缺失的网格 PSO 均会产生错误像素。 | 保留内部路径；资格、预检、录制共享实际颜色 draw；非标准投影和实际采样数组天空 IBL 时回退；首次 MRT clear 前确认每个 draw 可录制。 |
| 2 · 可测范围 | 单视图、单采样、静态标准 PBR 与无阴影 Omni 先形成可比较的 HDR 结果。 | 线性 8 位 roughness 会让小正数舍入到零并关闭直接高光；默认常量反射、光源曝光以及按层筛选后的有效灯数影响 A/B。 | 保留粗糙度零值与低值精度，按 Forward 的常量环境和曝光语义合成，验证像素实际可用的灯。GPU 查询按已提交帧归类，CPU 计入预检。 |
| 3 · 数值和绑定 | 32 B 布局使用空余通道存粗糙度指数与半精度尾数；全屏按同帧资源 RID 建独立绑定。 | 尾数可能舍入为 1；物理自发光 100000 若先存 FP16 会溢出；非零灯尺寸即使关闭阴影也会改变 BRDF。 | 归一化 emissive 后写入；保留零与真实精度边界；DFG 使用 linear-clamp；首个支持集的 Omni 半径照常衰减，发光体尺寸严格为零。 |
| 4 · 性能验收 | 冻结首版准入与单变量优化实验。 | 低灯数档可能因固定带宽开销落后，单个 pass 加速也可能无法改善整帧。 | 交替重复测量，记录各档 P50/P95、覆盖与回退；优先优化影响整帧的瓶颈，只有收益超过重复波动才记为胜出。 |
| 5 · 终审 | 设计方会签，并要求写明解码、实际 draw 状态持有到录制结束、同提交的有效灯负载。 | 评审方确认修订落地，要求 Windows Vulkan 实证路径/回退、画质与三档性能。 | 双方同意定稿，转实施。非边缘固定曝光的线性 HDR 相对误差 P95 目标为 2%，分母下限 0.05；遮挡、灯层和透明顺序另作离散检查。 |

## 引擎接入与首版范围

从项目设置 `rendering/renderer/forward_plus/opaque_shading` 请求 Forward（0，默认）或 Deferred（1）；启动方法仍是 `forward_plus`。剔除和空间材质沿用 Godot 的正常入口。切片适用于桌面单视图、单采样、标准投影、常量环境与常量反射、具有标准 Burley/GGX 语义且最终 alpha=1 的静态不透明表面，以及 size=0、无阴影、无投影纹理的 Omni。普通透明继续按原队列排序和着色。先验证 Windows Vulkan，其余后端取得对应实测后再声明支持。

1. `RenderForwardClustered` 从实际颜色 draw 判资格，保留排序、实例基址、重复实例及真实顶点格式。任一不支持的不透明材质、视图、GPU 地形提交或能力不足，记录原因并执行该视图原 opaque 分支。预绘中的透明表面保持原深度语义。
2. 运行原预绘、PRE_OPAQUE、阴影准备、光簇 bake。使用最终 opaque UBO、light SSBO、cluster SSBO、DFG 与 framebuffer format。首次 GBuffer 写入前，校验实际绘制 PSO 和绑定；准备失败整体回退，已开始写入的设备故障沿 RD 错误处理。
3. `SceneShaderForwardClustered` 提供独立的 GBuffer 几何变体。视口私有资源以内部尺寸分配，resize、销毁与 shader 重载使相关缓存失效。按 render region 清覆盖，原有预绘时载入深度，否则清反向 Z 为 0。然后把 GBuffer 与深度作采样输入，全屏三角形只绑定 HDR 颜色目标。背景按原 clear/load 规则处理，模型号 0 跳过。随后回到 POST_OPAQUE、天空、屏幕复制、前向透明和后处理。
4. UE 的 view-family 调度、Base Pass 生产表面数据和 RenderLights 消费表面数据是架构参考。Godot 保留自己的 RenderingDevice、光簇寻址和材质编译；Engine Next 的独立渲染器单独维护。[源码分析与代码锚点](godot-deferred-rendering-20261128.md)

### GBuffer 与光照契约

| 位置 | 格式 | 语义 |
| --- | --- | --- |
| R0 | RGBA16F | 线性 albedo RGB、specular。 |
| R1 | RG16_SNORM | 最终视空间着色法线，八面体编码。 |
| R2 | RGBA8_UNORM | roughness 指数码、metallic、AO、AO_LIGHT_AFFECT。 |
| R3 | RGBA16F | 乘了 emissive_exposure_normalization 的自发光 RGB、roughness 尾数。 |
| R4 | RG32_UINT | 完整的 32 位实例灯层掩码；另一字的低 8 位为覆盖/模型，其余位存储两轴各 12 位的几何法线。 |
| 深度 | 原视口 depth | 当前 opaque 逆投影重建视空间位置。与 HDR 的颜色写入分开绑定。 |

五个附件每像素 32 B（1080p 额外 63.3 MiB，4K 253.1 MiB，有效负载）。在原材质应用粗糙度限制器后，零值编码为双零，正值用 FP32 `frexp(r,e)` 拆出尾数与指数，R2.R 写 `(e+149)/255`。取样后取最近整数并用 FP32 `ldexp(m,e)` 恢复，允许存储的尾数舍入为 1；极小值以同设备 Forward 的精度能力对照。支持材质的合法输入为有限 PBR 值。首版按不透明 pass 的 alpha multiplier 输出 HDR alpha。

全屏 shader 以自己的布局绑定同帧资源。set 0 读取 Omni（b3）、DFG（b17）；set 1 读取 scene/implementation UBO（b0/b1）、烘好的光簇（b9）、nearest/linear-clamp（b12/b13）；set 2 读取 R0–R4 和深度。按视空间深度与屏幕像素定位 tile，筛选 layer mask，使用 Forward 的衰减、F0、Burley/GGX、DFG 和能量补偿。光源已上传归一化能量，自发光已在几何阶段归一化；HDR 合成各使用一次。

方向/聚光/面积灯、阴影、实际天空 IBL、贴花、Alpha Scissor、GI、屏幕空间效果、时域升频、MSAA、XR、独立 GPU 地形和特殊材质分批扩展。某项获准入前，其受影响视图使用原有路径。新功能各自需要成功例、混用例、回退例及对应设备的对照证据。

### 会签补充的可执行判据

- 粗糙度解码按 `code = round(R2.r * 255)` 还原指数码；`code == 0` 返回零，否则以 FP32 计算 `ldexp(float(R3.a), int(code) - 149)`。GPU 回读覆盖 0、0.0015、0.018 和 2 的幂两侧。
- 首次 GBuffer clear 前保留每个实际 draw 选定的 PSO、顶点格式和绑定，直到本次录制完成。录制消费同一结果。
- 固定 ROI 实际贡献灯数与渲染路径均须留证。相同提交 serial 的 GPU 起止时间配对；超过同条件重复波动才宣称该档胜出。

## 多光源性能实验

两条路径使用同一可执行文件、同一图形驱动、相同内部渲染尺寸、相机、网格、材质、曝光和灯光分布。每组仅改变不透明路径请求。固定灯光位置和颜色，使 1、64、256 个无阴影 Omni 分别覆盖同一块可见的不透明测试面，以低灯数衡量 MRT 的固定成本，以高灯数检查光照循环的成本。多灯几何分布、图层、有效光照数和 Forward+ 配置随结果保存。

预热后每档采集至少 300 个已完成的不同提交帧。记录视口 GPU/CPU 渲染时间 P50、P95，并单列几何与全屏光照。CPU 渲染时间包括每帧绘制预检。GPU 时间戳按同一查询帧配对，采集时检查实际路径；诊断抓帧、像素读回和灯数验证单独运行。结果附显卡、驱动、候选、分辨率和重复运行差异。

若发现退化，按测量拆解几何写入、全屏读取、逐灯计算和 CPU 预检开销。每次优化保留同一组画面对照，重跑原本落后的配置；报告样本和差值，允许有些工作负载继续由 Forward+ 占优。

## 最终构建与本机结果

Windows 10 Pro 19045，Ryzen 9 5950X，RTX 2070 SUPER 8 GiB，NVIDIA 591.59，Vulkan 1.4.325。Godot 4.8-beta 自定义单精度编辑器，开启原生测试目标，构建通过。最终 EXE 的 SHA-256 为 `78b67f9f6b9d87479b050a3475558d2944c62ef72373c6e8dbc0784241002586`。基于引擎提交 `ef9f2878f32477c72d6f7229fcf0de469989bdc3` 和当时本地集成改动构建。`bin/deferred-2251/godot.windows.editor.x86_64.exe`（本地构建）

### 视口帧时

两条路径在 1920×1080 渲染同一张平板和一颗金属球。每档交替顺序重复 3 次，每次预热 750 次提交，再采集 600 个具有唯一序号的 GPU 提交，共 10,800 个正式样本。表中 P50 和 P95 均为三次运行各自相应百分位的中位数，单位 ms。GPU 指完整视口渲染，CPU 指视口渲染提交；应用逻辑、显示器刷新和呈现等待不计入这一指标。

| 同一位置实际贡献灯数 | Forward+ GPU P50 / P95 | Deferred GPU P50 / P95 | Forward+ CPU P50 / P95 | Deferred CPU P50 / P95 | GPU P50 结果 |
| ---: | ---: | ---: | ---: | ---: | --- |
| 1 | 0.4278 / 0.4317 | 0.4332 / 0.4374 | 0.058 / 0.101 | 0.062 / 0.077 | Deferred 慢 0.0054 ms，约 1.3%。 |
| 64 | 3.1156 / 3.7542 | 2.7688 / 3.4743 | 0.093 / 0.146 | 0.101 / 0.151 | 三次均较快，P50 低 11.1%。配对差中位数 0.323 ms 小于同路径最大波动 0.504 ms，胜出未达预设判据。 |
| 256 | 16.9121 / 17.2549 | 11.6613 / 12.1244 | 0.157 / 0.271 | 0.158 / 0.254 | P50 低 31.0%。配对差中位数 5.369 ms 超过同路径最大波动 0.440 ms。 |

256 灯时，Forward+ 的 opaque 阶段 P50 为 14.759 ms，Deferred 的 GBuffer 和光照分别为 0.129 和 9.560 ms。该结果对应相同像素被大量点光源覆盖的工作负载；光源在屏幕上彼此分散时，每像素有效负载会改变。1080p 时，正式运行逐次提交后的 RD 内存快照峰值为 Forward+ 73.59 MiB、Deferred 141.09 MiB，多 67.50 MiB。该指标记录 RD 分配器可见的内存。

### 从单灯退化到两次优化

| 相同连续提交协议，1 盏灯 | Forward+ GPU P50 | Deferred GPU P50 | Deferred 几何 / 光照 P50 |
| --- | ---: | ---: | ---: |
| 首版 | 0.4281 ms | 0.4658 ms | 0.1338 / 0.1248 ms |
| 单灯光照特化 | 0.4252 ms | 0.4369 ms | 0.1323 / 0.0961 ms |
| 单灯特化 + 仅清覆盖附件 | 0.4278 ms | 0.4332 ms | 0.1273 / 0.0963 ms |

首版单灯慢 8.8%。按阶段计时，几何写入和全屏光照的固定成本在单灯下占主导。第一步依据本帧已烘焙的光簇数量选择单 Omni 特化，跳过 tile 深度范围和掩码遍历，保留灯层检查、解析半径衰减和相同的 BRDF。第二步只清 R4 覆盖标记，其他四个附件允许丢弃旧值。被覆盖的几何片元写全五个附件，光照先查覆盖再读取材质。单灯 Deferred 自身从 0.4658 降至 0.4332 ms，改善约 7.0%，与 Forward+ 仍有 0.0054 ms 差距。默认项目设置继续使用 Forward+。

### 画质、回退与证据

- 在独立 1080p 抓帧进程中逐盏启闭光源。两条路径中心 7×7 像素均验证了 1、64、256 盏有效灯，与逐灯贡献之和的误差通过判据。三档非边缘线性 HDR 相对误差 P95 分别为 0.0610%、0.0906%、0.0909%，逐像素 alpha 覆盖差异均为零。两条路径的性能采样中各有 5,400 帧命中自身标记。
- 两块不同深度的有色透明板叠加时，1080p 的 64 灯案例保留 Deferred opaque，前后两层透明继续由 Forward+ 绘制。两板重叠区域的 6,400 像素相对 RGB 误差 P95 为 0.0914%。混合自定义 `light()` 的独立案例在请求 Deferred 后整视图走 Forward+，图像一致。
- GBuffer 实机回读覆盖粗糙度零、0.0015、0.018、0.5 两侧和 1。两条路径的 100000 自发光乘 0.1 曝光后均读到 10000。视口从 128×96 改为 98×74 后，第 20 层灯匹配、排除、关闭和背景清理均符合预期。[表面回读脚本](../tests/servers/rendering/verify_deferred_surface.gd)
- 冷启动中观测到几何 PSO 编译期间的前向回退。一次仅预热 12 次的快速检查在 12 个测量帧中记录到 11 个 Forward 和 1 个 Deferred，按实际路径判为失败。相同构建增加预热后，快速复测及 1080p 的 120 个透明场景样本均命中预期路径。正式性能结果采用 750 次预热。其余 RD 失效条件由录制前检查覆盖；未对驱动设备丢失和无效绑定做故障注入。
- 本机验收覆盖 Windows Vulkan 的标准静态不透明材质与高重叠无阴影点光源。方向光、阴影、GPU 地形等走既有 Forward+。4K、其他 GPU/后端以及游戏关卡中的收益有待分别测量。

[结构化结果](../data-collection/issue2251-godot-deferred/results.json) · `measurements.zip`（采集原件） · [256 灯场景预览](../data-collection/issue2251-godot-deferred/deferred-256.png)

### 启用与复测

在项目的 `project.godot` 中使用以下设置，重启后对符合准入条件的视口启用 Deferred。

```ini
[rendering]
renderer/rendering_method="forward_plus"
renderer/forward_plus/opaque_shading=1
```

在仓库根目录复现双路径计时与独立的逐灯画质测试。两条命令各自使用新的结果目录。

```powershell
py -3.11 samples/deferred-benchmark/run_benchmark.py --exe bin/deferred-2251/godot.windows.editor.x86_64.exe --mode both --phase timing --lights 1 64 256 --size 1920x1080 --warmup 750 --frames 600 --repeat 3
py -3.11 samples/deferred-benchmark/run_benchmark.py --exe bin/deferred-2251/godot.windows.editor.x86_64.exe --mode both --phase capture --lights 1 64 256 --size 1920x1080 --warmup 180 --verify-lights
```

[测试场景](../samples/deferred-benchmark/benchmark.tscn) · [基准使用说明](../samples/deferred-benchmark/README.md) · [视口调度](../servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp) · [Deferred 全屏着色](../servers/rendering/renderer_rd/shaders/forward_clustered/deferred_lighting.glsl)
