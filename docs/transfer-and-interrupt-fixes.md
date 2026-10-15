# ZMODEM 与终端中断修复

日期：2026-10-15。代码、独立协议对端和本地 PTY 验证与真实服务器、实体键盘验收分别记录。

## 问题与行为

本机日志显示，原 47 MB 下载在约 1,569,792 字节处重复出现 CRC32 错误，随后不到一秒触发旧的 1 MiB 重同步丢弃上限。其他客户端也失败，因此尚不能认定最初的错误发生在 Docklark、远端 `sz` 或堡垒机中的哪一层。本地中继对 8 MiB 文件注入损坏并延迟反向请求 1.2 秒，复现了提前失败；声明 32 KiB 接收窗口后，同样条件可以恢复并保持 SHA-256 一致。

- ZMODEM 单文件上限为 4,294,967,295 字节（4 GiB − 1 字节），每批不超过 10 GiB / 256 文件。上传和下载使用相同限制，协议位置仍为 32 位；不允许截断高位来伪装支持 10 GiB 单文件。
- 10 GiB 单文件使用已有 SFTP；SFTP 保留 64 位偏移，不新增硬上限。其目录属于 SSH 入口，不自动跟随终端内 `ssh`、`sudo` 或堡垒机资产切换。
- 下载声明 32 KiB 分段窗口；同次无进展恢复累计丢弃上限为 16 MiB。重发请求不清零预算；每 5 秒重试，连续最多 3 次，每批最多 12 次，仍保留 CRC、长度、偏移和原子保存检查。
- 上传收到 ZRPOS 后先发至多 1 KiB 的 ZCRCW 同步段，等待匹配 ZACK 后继续普通窗口或 ZEOF。相同位置的重复请求合并，超时重试有界；空文件及末尾同步也需要确认。这修复了独立 lrzsz 故障注入下的重复整窗口发送问题。
- `zmodem/protocol_diagnostic` 在事件产生时落盘，包含 `first_error`、`failure`、`offset`、`discarded_bytes`、`recovery_discarded_bytes`、`retry` 等元数据。不记录文件内容、路径、终端输入或凭据。

## 中断与复制

| 焦点及按键 | 行为 |
| --- | --- |
| 终端 Ctrl+C | 中断前台程序或丢弃未提交命令，不额外发送回车 |
| 终端 Command+C，有非空选区 | 仅复制 |
| 终端 Command+C，无选区 | 按 Ctrl+C 语义中断 |
| Ctrl+Shift+C、右键或编辑菜单复制 | 仅复制；无选区时不执行中断 |
| 输入框、搜索框、撰写框 Command+C | 保留原生复制 |
| 空且未处于输入法预编辑的撰写框 Ctrl+C | 保留转发到当前会话的行为，不广播 |
| ZMODEM 中的中断键 | 进入现有取消确认，不向二进制流插入 `0x03` |

中断使用原会话输入通道。普通模式发送 `0x03`，增强协议发送 Control+C 的按下与释放，不发送 Super+C。同一按键的重复派发和长按不重复中断；释放绑定原终端及连接代次，重连或切换目标不会串会话。

应用入口只提前转交已经被中断路由接管的释放事件，避免 AppKit 在 Command 仍按住时吞掉 keyUp，导致后续按键被误判为重复或增强协议缺少释放；其他按键保持默认分发。这一平台兼容点也见 [OpenJDK 的 macOS 事件分发实现](https://github.com/openjdk/jdk/blob/master/src/java.desktop/macosx/native/libosxapp/NSApplicationAWT.m)。

本机发现 Karabiner 的 `left_control ↔ left_command` 两条规则和 `Ctrl+C → Command+C` 规则未排除 Docklark。已先备份 `~/.config/karabiner/karabiner.json` 为 `karabiner.json.backup-docklark-interrupt-20261015-194757`，只在这三条规则的 `frontmost_application_unless.bundle_identifiers` 增加 `^dev\.harry\.xshellmac\.prototype$`；与备份做结构比较，其他值未变。这是本机维护，不作为应用功能，也不修改其他用户的 Karabiner 配置。

## 自动化验证

```sh
xcrun swift test --arch arm64
xcrun swift build --arch arm64 -c release --product ZModemProbe
ZMODEM_PROBE="$PWD/.build/release/ZModemProbe" \
LRZSZ_BIN=/tmp/docklark-interop-peer/bin INTEROP_LARGE_MIB=513 \
python3 scripts/test-zmodem-interop.py
```

独立 lrzsz 0.13.1 已验证：双向五文件批次、双向 513 MiB（537,919,488 字节）传输、上传及 CRC16/CRC32 下载单次损坏恢复、8 MiB 下载损坏并延迟请求 1.2 秒、两端同名保护。文件 SHA-256 一致；对端为既有临时测试工具，没有全局安装，也没有连接用户服务器。

`TransferLimitTests` 用稀疏文件覆盖超过 512 MiB、跨越 2 GiB、单文件上限及上限加一、每批恰好 10 GiB及超限、独立文件数量上限。边界文件读取仅触及末尾小块；这不等于完整传输了接近 4 GiB 的文件。互操作脚本支持二选一的 `INTEROP_LARGE_MIB` / `INTEROP_LARGE_BYTES`，写入和摘要都按块处理。

`InterruptRoutingRegressionTests` 覆盖复制分支无终端写入、输入法预编辑、重复派发、增强协议修饰和释放、失效连接及焦点；`TerminalLifecycleTests` 在真实本地 zsh 和临时回环 SSH 中，以两个中断快捷键验证 `sleep`、`tail -f`、未提交命令及中断后继续执行，并验证两种快捷键的传输取消确认。

全量测试的最终结果和复核记录见 [测试报告](TEST_REPORT.md#2026-10-15终端中断与-zmodem-恢复修复)。

## 尚需实机验收

1. 构建输入提交后，按仓库打包流程安装新版本；开发构建测试不证明 `/Applications` 中的旧副本已经更新。
2. 在安装版用实体键盘分别验证左右 Control/Command：无选区停止 `tail -f`，有选区 Command+C 只复制，Ctrl+C 丢弃未提交命令。核对普通输入框与其他应用的复制粘贴。
3. 直连与原堡垒机分别下载原 47 MB 文件和超过 512 MiB 文件；记录远端 `sz --version`、堡垒机版本和两端 SHA-256。若仍固定位置报 CRC，比较同一资产直连与经过堡垒机的结果，不通过跳过校验宣告成功。
4. 经对应资产的 SFTP 入口传输 10 GiB 文件并校验 SHA-256。本轮没有执行这一真实大文件测试，也没有承诺任何远端的策略或容量上限。

本轮不增加跨连接断点续传、自动切换资产或绕过堡垒机策略；协议最终失败仍清理临时文件并安全结束当前 SSH 会话。
