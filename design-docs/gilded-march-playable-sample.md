# 金岬荒境可玩示例

将原创 Gilded March 地形演示作为 `samples/gilded-march` 示例交付。收录 March 场景、16 个 Terrain3D 区域、可玩脚本、布局与观景点、素材许可及 Windows 启动入口。

- 使用支持原生 Terrain3D 的同版本编辑器从新缓存导入工程，核对场景、16 个地形区域和资源加载。
- 按示例说明启动，使用 Tab 切换步行、WASD 移动、数字键 1 至 4 切换观景点。检查导入与运行日志、资源许可与设计来源。
- 在 Windows Forward+ 支持的 GPU 上回读默认 Auto 的实际超分算法及回退。基础运行依赖原生地形，Auto 集成验证依赖 Windows 超分辨率。

## 风冠残堡

山顶建筑群从两条既有道路进入，布局由种子复现。生成器先展开到达印契、解锁侧门和进入王座厅的任务顺序，再据此布置门洞、礼拜室、住屋楼梯和碰撞。验收覆盖镜像布局、侧门捷径和二层通行；王座厅预留 Boss 场地。

王座厅、东西住屋与八种任务翼各保留一套 UV2 网格和定向 LightmapGI。按当前种子加载对应三套资源，保持任务门和印契可交互。改动房型或固定灯具后重烘受影响的变体，并在相同灯具、相机和超分设置下检查开关贴图的画面。[示例入口及实拍](../samples/gilded-march/README.md)

## 交付工单

[实施工单 #2243](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2243) · [父工单 #2240](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2240)
