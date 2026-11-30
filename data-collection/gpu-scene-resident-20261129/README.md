# 常驻 GPUScene 与普通实例剔除实测

同一个 Windows 编辑器在 NVIDIA GeForce RTX 2070 SUPER 上分别运行 Vulkan 和 D3D12。候选程序 SHA-256 为 `187a91a054e4bafac4cc880152e45b6b9906b0586cb9d2f9d623104633e41828`。可见数来自 GPU 写入的 indexed indirect 参数。功能核对时异步读回，帧时间测量时关闭读回。[程序和驱动记录](final/candidate.json)

## 功能对照

| 验证对象 | 两个后端的结果 |
| --- | --- |
| 相交空间组中的普通单 surface 节点 | 初始相机下 4 个空间组通过，102 个候选进入 GPU、38 个保留；64 个独立实例被剔除 |
| 常驻表上传 | 初建上传 102 个包围盒槽（每槽 28 字节）和 17,952 字节绘制行。静止阶段两张表新增上传均为 0 |
| 生命周期 | 创建、静止、跨格移动、隐藏、删除、替换、切相机、还原。两种启用模式与全关的八张整图逐阶段 SHA-256 相同 |
| 同帧两个视口 | 两个 SubViewport 共享 World3D，摄像机相距 32 单位；移动节点前后，两个视口的四张图与全关分别一致 |
| 混入读取原始 INSTANCE_ID 的材质 | 整视图退出常驻路径，原实例号对应的蓝色、黄色及普通材质的白色像素保留 |

功能夹具使用单精度 Forward+、透视相机、无深度预通道和 CPU 遮挡剔除。三种模式为全关、仅常驻剔除、常驻剔除加自动合批。各模式均使用独立进程。[Vulkan 八阶段](final/vulkan-resident_only-correctness-0.json) · [D3D12 八阶段](final/d3d12-resident_only-correctness-0.json) · [同帧双视口](final/vulkan-resident-views-0.json) · [材质回退](final/d3d12-resident_only-fallback-0.json)

同一候选也重跑了阶段 A 的两个后端。原场景的颜色绘制从 6 次降至 4 次，可见项从 11 项降至 9 项。LOD 与外部可写顶点缓冲用例的画面均与阶段 A 验收一致。[阶段 A 回归](final/stage-a-regression)

## 一万普通节点

960 × 540 的透视视图渲染一万个独立 `MeshInstance3D`，共用一个不透明索引盒网格，每个节点一个 surface。原路径在 CPU 裁到 6,488 个；仅合批路径将它们从 3 次绘制合为 1 次。常驻剔除与合批同时开启时，CPU 交出 10,000 个，GPU 留下相同的 6,488 个并执行 1 次间接绘制。静止帧两张常驻表上传 0 字节；每帧仍需上传 16 字节/项的候选，共 160,000 字节，另有批描述。普通视口的对象数和三角形统计按提交候选累计，实际 GPU 可见数以诊断中的间接参数为准。[Vulkan 仅合批](final/vulkan-batch-audit-0.txt) · [Vulkan 常驻剔除](final/vulkan-resident-audit-0.txt)

每个后端、每种模式各运行两个进程，正反顺序各一轮，每轮预热 90 帧、记录 180 帧。下表为两轮共 360 帧的 P95，单位为毫秒。CPU 包括引擎帧准备与视口 CPU 渲染，GPU 为视口 GPU 时间，整帧取相邻进程帧回调的间隔。[Vulkan 统计及区间](final/vulkan-resident-benchmark-summary.json) · [D3D12 统计及区间](final/d3d12-resident-benchmark-summary.json)

| 后端 | 配置 | CPU P95 | GPU P95 | 整帧 P50 | 整帧 P95 |
| --- | --- | ---: | ---: | ---: | ---: |
| Vulkan | 全关 | 1.352 | 0.093 | 1.349 | 1.735 |
| Vulkan | 仅自动合批 | 1.482 | 0.094 | 1.382 | 1.810 |
| Vulkan | 自动合批＋常驻剔除 | 1.459 | 0.403 | 1.493 | 1.839 |
| D3D12 | 全关 | 1.191 | 0.352 | 1.044 | 1.485 |
| D3D12 | 仅自动合批 | 1.639 | 0.343 | 1.399 | 2.031 |
| D3D12 | 自动合批＋常驻剔除 | 1.433 | 0.620 | 1.564 | 1.868 |

相对已接入的仅合批路径，加入常驻剔除后，Vulkan 整帧 P95 增加 0.029 ms，D3D12 减少 0.163 ms。两后端的 GPU P95 分别增加 0.309 和 0.277 ms。相对全关，两个后端的整帧 P95 均上升。本轮保留默认关闭。当前每个绘制批次分配一个工作组，每 64 个候选做一次保序压实；这一万候选合成单批后由一个工作组连续处理。表中没有单独测量上传、CPU 准备与压实各自的耗时。[剔除计算着色器](../../servers/rendering/renderer_rd/shaders/forward_clustered/gpu_scene_cull.glsl)

## 老头环 demo《金岬荒境》

主关卡 `March.tscn` 在 1440 × 810、2/3 渲染比例下测试五个机位。Vulkan、D3D12 各测原画质 Auto/DLSS SR 和 Bilinear。四种组合中开启常驻开关后，五个机位均走常规收集；主关卡的比较反映回退配置的帧时间。[主关卡逐机位路径](demo/raw/routes.csv) · [逐轮计时](demo/raw/timings.csv) · [逐帧记录](demo/raw)

在独立的 demo 资产预览中，直接使用 `Landmarks.glb` 导入的 `Landmarks_层岩4` 和原材质「风蚀表面」。该网格在原资源中有 164 个引用、84 个索引、无导入 LOD。摆放 480 个普通节点后，CPU 空间组选出 145 个候选，GPU 再剔掉 51 个、保留 94 个。两个后端各有 24/24 个稳定诊断帧命中 B，包围盒和绘制行均零上传。开关前后、两后端的预览图 SHA-256 一致。[Vulkan 资产记录](demo/raw/vulkan-asset-preview-resident-audit.json) · [D3D12 资产记录](demo/raw/d3d12-asset-preview-resident-audit.json) · [实测预览图](demo/raw/vulkan-asset-preview-resident-audit.json.png)

下表给出整帧 P95，单位为毫秒。每个主关卡表项包含五机位、两轮运行共 1,200 帧；每个资产预览表项为两轮共 240 帧。两种配置均关闭阶段 A 的两个开关。主关卡没有实际常驻剔除提交，其波动无法归因为 GPU 剔除耗时。

| 场景 | Vulkan 全关 | Vulkan 启用常驻 | D3D12 全关 | D3D12 启用常驻 |
| --- | ---: | ---: | ---: | ---: |
| 主关卡 Auto/DLSS SR，回退 | 8.619 | 9.395 | 7.772 | 8.298 |
| 主关卡 Bilinear，回退 | 6.546 | 6.714 | 5.932 | 6.052 |
| 原始露岩网格独立预览，命中 | 0.644 | 0.646 | 0.586 | 0.746 |

## 复现

在引擎仓库根目录运行。输出目录可自行指定。

```powershell
py -3.11 tests/servers/rendering/verify_gpu_scene_resident.py bin/godot.windows.editor.x86_64.exe out/resident
py -3.11 tests/servers/rendering/verify_gpu_scene_resident.py bin/godot.windows.editor.x86_64.exe out/resident --benchmark --repeats 2
```
