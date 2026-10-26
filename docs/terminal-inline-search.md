# 终端内嵌查找与独立查找窗口

## 入口与范围

| 入口 | 行为 |
| --- | --- |
| ⌘F、工具栏放大镜、编辑 → 查找 | 当前活动终端右上角显示小查找框 |
| Control+Shift+F、终端右键“查找…” | 显示完整独立查找窗口 |
| Control+F | 保持终端原有按键行为 |
| 小框的展开按钮、完整窗口的“收回终端” | 切换呈现形态，保留查询和当前位置 |
| 搜索输入中的 Enter / Shift+Enter | 下一项 / 上一项 |
| 搜索输入中的 Esc、查找关闭按钮 | 关闭查找，恢复当前终端焦点 |

小框为一行输入框、范围标识、匹配计数、上下导航、展开和关闭按钮。大小写、正则、循环、颜色和“关闭时清除高亮”继续在完整窗口设置，两种形态共用同一份状态。默认当前标签范围，循环与关闭清除高亮开启；颜色沿用已有全局设置。

在完整窗口选择“本窗口全部标签”后，收回的小框仍跨标签查找，显示“全部标签”或叠页图标。结果定位可激活同一工作窗口内其他分屏的标签，小框跟随该终端；不会搜索其他独立工作窗口。右键入口绑定产生菜单的终端。

## 布局与状态

小框是终端容器上方的独立覆盖层，最大宽度 520pt，不挤压终端，不改变 PTY 行列数。覆盖层的空白区域不拦截终端选区、滚动和右键。分屏变窄时依次改用范围图标、隐藏计数、收起上下按钮；输入、展开、关闭保留，Enter / Shift+Enter 始终可用。鼠标悬停或辅助功能可读取完整范围和状态。

切换标签或分屏时，小框跟随当前终端。主页隐藏小框，回到终端恢复；标签刷新不会移除小框。展开和收回只重挂同一个原生搜索输入控件，不关闭搜索、不重置结果，也不重新从终端选区覆盖关键词。关闭后再次打开才沿用有效单行选区预填规则（不超过 512 字节）。

输入时更新高亮和计数，按回车或导航按钮才滚动定位。输入法组合文本的回车和 Esc 交给输入法处理。空查询、无匹配、非法正则、查询过长、循环关闭时到达边界以及结果截断都有状态反馈。

关闭操作遵守“关闭时清除高亮”；取消该选项时保留高亮并继续跟随输出。关闭工作窗口会彻底取消查找任务、清理高亮和界面。标签关闭或移窗也会清除其旧查找结果并重新绑定入口。输入变化、关闭和目标变化使旧异步请求失效，过期结果不能重新高亮或切换标签。

AppKit 的 `performFindPanelAction` 和 `performTextFinderAction` 统一进入 Docklark 的共享查找控制器，不额外弹出 SwiftTerm 内置查找条。查找不发送远端命令，不修改终端鼠标选区或剪贴板。

## 验证

新增 `TerminalSearchPresentationTests`，覆盖快捷键及右键入口、双向切换、选项与当前位置保留、覆盖层尺寸与鼠标穿透、窄分屏、跨标签导航、输入法命令处理、关闭与异步取消、原生查找响应、错误状态、移窗回调及中英文布局。菜单测试另覆盖工具栏/编辑菜单默认小框及主页禁用。

运行相关回归：

```bash
xcrun swift build --arch arm64 --product XShellMac
xcrun swift test --arch arm64 --filter 'TerminalSearchPresentationTests|SearchAndLayoutTests|LiveSearchRegressionTests|InteractionTests|TerminalHistoryTests|WorkspaceMenuControllerTests|LocalizationTests|TextEditingShortcutsTests|WindowTabNavigationTests'
XSHELL_UI_EVIDENCE="$PWD/build/inline-search-ui" DOCKLARK_UI_LANGUAGE=zh-Hans \
  xcrun swift test --arch arm64 --filter 'TerminalSearchPresentationTests|WorkspaceMenuControllerTests|LocalizationLayoutTests|LocalizationTests'
```

界面证据保存在忽略目录 `build/inline-search-ui/`：`inline-{light,dark}-{en,zh-Hans}.png`、`window-{light,dark}-{en,zh-Hans}.png`、`narrow-{light,dark}-{en,zh-Hans}.png`。这些截图由离线测试窗口通过系统合成器捕获，内容均为样例输出，不连接服务器。

真实 SSH/Shell/Vim 中的 Control+F、持续大量输出、实体输入法候选选择及已安装应用的操作验收，应与离线自动化结果分别记录。开发预览使用独立应用身份和临时连接目录。

### 2026-10-26 验证结果

- Apple Silicon 开发构建与独立 Debug 预览应用构建、签名通过；未运行正式 DMG 打包，未替换已安装应用。
- 相关 XCTest 共 107 项通过（AppKit 101 项、SessionCore 6 项），0 失败。中文模式另执行 36 项（AppKit 30 项、SessionCore 6 项），0 失败。此次为相关回归集合，不代表全仓库测试。
- 新增 15 项回归：查找呈现与键盘/布局 14 项、菜单及工具栏入口 1 项。真实键盘复核发现并修复了原生搜索提交路径的问题，新增窗口事件路由测试覆盖 Return、小键盘 Return、Shift+Return、Esc 和输入法组合期间的放行。
- 已检查中英文、深浅主题、正常宽度与窄分屏的 12 张查找界面截图；窄分屏等待 AppKit 完成延迟布局后再进行定位和截图。
- 独立离线预览通过实际鼠标和键盘验收：⌘F 小框、上下按钮、Enter / Shift+Enter、展开/收回、Control+Shift+F 完整窗口、右键查找、工具栏查找、Esc 清理，以及 4 个标签共 12 个匹配的循环定位。收回后保留全部标签范围；普通 Control+F 未打开查找。
- 尚未进行真实 SSH、Shell/Vim 字节交互、实体输入法候选选择或安装版验收。自动化只模拟组合文本，不等同于实体输入法验收。
- 日志保存在 `build/inline-search-ui/validation/`；源码与文档空白检查通过。构建、预览和截图均位于忽略目录。
