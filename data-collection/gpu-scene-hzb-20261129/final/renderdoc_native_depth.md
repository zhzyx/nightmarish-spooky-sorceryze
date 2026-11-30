# RenderDoc 原生深度附件比对

在 NVIDIA GeForce RTX 2070 SUPER 上使用 RenderDoc 1.44（`050034a0`），分别捕获 Vulkan 与 D3D12 的 B frustum 基线和 B HZB 候选。Godot 候选 SHA-256 为 `f6bbee5cb5727a880616b3148f8a0df79bb08cb705504c1a822fc9fc31b7817c`。

| 后端 | 原生格式 | 尺寸 | 非背景像素 | 深度差异像素 | 最大绝对深度差 | 原始字节相等 |
| --- | --- | --- | ---: | ---: | ---: | --- |
| Vulkan | D32S8，单采样 | 511×289 | 124,930 | 0 / 147,679 | 0 | 是 |
| D3D12 | D32S8，单采样 | 511×289 | 124,930 | 0 / 147,679 | 0 | 是 |

在仓库用例的临时副本中保持关闭态，并在固定的第 105 帧捕获。回放定位最后一个有实例的 opaque draw，读取其绑定的主深度附件 mip 0、layer 0、sample 0。候选在前缀与后缀绘制之间出现 HZB mip 构建及剔除 dispatch，基线未出现该序列。每次比较检查 1,181,432 个原始字节与解码后的全部设备深度值。事件、资源格式、捕获哈希及读回哈希见 `renderdoc_native_depth.json`。

从仓库根目录复跑，路径不同的机器需更新脚本顶部的 RenderDoc 与仓库路径。脚本使用 `%TEMP%/tuan-hzb-renderdoc` 保存临时场景、捕获和结果。仓库证据只保留脚本及统计。

```powershell
$script = (Resolve-Path 'data-collection/gpu-scene-hzb-20261129/final/renderdoc_native_depth.py').Path
Start-Process 'C:/Program Files/RenderDoc/qrenderdoc.exe' -ArgumentList ('--python "{0}"' -f $script) -WindowStyle Hidden -Wait
Get-Content (Join-Path $env:TEMP 'tuan-hzb-renderdoc/results.json')
```
