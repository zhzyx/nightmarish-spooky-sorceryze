# Forward+ MultiMesh GPU 逐实例 LOD

Windows x64 编辑器，Godot 4.8.beta.custom_build.aab89dc65 含本次工作树改动。Vulkan 1.4.325、D3D12 12_0，NVIDIA GeForce RTX 2070 SUPER，驱动 32.0.15.9159。下列采样使用同一份编辑器，SHA-256 为 `de9d633bf4425d12f60e4cc151d74bb4e9bb40646c25d0d58b454f30fd0c7ffe`。[构建日志](build-final.txt)

## 启用与范围

在项目设置中开启 `rendering/renderer/forward_plus/multimesh_gpu_lod` 并重启。开关默认关闭。使用单精度桌面 Forward+、Vulkan 或 D3D12、3D MultiMesh，以及带索引和 LOD 的不透明三角形 surface。Viewport 的 `mesh_lod_threshold` 需要大于零。无 LOD、透明、2D、自定义 indirect MultiMesh 和超出工作缓冲预算的 surface 走原有路径。首版沿用 MultiMesh 的组包围盒剔除。空间层次和逐实例遮挡剔除均在本次范围之外。

GPU 读取现有实例变换，结合节点变换、网格包围盒、相机和 surface 的 LOD 阈值选级。针对每个 surface 分桶并保持桶内源实例顺序，每级绑定对应索引数组并提交一条 indexed indirect 命令，空级的 instance count 为零。顶点着色器按原始实例索引读取变换、颜色和自定义数据。主颜色与深度预通道共享结果，阴影 pass 按 Godot 的阴影 LOD 参数单独分桶。每视图创建临时缓冲和描述符，这部分 CPU 成本包含在下面的实测中。[绘制准备](../../servers/rendering/renderer_rd/forward_clustered/MultiMeshLOD.cpp) · [GPU 选级与分桶](../../servers/rendering/renderer_rd/shaders/forward_clustered/multimesh_lod.glsl)

## 画面与命令验证

功能场景包含 135 个有独立颜色和自定义数据的实例、两个 surface，每个 surface 有三级可通过轮廓识别的几何体。对照组将相同实例拆成独立 MeshInstance3D，使用原生 LOD。材质将源实例编号、颜色和自定义数据分别写入颜色通道。测试对比 640 × 360 主窗口的完整 RGB 图像。相机移动和父节点非均匀缩放、可见实例前缀缩至 67、修改单个变换、切换正交、关闭 LOD、开关方向光阴影均在覆盖范围内。

Vulkan 和 D3D12 各跑深度预通道开和关，共 32 次图像比较，逐次差异均为 **0 像素**。旧版整组 LOD 首帧与参考图相差 1,082 像素。开启阴影在参考图上改变了 252 像素。GPU 参数读回显示两个 surface 的首帧各有 45 / 45 / 45 个实例，六条有效命令。将可见前缀缩至 67 后，两组命令共提交 134 个实例。[逐项结果](final/summary.json) · [GPU 首帧](final/vulkan-gpu-color.initial.png) · [原有路径首帧](final/vulkan-legacy-color.initial.png)

混合场景另加入 16 个共用网格的普通 MeshInstance3D，在候选配置中同时打开 GPUScene 合批、实例剔除、常驻剔除和 HZB 开关。无预通道时日志记录这 16 个实例用一次 GPUScene 绘制提交，有预通道时日志记录 HZB 路径 A 实际执行；同帧仍有六条 MultiMesh LOD 命令。两个后端合计另做 32 次全帧比较，全部 0 差异。这里验证两条路径共存，遮挡剔除覆盖的是已有 GPUScene 路径中的普通网格。[混合场景图像结果](coexistence/summary.json) · [GPU 命令与 HZB 日志](coexistence/vulkan-gpu-prepass.txt)

## 4,096 实例性能

单个 MultiMesh、单个 surface，三档网格分别含 512、32、2 个三角形，覆盖同一方形。全近景的实际命令计数为 4,096 / 0 / 0，混合距离为 1,024 / 1,024 / 2,048，两个后端一致。用间接命令中的实例数乘以各级的三角形数，新路径的单次颜色绘制分别提交 2,097,152 和 561,152 个三角形。读回在独立进程中进行。引擎自带的 viewport primitive 统计仍由 CPU 填写，因此没有用它计算逐实例三角形数。[间接命令读回](final/audit.json)

640 × 360，关闭垂直同步、深度预通道和投影阴影。每个配置预热 80 帧、采样 160 帧，做三组独立进程配对，交替开关次序。下表为同组 P95 的「开启减关闭」，单位 ms，负值表示耗时下降。CPU 为引擎 frame setup 与 viewport 渲染 CPU 时间之和，GPU 为 viewport 的 GPU 时间，帧间隔为进程实际帧间隔。[三组分项与配对差值](final/timing.json)

| 后端 | 场景 | CPU P95 差 | GPU P95 差 | 帧间隔 P95 差 |
| --- | --- | ---: | ---: | ---: |
| Vulkan | 全近景 | +0.142 | −0.018 | +0.017 |
| Vulkan | 混合距离 | +0.023 | −0.190 | −0.113 |
| D3D12 | 全近景 | +0.457 | +0.017 | +0.401 |
| D3D12 | 混合距离 | +0.097 | −0.110 | −1.289 |

混合距离下，两个后端三组采样的 GPU P95 均下降。全近景没有几何节省，Vulkan 的 GPU 差值方向随轮次变化，D3D12 的 CPU 开销更明显。帧间隔还包含窗口与调度开销，单台机器的合成场景数据不能推算游戏帧率。

## 复跑

从引擎仓库根目录运行，Python 3.11 需要 Pillow。功能、混合场景、计数审计与性能计时分别启动真机窗口。计时期间请串行运行各配置。

```powershell
$editor = 'bin/godot.windows.editor.x86_64.exe'
$runner = 'tests/servers/rendering/verify_multimesh_gpu_lod.py'
$outputDir = 'data-collection/multimesh-gpu-lod-20261129'
py -3.11 $runner $editor "$outputDir/final"
py -3.11 $runner $editor "$outputDir/coexistence" --coexistence
py -3.11 $runner $editor "$outputDir/final" --audit
py -3.11 $runner $editor "$outputDir/final" --timing --repeats 3
```
