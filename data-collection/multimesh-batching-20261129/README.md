# Forward+ 跨 MultiMesh 合批

在项目设置中启用 `rendering/renderer/forward_plus/multimesh_batching`，重启编辑器或游戏。该开关默认关闭，独立于 `multimesh_gpu_lod` 和 `multimesh_gpu_culling`。实现覆盖单精度 Windows Forward+ 的 Vulkan 和 D3D12。

## 引擎实现

Unreal 的 `FInstanceCullingContext::SetupDrawCommands` 在允许压缩命令时检查相邻命令的 `StateBucketId`、`CullingPayloadFlags` 及 direct/indirect 模式变化。本实现沿用按绘制状态判定的做法，并处理 Godot 每个 MultiMesh 独立持有实例缓冲的差异。UE 对照位置为 `Engine/Source/Runtime/Renderer/Private/InstanceCulling/InstanceCullingContext.cpp`。

1. 在颜色、深度或阴影通道拿到最终渲染列表后，寻找相邻且状态兼容的 3D MultiMesh 三角形表面。匹配网格表面、材质和描述符、渲染标志、实例数据布局以及镜像绕序。一个批次最多包含 64 个节点。[批次构造](../../servers/rendering/renderer_rd/forward_clustered/MultiMeshBatch.cpp)
2. 将各资源当前可绘制前缀的变换、颜色和自定义数据放入共享 GPU 缓冲。静态资源按源缓冲 RID、上传版本、当前变换缓冲偏移和实例数复用。通过公共 API 取得可写 RD 缓冲后，渲染器从实时缓冲复制数据。保留的静态缓存最多 16 MiB，每次渲染列表准备另设 16 MiB 的新实例数据预算。[缓冲版本和外部写入](../../servers/rendering/renderer_rd/storage_rd/mesh_storage.cpp)
3. 开启逐实例剔除或 GPU LOD 时，每个 LOD 从当前视图已经选定的命令中读取各节点的幸存数，计算前缀和，写一条合并的 indirect 命令。基于 HZB 的颜色通道使用该通道最终采用的可见列表。顶点着色器由前缀找到节点，恢复其局部 `INSTANCE_ID`，并用该节点自己的场景记录读取变换和 instance uniform。正常运行期间整个过程无需 CPU 回读可见数量。[命令聚合](../../servers/rendering/renderer_rd/shaders/forward_clustered/multimesh_batch.glsl) · [顶点数据寻址](../../servers/rendering/renderer_rd/shaders/forward_clustered/scene_forward_clustered.glsl)

当颜色通道沿用深度预通道的同一份可见列表，渲染器核对有序的源资源、版本与原命令后，直接复用深度通道的合并命令和实例表。如果当前视图用 HZB 生成了新的可见列表，颜色通道会为它生成自己的命令。

多个 GPU LOD 会把提交顺序从按节点改为按 LOD。首版要求这些节点的世界包围盒可信且互不相交，避免改变共面片元的绘制顺序。透明、模板、材质叠加、自定义 indirect、2D、运动矢量和多视图等路径沿用引擎原来的提交方式。单级合批保留节点及其局部实例的原顺序。

## 复现

```powershell
py -3.11 -m SCons platform=windows target=editor arch=x86_64 d3d12=yes vulkan=yes accesskit=no debug_symbols=no extra_suffix=mmbatch -j14
py -3.11 tests/servers/rendering/verify_multimesh_batching.py bin/godot.windows.editor.x86_64.mmbatch.exe data-collection/multimesh-batching-20261129/verified --bench 5
py -3.11 tests/servers/rendering/verify_multimesh_instance_culling.py bin/godot.windows.editor.x86_64.mmbatch.exe data-collection/multimesh-batching-20261129/compatibility --cases frustum hzb-mixed lod-shadow
```

## 自测结果

Windows 10 专业版，Ryzen 9 5950X，GeForce RTX 2070 SUPER，驱动 32.0.15.9159。在同一份带工作区修改的编辑器上分别启停合批，使用 640 × 360 的真实图形窗口。基准提交为 `aab89dc65247`，候选二进制 SHA-256 为 `958d0e3057d0ed3430e63e83111e7b707bfb1df9a29b4d731a3c98cba27234aa`。[构建日志](build-final.txt) · [完整结果](verified/results.json)

Vulkan 和 D3D12 各通过 15 个功能场景，每个后端逐像素比较 47 对 RGB 图像，每一对差异均为 0。测试材质以局部 `INSTANCE_ID`、实例颜色、自定义数据及节点 shader 参数着色，覆盖移动、前缀截断、销毁重建、两个节点共享一个资源和通过 RD 写入实例数据。[测试场景](../../tests/servers/rendering/verify_multimesh_batching.gd) · [断言与驱动脚本](../../tests/servers/rendering/verify_multimesh_batching.py)

| 场景 | 实际观测 |
| --- | --- |
| 6 个独立资源，每组 12 个实例 | 主颜色绘制 6 → 1，合并命令含 72 个实例 |
| 逐实例视锥、距离和 HZB | 单开视锥时合并命令含 54 个实例；10 单位距离限制时为 18 个；在视锥场景放置遮挡墙并开启 HZB 后为 18 个。后两项分别运行 |
| 三级 LOD + 视锥 | 18 条绘制 → 3 条；GPU 回读三个实例数为 18、18、18。另一个按节点分布远近距离的场景得到 24、24、24 |
| 两个材质表面与普通 GPUScene 同屏 | 主颜色绘制 13 → 3，其中普通 Mesh 保持 1 条，6 个双表面 MultiMesh 从 12 条降到 2 条 |
| 回退与边界 | 透明和重叠多 LOD 维持原顺序。已覆盖索引及非索引绘制、阴影、中间节点零可见、整组零可见、关闭剔除只开 LOD，以及材质、镜像和布局不兼容 |
| 旧路径 | 两后端均通过既有视锥、普通 GPUScene 与 MultiMesh 同屏的 HZB，以及基于独立 MeshInstance 参考的 LOD 和阴影回归 |

功能验证从 GPU 异步读回实际使用的 indirect 参数，并在提交点记录绘制数。性能测试关闭验证日志和回读。[Vulkan HZB 提交](verified/vulkan-hzb-on.txt) · [D3D12 LOD 提交](verified/d3d12-lod-on.txt) · [Vulkan 回归](compatibility/vulkan-verification.json) · [D3D12 回归](compatibility/d3d12-verification.json)

## 性能

开关顺序按轮交替，关闭垂直同步。每次进程预热 60 帧并采样 120 帧。表中数值为 5 轮各自帧中位数的中位数，单位毫秒，箭头从关到开。CPU 一栏为帧准备 CPU 时间与该视口测得的渲染 CPU 时间之和，GPU 一栏取该视口的 GPU 时间。Vulkan 数据取自完整验证。首轮 D3D12 计时与其他 GPU 测试有重叠，表中采用额外五轮独立复测，复测期间每 350 毫秒检查一次其他 Godot 渲染进程。[D3D12 独立复测](timing-d3d12/results.json) · [采样时段](timing-d3d12/window.txt)

| 工作量 | 后端 | 主颜色绘制 | CPU ms | GPU ms |
| --- | --- | ---: | ---: | ---: |
| 1,024 个节点 × 8 个实例 | vulkan | 1024 → 16 | 0.839 → 0.449 | 0.198 → 0.172 |
| 64 个节点 × 32 个实例，剔除及三级 LOD | vulkan | 192 → 3 | 0.590 → 0.540 | 0.577 → 0.593 |
| 1,024 个节点 × 8 个实例 | d3d12 | 1024 → 16 | 1.033 → 0.434 | 0.319 → 0.288 |
| 64 个节点 × 32 个实例，剔除及三级 LOD | d3d12 | 192 → 3 | 0.712 → 0.752 | 0.679 → 0.687 |

静态小节点场景在两个后端都降低了 CPU 和 GPU 耗时。剔除加三级 LOD 的场景同样减少了约 98% 的绘制命令，Vulkan 的 CPU 时间下降，D3D12 的 CPU 时间略增，两者的 GPU 时间分别增加 0.016 ms 和 0.008 ms。逐实例分类仍按节点执行，合批另有按 LOD 汇总命令以及顶点阶段查找所属节点的成本。上述计时来自合成场景。
