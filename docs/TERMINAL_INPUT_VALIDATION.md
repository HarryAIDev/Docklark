# 终端会话与命令输入验证

日期：2026-10-13。以下结果来自本机开发构建，不代表生产服务器或 JumpServer 已验收。

2026-10-15：补充 Command+C 的“有选区复制、无选区中断”，并在本地终端及回环 SSH 验证两个中断快捷键。Karabiner 冲突处理和最新结果见 [ZMODEM 与终端中断修复](transfer-and-interrupt-fixes.md)；下表保留原日期的验证记录。

## 行为变化

- SSH 结束后在同一标签进入本地登录 zsh；保留标签 ID、历史输出、搜索和分屏归属。
- 会话内 `ssh` 桥接传递 Shell 已解析的连接参数；SSH 在独立 PTY 中运行，结束后释放等待中的桥接程序，返回原本地 Shell。
- 连接成功回调使用私有 Unix socket、连接代次和进程归属校验。SSH 进程启动只显示“正在连接”，收到本地受控回调后显示“SSH 已连接”。
- 重连使用最近发起的连接参数；收藏配置不变。工具栏重连会结束当前本地/远程进程，重新建立连接；普通手动 SSH 退出则保留原本地 Shell 的目录和变量。
- 移除 Shell 勾选限制、撰写框右侧两个按钮。Enter 提交正文和一次回车；Shift+Enter 换行；成功入队后清空且保留焦点；输入法选字和多行粘贴不自动执行。
- 当前目标按标签和连接代次绑定，切换目标清空旧草稿。多行粘贴与上传确认也重新核对连接代次，避免同一标签已切换到另一台机器后误发送。
- Ctrl-C 使用终端中断编码；Home/End 使用当前光标模式，修正 macOS 导航键 numericPad 标记导致 Vim 收到小键盘序列的问题。
- 每次 SSH 连接使用新的传输引擎；旧 PTY 的数据和发送回调不会进入本地或新连接。关闭操作不触发本地回退。

## 自动化结果

| 检查 | 结果 |
|---|---|
| `xcrun swift build --arch arm64 --product XShellMac` | 通过 |
| `xcrun swift test --arch arm64` | 137 项通过：AppKit 58 项，SessionCore 79 项，零失败 |
| 真实本地 zsh | Ctrl-C 取消未执行命令、中断 sleep 后继续输入；撰写框提交、多行命令、清空和焦点保持通过 |
| 临时回环 OpenSSH 服务 | 连接失败回退、手动 SSH 成功回调、最近目标重连、原目录保持、远端异常退出、本地 exit 和彻底关闭通过 |
| 真实 Vim | 普通/插入模式 Home/End 通过；随后扩充并单独重跑同一用例，本地和 SSH 回环两条路径均通过 |
| 传输生命周期 | 两轮 ZMODEM 握手、取消、返回本地、重新连接再次握手通过；传输时普通输入被阻止 |
| 独立 lrzsz 0.13.1 | 上传/下载各 5 个文件 SHA-256 一致；空文件、二进制、中文/空格名、多窗口数据包、两端同名保护通过 |
| `git diff --check` | 通过 |

回环测试只监听 `127.0.0.1` 的临时端口，使用临时主机密钥、测试身份密钥、配置和 known_hosts，结束后清理；不修改系统 SSH 服务或用户的 SSH 配置。lrzsz 从 Homebrew 校验的源码包在临时目录编译，没有全局安装。

独立互操作脚本可按以下方式复测；`LRZSZ_BIN` 指向包含 `rz`、`sz` 的测试工具目录：

```sh
xcrun swift build --arch arm64 --product ZModemProbe
ZMODEM_PROBE="$(xcrun swift build --arch arm64 --show-bin-path)/ZModemProbe" \
LRZSZ_BIN=/path/to/test-tools/bin \
python3 scripts/test-zmodem-interop.py
```

## 界面与待人工验收

已通过隔离 Debug 预览核对 Shell 复选框和撰写框右侧按钮已移除、撰写框占满宽度、Shift+Enter 换行、无连接时提示且保留草稿。中文输入法选字回车的“不提交”行为由 AppKit 测试覆盖。

仍需在用户实际环境验收：生产 SSH/JumpServer、MFA、堡垒机资产切换、真实断网、用户自定义 zsh/SSH 配置，以及所用中文输入法和外接键盘。生产文件上传/下载与同会话取消后的恢复也应按 `V1_ACCEPTANCE.md` 复测。

常规交互式 `ssh` 才纳入状态与重连管理；绝对路径调用、后台/转发模式、一次性远程命令、自定义 LocalCommand 和连接复用等场景保留系统 SSH 行为。手动连接不自动匹配收藏密码。已连接仅表示入口 SSH 建立，不表示已识别堡垒机后的最终资产或当前输入程序。

本轮未执行正式 DMG 打包、安装或提交 Git；正式打包要求构建输入先提交，普通修改无需递增 VERSION。
