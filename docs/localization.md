# 界面语言

Docklark 首次启动使用美式英文。通过 macOS 菜单栏的 Docklark → Language（中文界面为“语言”）选择 English 或简体中文。选择会保存在本应用的偏好中。提示窗口提供“立即重启 / Restart Now”和“以后手动重启 / Restart Later”：立即重启按现有退出流程确认并结束会话与传输，待旧进程完全退出后重新打开当前应用；以后手动重启继续使用当前语言，在下次启动时应用新语言。当前窗口、随后打开的窗口和 SSH 认证弹窗在重启前继续使用本次启动的语言；选择回当前语言会取消待生效的切换。

## 实现约定

- 全新用户先进入三步初始化引导，首次默认英文。引导独立持有 `Localizer`，选择中文后即时刷新引导、菜单及颜色编辑；不修改全局 `L10n` 启动快照。完成时保存偏好，语言变化则自动重启一次。已有配置或已知应用偏好的升级用户保持原启动路径。草稿恢复、失败处理和隔离预览见 [首次启动引导](onboarding.md)。

- `AppLanguage` 与 `Localizer` 位于 SessionCore，仅依赖 Foundation。`L10n` 是不可变的启动快照，不在运行中替换全局语言。
- 双语资源位于 SessionCore 的 `Resources/en.lproj` 和 `Resources/zh-Hans.lproj`，使用稳定的语义键、位置参数和显式单复数条目。查询缺少译文时回退英文。
- 偏好键为 `Docklark.Language`，不写入 catalog.json。`DOCKLARK_UI_LANGUAGE` 只携带语言代码，供 SSH 认证、会话桥接子进程继承当前语言，也供隔离测试使用；不改变终端的 LANG 或 LC_*。
- AppKit 初始化前设置进程内的语言偏好，不修改 macOS 全局语言或地区。系统拥有的权限提示仍由 macOS 管理。
- `ApplicationRelaunch` 在正常退出获准后才启动重开辅助进程，等待旧 PID 退出以释放配置锁。取消退出不会留下稍后意外重开的请求；辅助进程准备失败时保留当前应用与已保存的语言选择。新进程不继承旧的 `DOCKLARK_UI_LANGUAGE` 覆盖。
- 立即重启适用于正常 `.app` 和独立开发预览。直接运行裸可执行文件，或使用 `--run-app` 创建的退出后会被删除的临时应用包时，会提示手动重开并保留当前应用，避免退出后无法找到程序。
- 配置枚举原始值、默认目录“默认”、内置配色保存名称及 Keychain 标识保持兼容。目录和内置配色通过显示名称映射本地化，选择仍绑定原始路径或 ID。自定义名称、命令、文件路径和远端输出原样保留。
- Swift Package 资源包放在应用的 `Contents/Resources` 中，满足资源查找与代码签名要求。开发预览与正式打包共用这一布局。
- 英文使用 Quick Connect、Connection Manager、Command Composer、Send Without Enter、Send & Execute、Keepalive、Port Forwarding、Private Key、Passphrase、Host Key Fingerprint 等术语。简体中文保留原有含义。

## 验证方式

先运行 `bash scripts/check-environment.sh`，再编译 `xcrun swift build --arch arm64 --build-tests`。AppKit 测试使用 `--no-parallel`，两种语言分别运行：

```sh
DOCKLARK_UI_LANGUAGE=en xcrun swift test --arch arm64 --skip-build --test-product XShellMacTests --enable-xctest --disable-swift-testing --no-parallel
DOCKLARK_UI_LANGUAGE=zh-Hans xcrun swift test --arch arm64 --skip-build --test-product XShellMacTests --enable-xctest --disable-swift-testing --no-parallel
DOCKLARK_UI_LANGUAGE=en xcrun swift test --arch arm64 --skip-build --test-product SessionCoreTests --enable-xctest --disable-swift-testing --no-parallel
DOCKLARK_UI_LANGUAGE=zh-Hans xcrun swift test --arch arm64 --skip-build --test-product SessionCoreTests --enable-xctest --disable-swift-testing --no-parallel
```

`LocalizationTests` 检查默认语言、偏好、资源完整性、格式参数、英文术语、回退、单复数和配置兼容性。`LanguageSettingsTests` 检查菜单入口、勾选、延迟生效、取消待生效切换及认证子进程语言。`LocalizationLayoutTests` 检查窗口控件尺寸、认证原文和可滚动帮助；设置 `XSHELL_UI_EVIDENCE` 可保存界面缓存图。macOS 部分原生控件不会完整绘入缓存图，最终外观应以实际窗口截图为准。

ZMODEM 文案覆盖到协议错误，因此仍运行 `scripts/test-zmodem-interop.py`。本次使用本机已有的独立 lrzsz 0.13.1 对端：普通上传和下载的空文件、二进制、中文、空格文件名及多窗口数据包校验通过。故障注入重传用例失败；在未修改的 HEAD 源码对照中，同样在偏移 15360 和 80896 反复重传后达到上限。该既有失败单独记录，本次未改动协议行为，也未将整个互操作脚本标记为通过。

真实 SSH 登录、服务器上的 SFTP、远端文件传输和安装后的联合验收仍需与自动化测试分开记录。正式 DMG 打包继续要求构建输入已提交；本轮不自动提交或替换已安装应用。

## 2026-10-15 首轮多语言验证记录

- macOS 27 / Apple Silicon / Xcode 27 环境检查、Debug 与 Release arm64 编译通过。
- 英文与简体中文各运行 152 项 AppKit XCTest，全部通过；核心各 397 项，0 失败，各有 5 项按环境或显式开关跳过。
- 两种语言各 941 个资源键一致，格式参数匹配；1097 处固定键本地化调用的键与参数数量检查通过。
- 原生离线预览实际验证英文 → 选择中文但本次保持英文 → 退出重开变中文 → 切回英文并再次重启。连接管理、连接属性、内置目录显示和英文原生文件选择器已检查；实际窗口截图保留在本次验收对话中。
- 将 Release 可执行文件、Info.plist 和资源包复制到仓库外的独立临时应用包，从 `/tmp` 调用不会建立连接的会话桥接失败路径，英文和中文提示均按预期加载，退出码为预期的 1；未创建 GUI、打开配置或连接 SSH。该临时包的严格本地签名检查通过。
- 版本规则、旧构建副本清理测试、Shell 语法、plist/strings 格式和 `git diff --check` 通过。
- ZMODEM 独立对端验证结果及 HEAD 对照失败见上文，不将故障注入用例记为通过。

## 重启选项增强验证

- 语言提示提供“立即重启 / Restart Now”和“以后手动重启 / Restart Later”；回车选择立即重启，Escape 选择以后重启。
- 中英文完整 AppKit 回归各 159 项通过。补充临时开发包保护后，两种语言的重启及语言设置针对性测试各 13 项通过；核心本地化测试各 6 项通过。Debug、Release arm64 编译及资源格式、空白检查通过。
- 原生隔离预览验证：以后重启保留当前进程和当前语言；立即重启后旧 PID 消失、新 PID 自动启动，英文 → 中文、中文 → 英文均正确。普通手动退出不会再次打开应用。双语提示窗口截图保留在本次验收对话中。
- 自动化覆盖退出取消后清除请求、重复请求只安排一次重开、准备失败保留当前应用、等待旧进程退出以及路径中的空格和引号。真实 SSH 会话及传输运行时的完整重启仍待人工联合验收；未替换已安装应用或生成新的正式 DMG。
