# MultiMesh 逐实例剔除真机验收

Godot 4.8.beta.custom_build.aab89dc65，Windows x64 Forward+，NVIDIA GeForce RTX 2070 SUPER。使用本工作树构建的编辑器，测试脚本自行生成测试项目并打开实际渲染窗口。下列结果来自同一份候选的 Vulkan 与 D3D12 路径。[设计仲裁与十轮记录](../../design-docs/godot-multimesh-instance-culling-20261129.md) · [最终构建日志](build-final.log)

设置位于 `rendering/renderer/forward_plus/`。打开 `multimesh_gpu_culling` 并重启即可启用主摄像机逐实例视锥剔除；`multimesh_instance_cull_distance` 大于零时启用项目级最大距离；打开 `gpu_scene_hzb` 后，单采样主颜色通道可利用已有深度预通道继续剔除遮挡。两种 GPUScene 普通实例开关和 `multimesh_gpu_lod` 都可独立设置。[设置文档](../../doc/classes/ProjectSettings.xml)

实际纳入的是可由静态顶点包围盒保守描述的显式 3D 不透明三角形。普通索引和非索引绘制都可参与。已暴露或动态顶点、压缩几何、覆盖包围盒、改变顶点位置的材质等沿原绘制路径或原 LOD 路径处理。仅做剔除时遇到单独的优化 shadow mesh，也保留原来的颜色与深度行为。Motion 使用基础列表，阴影独立，主相机距离上限不裁掉阴影投射物。不强制开启预通道。HZB 只对能保守证明的投影做拒绝。[绘制准备](../../servers/rendering/renderer_rd/forward_clustered/MultiMeshLOD.cpp) · [GPU 筛选与稳定压紧](../../servers/rendering/renderer_rd/shaders/forward_clustered/multimesh_lod.glsl) · [同帧 HZB 消费](../../servers/rendering/renderer_rd/forward_clustered/GPUSceneHZBForward.cpp)

## 正确性

每个后端 15 个用例。独立 MeshInstance3D 按已知源 ID、颜色、自定义数据与可见条件生成参考图。各后端的候选画面均与各自参考逐像素一致。距离用例关闭剔除后相差 676 像素，阴影开关改变 252 像素，证明这两项比较可以识别绘制错误。[Vulkan 汇总](final/vulkan-verification.json) · [D3D12 汇总](final/d3d12-verification.json)

| 用例 | GPU 参数与图像观测 |
| --- | --- |
| 视锥、无网格 LOD | 135 个源实例实际提交 90 个；非索引三角形、正交相机也为 90 个 |
| 只显示前 67 个 | 排除视锥外的源实例后提交 34 个，跨线程组的源 ID 和材质属性与参考一致 |
| 项目距离上限 10 | 同处视锥内的 4 个实例提交 3 个；等于上限以及中心超过上限但包围盒近端仍在范围内的均保留 |
| 全部被距离排除 | 已绑定的绘制命令 instance count 为 0，背景正确 |
| 单个 MultiMesh 提供遮挡物和被遮挡物 | 同一预通道，关闭 HZB 提交 4 个，开启后提交 3 个；两幅图相同。禁用预通道或设置忽略遮挡时仍提交 4 个 |
| 关闭/打开遮挡物，同帧多个视口 | 出现和消失的首帧与独立参考一致；不同视口各自得到 3 或 4 个可见实例 |
| 普通 GPUScene 与 MultiMesh 同屏 | 普通 GPUScene HZB 的 draw 阶段 active=1，MultiMesh 同帧的 HZB 命令提交 3 个，两条路径的映射正确 |
| 组 LOD、逐实例 LOD 与阴影 | 只开剔除时保留原非零组 LOD；开启逐实例 LOD 后，两 surface 的相机、变换、可见前缀、正交、阴影等 8 个阶段均匹配参考 |

这里的提交数来自颜色通道采用的 indirect 参数。每个桶仍有绘制命令，instance count 可以是 0。[纯 MultiMesh 参数](final/vulkan-hzb-cull-lod0-hzb1.log) · [混合绘制参数](final/d3d12-hzb-mixed-cull-lod0-hzb1.log)

另在原有仓库场景复测了普通 GPUScene 与常驻 GPUScene 两条 HZB 路径。两后端各运行有/无 HZB 配置，对比遮挡门开关、移除、摄像机切换、双视口及调整视口大小后的整帧颜色与可见片元深度编码图，均与各自基线一致。[Vulkan 仓库回归](warehouse/vulkan-correctness-summary.json) · [D3D12 仓库回归](warehouse/d3d12-correctness-summary.json)

## 性能

640 × 360，关闭垂直同步，每个网格 288 个三角形，固定相机，两个配置使用相同深度预通道。每个进程预热 50 帧、采样 72 帧，按关开、开关、关开做三组独立配对。视锥用例比较原绘制与启用剔除。遮挡用例两组都启用距离/视锥路径且距离无限，仅切换 HZB。表中为组内 P95 的开启减关闭，再对三组取中位数，单位 ms。CPU 是引擎 frame setup 加 viewport 渲染 CPU 时间，GPU 来自 viewport 时间戳。[Vulkan 采样](final/vulkan-timing.json) · [D3D12 采样](final/d3d12-timing.json)

| 后端 | 场景 | 原始 → 最终实例数 | CPU P95 差 | GPU P95 差 | 帧间隔 P95 差 |
| --- | --- | ---: | ---: | ---: | ---: |
| Vulkan | 全可见 | 2,048 → 2,048 | +0.065 | +0.027 | +0.375 |
| Vulkan | 多数在视锥外 | 2,048 → 256 | +0.064 | −0.059 | −0.032 |
| Vulkan | 多数被遮挡 | 2,049 → 1 | +0.063 | −0.069 | −0.275 |
| D3D12 | 全可见 | 2,048 → 2,048 | +0.194 | +0.014 | +0.057 |
| D3D12 | 多数在视锥外 | 2,048 → 256 | +0.128 | −0.067 | +0.038 |
| D3D12 | 多数被遮挡 | 2,049 → 1 | +0.078 | −0.059 | −0.585 |

视锥和遮挡各自减少了两个后端的 GPU 时间，全可见场景则增加了计算开销。CPU 时间在六项测量中都有增加，D3D12 的部分视锥场景虽降低 GPU P95，实际帧间隔 P95 仍增加 0.038 ms。以上数据仅描述这块显卡和上述几何负载。遮挡场景另用独立进程直接读取相同预通道下的两组参数。[HZB 关闭](final/d3d12-bench-occluded-cull-lod0-hzb0-audit.log) · [HZB 开启](final/d3d12-bench-occluded-cull-lod0-hzb1-audit.log)

## 运行方法

从本仓库根目录使用 Python 3.11 和 Pillow。下列命令串行使用 GPU。专用脚本用独立进程读回 indirect 参数，正式计时禁用读回。

```powershell
$editor = 'bin/godot.multimeshcull-selftest.exe'
$outDir = 'data-collection/multimesh-instance-culling-20261129'
py -3.11 tests/servers/rendering/verify_multimesh_instance_culling.py $editor "$outDir/final"
py -3.11 tests/servers/rendering/verify_multimesh_instance_culling.py $editor "$outDir/final" --timing --repeats 3
py -3.11 tests/servers/rendering/verify_gpu_scene_hzb.py $editor "$outDir/warehouse" --modes a_legacy a_hzb b_legacy b_hzb
```

构建使用 `py -3.11 -m SCons platform=windows target=editor arch=x86_64 d3d12=yes vulkan=yes accesskit=no debug_symbols=no -j10 bin/godot.windows.editor.x86_64.exe`，随后复制为测试文件名以固定二进制。SHA-256 为 `07c047882a6a1582ccef5fc7f545a52f107557009654be46f011d87703db8c1e`。[场景脚本](../../tests/servers/rendering/verify_multimesh_instance_culling.gd) · [验收与计时脚本](../../tests/servers/rendering/verify_multimesh_instance_culling.py)
