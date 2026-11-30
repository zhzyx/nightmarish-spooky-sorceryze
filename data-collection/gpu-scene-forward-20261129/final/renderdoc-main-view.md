# 最终候选主视图 RenderDoc 证据

Windows RTX 2070 SUPER、驱动 32.0.15.9159、RenderDoc 1.44。候选 SHA-256 为 `01ACF9DDCFFECD39F527FBAF38D0D16C5B09A1A5840AF07FDAA9823B6A4D88AE`。256×256 原功能夹具开启 batching 和 GPU culling，与性能测试错开运行。两份 RDC 留在本机 TEMP。文件名、SHA-256、事件和资源使用序列见 [renderdoc-main-view.json](renderdoc-main-view.json)。

| 后端 | 计算事件 | Remap 屏障 | Args 屏障 | 间接参数读取事件 | 实际索引数 × 实例数 |
| --- | ---: | ---: | ---: | --- | --- |
| Vulkan | 29 | 59 | 59 | 71、77、82、88 | 36×2、36×2、36×2、36×3 |
| D3D12 | 90 | 137 | 145 | 146、153、159、166 | 36×2、36×2、36×2、36×3 |

两后端各有一次 4×1×1 compute dispatch。参数缓冲的 20 个 DWORD 均为 `[36,2,0,0,0, 36,2,0,0,0, 36,2,0,0,0, 36,3,0,0,0]`。Vulkan 列出四个 `vkCmdDrawIndexedIndirect`。D3D12 的四个 indexed indirect 子动作是 147、154、160、167。Remap 与参数资源均由计算阶段写入，屏障后分别用于图形着色和间接参数。RenderDoc 将 Vulkan 的 SSBO 顶点访问分类为 `VS_RWResource`，D3D12 将图形描述符访问分类为 `All_Resource`。图形 shader 中的 remap 声明为只读。

Vulkan 开启了诊断回读，因此参数资源在计算与图形提交之间还有 CopySrc。D3D12 关闭诊断回读。D3D12 首次触发抓到 Frame 0，重放缺少目标主视图的 dispatch 和 draw。延迟到启动约 8 秒后重抓得到 Frame 388。

## 本机复现

在仓库根目录执行。临时项目配置沿用 `tests/servers/rendering/verify_gpu_scene.py` 中功能夹具的 256×256 配置，两个 GPUScene 开关设为 true，VSync 设为 1，让抓取等待期间维持普通帧率。临时脚本只增加场景布置后等待的时间。

~~~powershell
$rdoc = 'C:/Program Files/RenderDoc'
$probeRoot = Join-Path $env:TEMP 'gpu-scene-renderdoc-20261129'
$fixture = Join-Path $probeRoot 'fixture'
New-Item -ItemType Directory -Path $fixture -Force | Out-Null
$probe = (Get-Content tests/servers/rendering/verify_gpu_scene.gd -Raw).Replace(
    'for i in 30:', "await create_timer(25.0).timeout`n`tfor i in 30:")
[IO.File]::WriteAllText((Join-Path $fixture 'probe.gd'), $probe)
@(
    'config_version=5',
    '[application]', 'config/name="GPUScene verification"',
    '[display]', 'window/size/viewport_width=256', 'window/size/viewport_height=256', 'window/vsync/vsync_mode=1',
    '[rendering]', 'renderer/rendering_method="forward_plus"',
    'renderer/forward_plus/gpu_scene_batching=true', 'renderer/forward_plus/gpu_scene_culling=true'
) | Set-Content (Join-Path $fixture 'project.godot')
$driver = 'vulkan'  # Repeat with d3d12 after the first process exits.
$env:GPU_SCENE_REPORT = Join-Path $probeRoot "$driver-fixture.json"
Remove-Item Env:GODOT_GPU_SCENE_CPU_REFERENCE,Env:GPU_SCENE_BENCHMARK,Env:GPU_SCENE_EXPOSED_BOUNDS -ErrorAction SilentlyContinue
if ($driver -eq 'vulkan') { $env:GODOT_GPU_SCENE_VERIFY = '1' }
else { Remove-Item Env:GODOT_GPU_SCENE_VERIFY -ErrorAction SilentlyContinue }
$exe = (Resolve-Path bin/godot.windows.editor.x86_64.exe).Path
& (Join-Path $rdoc 'renderdoccmd.exe') capture -c (Join-Path $probeRoot $driver) --wait-for-exit $exe --path $fixture --rendering-method forward_plus --rendering-driver $driver --script res://probe.gd
~~~

启动约 8 秒后，在夹具窗口按 F12 抓取，或用 RenderDoc Python 的 TargetControl 请求一帧。本次自动触发调用 `EnumerateRemoteTargets("", 0)`、`CreateTargetControl("", ident, "Local GPUScene fixture", False)` 和 `TriggerCapture(1)`。空主机名指向本机。在 RenderDoc 的 Event Browser 查询 dispatch 与四条 draw，在 Resource Inspector 和 Buffer Viewer 查看两块缓冲的使用和内容。

自动核验使用 `ReplayController.GetRootActions()` 递归枚举事件，`SetFrameEvent()` 选择事件，`GetUsage(resourceId)` 读取使用序列，`GetBufferData(resourceId, 0, 0)` 读回参数。记录覆盖抓取帧的命令、资源和参数。性能来自独立测量。
