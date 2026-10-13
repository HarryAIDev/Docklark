# Docklark 拖拽安装背景

正常入口保持不变：`bash scripts/build-and-run.sh`。构建完成打开 DMG，左侧应用拖到右侧 Applications；打包脚本不写入用户的 `/Applications`。

背景采用 Docklark 的深绿色与浅绿色配色，英文提示为：

- `Drag Docklark to Applications to install.`
- `Then open Docklark from Applications.`

图标位置、背景尺寸见 `installer.json`，插画与文字由 `scripts/dmg-layout.swift` 使用系统 AppKit 原生绘制。背景只有底色、落点区域、箭头及英文文案，不绘制不可点击的应用/文件夹副本。真正的 Docklark.app 与 Applications 符号链接仍由 Finder 显示。TIFF 同时包含 720×440 和 1440×880 像素表示，逻辑尺寸均为 720×440 点，避免 Retina 屏幕模糊或放大错位。原始背景预览保存在 `build/ui/installer-background.png`，不是 Finder 实机截图。

## 无界面打包与验证

`FinderLayout.dsstore.gz` 仍是六条记录的基础模板，`layout.json` 描述该基础模板。打包时使用独立的 `installer.json` 更新实际尺寸和位置，不需要重新生成或提交二进制模板。

1. 复制已签名应用、Applications 链接和背景，创建可写 HFS+ 临时镜像。
2. 挂载后用系统 Alias Manager 为背景创建 Carbon Alias。Finder 的 `icvp.backgroundImageAlias` 不是现代 URL bookmark；不能引用开发机上的背景路径，也不能复用其他镜像的卷标识和文件 ID。
3. 在固定容量内更新模板的图标布局和背景引用，保留 B-tree 分配信息；模板形状改变、数据截断或超出容量时明确失败，不生成未经验证的安装包。
4. 卸载、压缩成 UDZO，再在不同路径只读挂载。校验背景数据、1x/2x 尺寸、图标坐标、Alias 的实际目标、应用签名和模拟拖拽复制后的签名。

`dmg-alias.c` 仅用于构建，调用系统仍为 Finder 提供兼容性的旧 Alias API；不会编入或复制进应用。不调用 Finder Apple Events、不申请自动化权限、不修改 Finder 偏好，也不安装第三方 Python 包。

独立检查：`bash scripts/test-dmg-layout.sh`。Linux 检查模板读写、尺寸、二进制别名替换、截断及容量边界；macOS 还检查原生图片和系统 Alias。完整的镜像重挂载、签名、拖拽复制校验由 `scripts/package-dmg.sh` 执行。Finder 的最终视觉、实际鼠标拖拽、真实服务器及 JumpServer 仍需要实机验收。

## 本次回归修复边界

基线 `b4c27b7` 的 CI 中，两个分屏测试依赖 1280×820 大窗口及固定 790 点分隔位置，在较小虚拟屏幕上会被 AppKit 约束。仅对相关测试设置无标题栏的确定尺寸画布，保留生产窗口的屏幕适配及最小面板尺寸，同时增加小窗口下拒绝嵌套分屏、分隔条限幅且不丢会话的测试。不修改 SSH、密码/私钥认证、本地终端回退、输入处理或 ZMODEM 运行逻辑。
