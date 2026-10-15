# ZMODEM 稳定性与终端键盘兼容

## 行为与安全边界

上传保持用户确认后向当前 SSH 会话发送 `rz -E` 的流程，不更换传输协议，也不绕过堡垒机权限。已知文件大小后进度条固定显示实际比例；握手、文件确认、批次结束分别显示等待阶段和时长。上传的主进度以远端 ZACK/ZRINIT 确认为准，进入 FIFO 的数据单独提示，不提前宣告完成。恢复中和等待最终确认时仍禁止普通输入、仍允许用户取消。

接收解析区分 CRC 不符、转义错误、CRC 字段编码错误、包长超限及取消；XON/XOFF 可以夹在 ZDLE 转义对和 CRC 字段中。可恢复的数据/帧头错误请求 ZRPOS，从最后校验成功并写入临时文件的偏移继续。重同步时只接受 CRC 正确且偏移匹配的 ZDATA，或所有字节已接收后的匹配 ZEOF；残留二进制绝不交给终端输入或渲染器。

下载在 ZRINIT 中声明 32 KiB 接收窗口，避免无界连续发送放大错误后的残留数据。同一无进展恢复最多重试 3 次，每次等待 5 秒；每批累计最多 12 次；同次恢复累计最多丢弃 16 MiB 数据，重发 ZRPOS 不重置丢弃计数。超限、对端取消、包长超限、磁盘错误、非法文件名或越界数据仍失败关闭连接。单文件上限为 4 GiB − 1 字节（4,294,967,295），单批上限为 10 GiB/256 文件；同名自动改名、原子发布、符号链接保护、ZCOMMAND 拒绝和缺少 OO 的安全收尾保留。跨连接断点续传不在范围内；非零 ZRPOS 只允许请求本次已发送的范围。10 GiB 单文件使用已有 SFTP，其 64 位偏移不受 ZMODEM 限制。

## 性能与诊断

CRC 使用不可变查找表；上传每个窗口最多读取 64 KiB，保持 1 KiB 协议子包，将一个窗口合并为一次 FIFO 写入，减少逐包 seek/read 和主线程写入完成回调。遵守远端声明的接收窗口容量。保留现有单所有者同步状态机，**没有将协议状态随意并行化或宣称消除了所有主线程耗时**。

收到有效 ZRPOS 后，先发送最多 1 KiB、以 ZCRCW 结束的同步段，收到匹配 ZACK 才继续正常窗口或发送 ZEOF；空文件和文件末尾也先等待确认。等待期间合并重复位置请求，不重复排队整窗口，不刷新超时期限；确认超时仍使用有界重试。

macOS 统一日志的 `ZMODEM` 类别和运行日志的 `zmodem/protocol_diagnostic` 直接记录阶段、CRC 类型、有效偏移、缓冲大小、重试次数、首次错误、累计及当前恢复丢弃字节、最终失败原因；会话内最多保留 64 条诊断元数据。不依赖界面抽样，不记录传输内容、路径、密码或终端按键，不启用 SwiftTerm 的原始字节调试日志。故障原因仍需以实际日志确认，不能单凭 SSH 的退出码 255 认定网络故障。

## 键盘策略

终端获得焦点时，Ctrl+C 始终中断，Command+C 有非空选区时复制、无选区时按 Ctrl+C 语义中断；Ctrl+Shift+C、右键和编辑菜单仍仅复制。普通输入框和撰写框的 Command+C 不转发到终端。中断按下和释放绑定原终端与连接代次，增强协议使用 Control 修饰而不是 Super，长按和重复事件不重复发送。ZMODEM 进行中仍调用原取消确认，不向数据流插入 `0x03`。

终端右键菜单 → **小键盘模式**：

- **数字优先（默认）**：普通终端协议下，真实数字小键盘输入 0–9、小数点、加减乘除、等号和 Enter；不会因远端 DECKPAM 模式变成 q–y。
- **跟随远端应用模式**：保留标准应用小键盘编码，供依赖它的程序使用。

选项保存于 `Docklark.Keyboard.KeypadMode`，不改变连接配置格式。独立 Home/End/Insert/Delete/PageUp/PageDown 按物理键和功能字符分类，去掉 macOS 对导航区误附的 numericPad 标志；PC Insert/Help 统一为 Insert。应用级 `DocklarkApplication` 在默认 Help 分发前处理焦点终端的 Insert，兼容物理键码 114、Insert／Help 功能字符与部分驱动产生的 Help 标志变化；同一次物理按下的重复表示只发送一次。保留光标应用模式、修饰键及协商后的 Kitty 键盘协议。按下/松开使用一致的导航键身份，兼容先松开 Fn 的情况；释放绑定原终端和连接代次，失效代次不会向新标签发送释放事件。SwiftTerm 在终端失焦后会清除已报告按键，此时安全消费释放事件。

应用不修改服务器 TERM、vimrc、系统全局键位或 Karabiner。普通输入框、其他 Command 快捷键和其他窗口不受此兼容层接管；终端中断会丢弃当前输入法预编辑。Home/End 发送真正的终端按键，不替换成 Ctrl+A/E 或 Vim 的 0/$；Insert 不替换成字母 i。2026-10-15 本机另行备份并为 Control/Command 左键互换及 Ctrl+C 转复制三条映射添加 Docklark 例外；这不是应用功能，不改变其他用户配置。

2026-10-15：修正 AppKit `moveToLeftEndOfLine` / `moveToRightEndOfLine` 被误编码为 `Esc+b` / `Esc+f` 的问题。普通协议下 Command＋左右方向键现在与 Home/End 使用相同的光标模式编码；协商后的增强键盘协议保留原有 Command 组合键身份。本机 Karabiner 经用户授权，另行备份并将 Docklark 加入导航重映射的终端排除名单；此本机配置不属于仓库修改，也不会由应用自动修改其他用户的配置。完整验证与鼠标策略见 [终端兼容性验收](terminal-compatibility.md)。

## 自动化验证

```sh
xcrun swift test --arch arm64
swift build -c release --product ZModemProbe
ZMODEM_PROBE="$PWD/.build/release/ZModemProbe" LRZSZ_BIN=/path/to/test-tools/bin INTEROP_LARGE_MIB=513 python3 scripts/test-zmodem-interop.py
```

互操作脚本依赖测试环境已有的 `rz`、`sz` 和 Python，不由应用安装任何远端/本地工具。损坏 2 MiB 文件的一个有效载荷字节，在上传、CRC32 下载、CRC16 下载三个方向观察重试并校验 SHA-256；8 MiB 下载另外注入损坏并延迟重传请求 1.2 秒。保留批量、空文件、全字节、Unicode、重名用例。大文件可用 `INTEROP_LARGE_MIB` 或 `INTEROP_LARGE_BYTES` 指定，二者互斥，最大 4,294,967,295 字节，写入和 SHA-256 均为流式操作。

`TransferRecoveryTests` 覆盖错误分类、转义分片、非零重传、重试/缓冲上限、取消、残留数据隔离、远端确认进度和连续批次。`TransferKeyboardRegressionTests` 覆盖导航区、Insert/Help、小键盘两种策略、输入法/焦点、增强协议按键释放，以及等待动画到确定进度的连续更新与窗口复用。CI 设置 `XSHELL_UI_EVIDENCE` 时输出 `transfer-confirmed-progress.png`。

## 必须另外完成的实机验收

自动化本地管道测试不能代替真实 SSH/JumpServer、实体 108 键键盘或用户电脑上的 AppKit 动画验收。

| 场景 | 验收要求 |
| --- | --- |
| 24 MB 压缩包和 100 MiB 文件，连续上传/下载 | 直连及 JumpServer 分别执行，SHA-256 一致，传输正常收尾后可继续敲命令 |
| 等待握手、重传、最终确认、取消、失败后新批次 | 状态和百分比一致，不持续摆动，不误报完成，取消仅影响本会话 |
| `vim --clean` 与日常 Vim 配置 | 普通/插入模式分别验证 Home/End/Insert、小键盘数字和运算符 |
| 分屏、多窗口、中文输入法、Cmd/Ctrl 快捷键 | 不串会话，不接管输入框，中断与复制按选区规则分流 |

仓库测试代码本身不代表这些实机场景已验证。交付时分别记录本地针对性测试、完整 CI 和实机验收状态。
