# Windows 默认渲染驱动

Windows 的 Forward+ 和 Mobile 项目在没有指定驱动时应优先使用 Direct3D 12，编辑器和运行时使用同一平台默认值。标准 Windows 编辑器同时编入 D3D12 与 Vulkan，以支持手动选择 Vulkan 和已有的驱动回退。Compatibility 使用 OpenGL，其他平台继续使用各自的默认驱动。

在支持两种 API 的 Windows GPU 上，使用未指定驱动的项目启动编辑器和游戏，检查实际渲染驱动。另行验证项目覆盖、命令行选择 Vulkan 和 Compatibility 渲染模式。

[交付工单 #2255](https://github.com/zhzyx/nightmarish-spooky-sorceryze/issues/2255)
