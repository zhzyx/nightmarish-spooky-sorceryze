# 金岬荒境 · The Gilded March

原创地形示例。工程使用原生 Terrain3D，包含南肩废泉亭、西北台地的风冠残堡、玉灰河及两条古道。地形由 16 个区域组成，可在编辑器中继续雕刻。布局源文件和创作记录位于 [design](design)。

在 Windows 构建同一工作树的编辑器后，双击「游览金岬荒境.cmd」试玩，或双击「编辑地形.cmd」打开场景。也可以从已构建的编辑器中导入本目录的 `project.godot`，打开 `March.tscn`。构建与运行库准备见 [Windows 编辑器构建](../../Markdown/build/windows-editor/README.md)。

按 1 至 4 切换南肩、鸟瞰、旧渡和堡门。Tab 切换步行，WASD 行走，Shift 加速，H 隐藏提示，Esc 释放鼠标或退出。

在堡门视角按 Tab 上山入堡。默认种子 19 的藏印堂在主院西侧，靠近祭台按 E 取得印契，侧门捷径和王座厅随之开启。东侧住屋的楼梯通向二层看廊。在堡门观景模式按 R 可换种并重置任务。布局与复验方式见[城堡生成说明](design/风冠城堡生成与验证.txt)。

王座厅、藏印堂和住屋按布局加载预烘焙的 LightmapGI，试玩可直接使用。调整室内几何或固定灯具后，在本目录运行 `./design/indoor-lightmap-baker/rebake.ps1` 重烘全部房型；只烘王座厅可传 `-Rooms nave`，使用其他已构建的编辑器可传 `-EditorPath`。实机图见[城堡外观](views/13-windcrown-comparison.jpg)、[路线](views/14-windcrown-routes.jpg)、[室内光照前后](views/15-windcrown-lightmap-gi.jpg)和[同灯具 GI 开关对照](views/16-windcrown-lightmap-toggle.jpg)。

工程默认使用 Forward+、1440×810 和约三分之二内部渲染尺寸。时序超分模式默认为 Auto。运行时可在视口通过 `get_upscaling_info()` 读取实际算法及回退原因。

第三方素材来源见 [地表纹理](materials/CREDITS.txt)、[废泉亭](world/springhouse/CREDITS.txt) 和 [天空摄影](design/创作说明.txt)。
