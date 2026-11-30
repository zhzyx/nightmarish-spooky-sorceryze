# GPUScene HZB 设备验收

使用 Windows 10 19045、Ryzen 9 5950X、RTX 2070 SUPER 和 NVIDIA 32.0.15.9159。Vulkan 与 D3D12 都使用同一份单精度 Forward+ 编辑器。引擎 SHA-256 为 `f6bbee5cb5727a880616b3148f8a0df79bb08cb705504c1a822fc9fc31b7817c`。[构建、源文件摘要与环境](final/candidate.json) · [技术方案与十轮仲裁](../../design-docs/godot-gpu-scene-hzb-20261129.md)

## 场景与画面

夹具有两个相隔 34 个单位的库房，共 1,024 个货箱，另有带门缝的门板、条纹、分层货架、地板和可识别的彩色观察点，合计 1,140 个网格实例。CPU 遮挡关闭。闭门可以遮住后排货箱，门缝应始终保留其后可见的物体，开门的第一帧就应露出门后的物体。所有图像来自实际绘制。[完整场景](../../tests/servers/rendering/verify_gpu_scene_hzb.gd) · [闭门帧](final/vulkan-b_hzb-correctness-color-0.json.closed.png) · [开门第一帧](final/vulkan-b_hzb-correctness-color-0.json.opened.png)

| 检查 | 方法与结果 |
| --- | --- |
| 首帧实际剔除 | 从 GPU 回读 indirect 参数。闭门时 A 从 571 个降至 274 个；B 用前段 6 个画门，后段从 565 个减到 268 个。两种路径均减少 297 个（52.0%）。 |
| 动态画面 | 主视口 511×289，第二视口从 257×153 改到 263×157。覆盖开关门、槽删除及重新创建、相机切换、两个同时观察同一世界的视口。每后端跑 7 种模式 × 2 种见证 × 10 个阶段。共 280 张画面，200 次与各自 legacy 基线的逐像素 RGB 对照，差异像素为 0。第二种见证在可见片元中编码 `FRAGCOORD.z`。 |
| 分段回退 | 强制 B 前段已提交、后段走原视锥参数，两个后端颜色和片元深度都与原结果相同。每份日志的 45 对参数全部满足“前段 + 后段 = 原视锥结果”。 |
| 整视图旁路 | A 路径分别使用“单采样、关闭预通道”和“开启预通道、2× MSAA”。在两个后端逐一开关 HZB，测试进程中 HZB 调用数均为 0。四组条件各 10 张图与对应关闭基线相同。[Vulkan](final/fallback/vulkan-fallback-summary.json) · [D3D12](final/fallback/d3d12-fallback-summary.json) |
| 金字塔 | 每个后端都以独立 RD 直接读取 6 组 R32F 层次深度的所有 87,626 个 texel，逐值匹配参考，包括奇数尺寸、单像素宽和高。 |
| 原生深度附件 | 直接检验“写真实附件 → 采样建塔 → LOAD → 再读附件”。Vulkan D24S8 和 D32S8、D3D12 D32S8 每项核对 171 个 mip 值及 187 个重载之后的原深度。该卡的 D3D12 后端报告 D24S8 采样不可用。 |
| 仓库真实主深度 | RenderDoc 在两个后端分别捕获 B 开/关 HZB 的闭门第 105 帧。在最后一个有实例的不透明绘制之后，读取 511×289 D32S8 主附件。每个后端比较的 147,679 个像素中有 124,930 个非背景像素，差异像素 0，最大深度差 0，原始字节全部相等。候选捕获中可定位前段、建塔、剔除和后段。[捕获方法与结果](final/renderdoc_native_depth.md) |
| 整数矩形 | CPU 枚举 14,235 个闭区间、128,115 次深度比较。20,204 次拒绝全部满足逐像素遮挡条件，另有 32,037 次保守放行。 |
| 真实 GPU 投影与压实 | 在 Vulkan/D3D12 的普通和常驻两个 shader 变体各跑 12 个定向用例。两侧完全被墙挡住的 2 项被拒绝，孔洞、同深度、误差带、跨近面、相机在盒内、屏幕边缘、无效包围盒等其余 10 项按预期保留；逐项核对 GPU 返回的实例索引和 ordinal。常驻变体再用 2 个用例核对越界和已回收的 slot，均保留。Vulkan shader 工具链会输出既有的 OpArrayLength 提示，这两个 slot 用例也在 Vulkan 上实际通过。[Vulkan](final/bounds_vulkan.txt) · [D3D12](final/bounds_d3d12.txt) |

[Vulkan 功能结果](final/vulkan-correctness-summary.json) · [D3D12 功能结果](final/d3d12-correctness-summary.json) · [金字塔与原生附件](final/raw_hzb_mip_summary.json) · [CPU 参考](final/cpu-reference.json)


## 性能实测

下表为毫秒，差值取“HZB 开启 − 同一路径仅视锥剔除”。GPU 两个绝对值各自取独立进程 P95 的中位数；Δ 列先逐进程配对再取中位数。低面数每条件 6 对，高面数每条件 3 对。

| 后端 | 路径 | 工况 | GPU P95 关 → 开 | GPU ΔP95 | 整帧 ΔP95 | CPU 渲染 ΔP95 |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| Vulkan | A | 12 三角/箱，闭门 | 0.092 → 0.165 | +0.073 | +0.135 | +0.130 |
| Vulkan | A | 12 三角/箱，开门 | 0.085 → 0.157 | +0.072 | +0.128 | +0.161 |
| Vulkan | B | 12 三角/箱，闭门 | 0.091 → 0.175 | +0.084 | +0.157 | +0.094 |
| Vulkan | B | 12 三角/箱，开门 | 0.082 → 0.162 | +0.080 | +0.158 | +0.107 |
| Vulkan | A | 3,072 三角/箱，闭门 | 0.607 → 0.529 | -0.079 | -0.177 | +0.145 |
| Vulkan | B | 3,072 三角/箱，闭门 | 0.340 → 0.284 | -0.056 | -0.075 | +0.049 |
| D3D12 | A | 12 三角/箱，闭门 | 0.114 → 0.179 | +0.065 | +0.131 | +0.189 |
| D3D12 | A | 12 三角/箱，开门 | 0.103 → 0.173 | +0.070 | +0.192 | +0.223 |
| D3D12 | B | 12 三角/箱，闭门 | 0.090 → 0.176 | +0.086 | +0.176 | +0.146 |
| D3D12 | B | 12 三角/箱，开门 | 0.075 → 0.161 | +0.086 | +0.148 | +0.133 |
| D3D12 | A | 3,072 三角/箱，闭门 | 0.605 → 0.422 | -0.183 | +0.048 | +0.230 |
| D3D12 | B | 3,072 三角/箱，闭门 | 0.334 → 0.280 | -0.055 | -0.081 | +0.140 |

在低面数工况，建塔和剔除比省下的绘制成本高。以闭门为例，GPU 时间戳记录的 B 建塔/剔除在 Vulkan 上为 0.041/0.021 ms，在 D3D12 上为 0.056/0.029 ms。高面数常驻路径在两个后端的配对中位数均节省 GPU 和整帧时间；D3D12 的三对 B GPU P95 差值范围为 −0.055 至 +0.011 ms，有一对反向。A 的高面数 D3D12 测试节省 GPU 时间，但整帧 P95 配对中位数增加 0.048 ms。各项 CPU P95 均增加。

现阶段适合将开关用于已知受顶点处理限制、首批有有效遮挡物的场景，并用真实游戏镜头复测。开阔区、低面数网格、第一批无法形成遮挡的视图不宜全局启用。额外准备一遍候选、逐 mip 派发和 B 的附件重载都是下一次优化可以独立度量的开销。

[低面数 Vulkan](final/vulkan-timing-summary.json) · [低面数 D3D12](final/d3d12-timing-summary.json) · [顶点压力 Vulkan](final/vertex-stress/vulkan-timing-summary.json) · [顶点压力 D3D12](final/vertex-stress/d3d12-timing-summary.json) · [Vulkan 分项时间戳](final/vulkan-profile-summary.json) · [D3D12 分项时间戳](final/d3d12-profile-summary.json)

B 只切段、不建塔不做遮挡的闭门对照各采三对。相对未切段的 B，Vulkan GPU/整帧 P95 增加 0.010/0.019 ms，D3D12 的 GPU P95 中位差为 0.000 ms、整帧差为 −0.009 ms。[Vulkan 切段对照](final/split-timing/vulkan-timing-summary.json) · [D3D12 切段对照](final/split-timing/d3d12-timing-summary.json)

## 复跑

在仓库根目录使用已构建的编辑器和装有 Pillow 的 Python 3.11。功能测试启用异步诊断，正式计时关闭诊断、读回、截图与分项分析。独立的 `--profile` 运行保留 RD 时间戳。计时视口 960×540，各进程预热 60 帧后采 120 帧；同一路径交替执行 HZB 开、关。按独立进程配对后再求差值的中位数。帧间隔包含主循环与呈现；GPU 视口用 GPU 时间戳；CPU 渲染指标取场景设置及视口渲染的 CPU 时间之和。

```powershell
$editor = (Resolve-Path bin/godot.windows.editor.x86_64.exe).Path
$evidence = 'data-collection/gpu-scene-hzb-20261129/rerun'
$verify = 'tests/servers/rendering/verify_gpu_scene_hzb.py'
py -3.11 $verify $editor $evidence
py -3.11 $verify $editor $evidence --timing --repeats 6
py -3.11 $verify $editor $evidence --vertex-stress --modes a_frustum a_hzb b_frustum b_hzb
py -3.11 $verify $editor $evidence --vertex-stress --timing --repeats 3
py -3.11 $verify $editor $evidence --split-timing --repeats 3
py -3.11 $verify $editor $evidence --profile --modes a_frustum a_hzb b_frustum b_split b_hzb
py -3.11 tests/servers/rendering/verify_gpu_scene_hzb_reference.py
py -3.11 tests/servers/rendering/verify_gpu_scene_hzb_fallback.py $editor "$evidence/fallback"
```

两个底层 RD 测试均可在任一空的 Godot 项目中用相同编辑器、`--rendering-method forward_plus`、`--rendering-driver vulkan` 或 `d3d12` 启动。使用 `--script <绝对脚本路径> -- <绝对 GLSL 路径>`。mip 测试对应 `gpu_scene_hzb.glsl`，投影边界测试对应 `gpu_scene_cull.glsl`。[mip 测试](../../tests/servers/rendering/verify_gpu_scene_hzb_mips.gd) · [投影边界测试](../../tests/servers/rendering/verify_gpu_scene_hzb_bounds.gd)
