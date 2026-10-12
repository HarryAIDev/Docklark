# Docklark

面向 Apple Silicon Mac 的原生 SSH 运维工作台。开发者 **Harry**，站点 **docklark.com**。
仓库仍是 `13361663234/xshell_for_mac`；不是 NetSarang 官方产品。

## 更新、编译和拖拽安装

要求：macOS 27、arm64、完整 Xcode 27。先退出旧版 XShellMac / Docklark，保存本地改动，再在仓库目录执行：

```bash
git switch main &&
git pull --ff-only origin main &&
bash scripts/build-and-run.sh
```

脚本运行测试、编译 Release 应用、写入版本、生成图标、本地签名，随后生成并打开 **DMG 安装窗口**：左边 Docklark.app，右边 Applications 文件夹。把左边应用拖到右边即可安装；之后从“应用程序”打开，再推出磁盘映像。升级时先退出旧版，Finder 提示后再确认替换。

安装包位于：

```text
dist/Docklark_x.x.x_yyyy.mm.dd_arm64.dmg
dist/Docklark_x.x.x_yyyy.mm.dd_arm64.dmg.sha256
```

只构建、不打开窗口：`bash scripts/build-and-run.sh --build-only`。
直接运行构建出的应用调试：`bash scripts/build-and-run.sh --run-app`。
日志和构建信息：`build/build.log`、`build/package-info.txt`。

无需额外安装 Homebrew、Node.js、lrzsz 或 Python 包；制作 DMG 不控制 Finder、不弹出自动化授权，也不会自动覆盖 `/Applications`。首次构建需联网下载锁定的 Swift 依赖。

**当前是本机开发签名，不是 Developer ID 公证发布。** DMG 形式不等于 Gatekeeper 已信任；从官网对外分发前需另行接入 Developer ID 签名和 Apple 公证。不关闭系统安全功能。

## 版本规则

显示版本使用 **`x.x.x_yyyy.mm.dd`**。`VERSION` 保存基础版本，`VERSION_BASE` 保存起算提交；构建时按主线 first-parent 提交数增加第三位数字。普通代码修改不用手改版本。

- main 每增加一个主线提交，修订号加 1；文档提交和空提交也计数。合并提交按主线的一个新提交计数。
- 同一提交反复编译，版本保持不变；日期取提交时间的 **Asia/Shanghai（北京时间）日期**，不是编译当天。
- 不自动提交“改版本号”的额外 commit，避免循环触发。查询版本：`bash scripts/version.sh`。
- 系统的 `CFBundleShortVersionString` 保留纯数字三段；完整带日期版本显示在“关于”和 DMG 文件名中；独立构建号递增。
- 浅克隆先 `git fetch --unshallow`；存在未提交的源码、资源或构建脚本修改时停止正式打包，避免同版本对应不同源码。不擅自清理本地改动。

详细设计和验收见 [安装包与版本管理](docs/PACKAGING.md)。

## 已集成的工作流

| 功能 | 操作 |
| --- | --- |
| SSH / JumpServer | 统一连接表单填地址、端口和用户名，不再选择直连或堡垒机类型；密码/验证码仍在终端输入 |
| 连接管理 | 新建、编辑、复制、删除、分组、搜索、收藏、排序和本地保存 |
| 标签 / 窗口 | 同一连接可开多个标签；切换不重连；`⌘N` 新建独立窗口 |
| 上传 / 下载 | 拖拽或右键“上传文件到当前目录”在同一会话执行 `rz -E`；远端 `sz` 选择本地保存目录 |
| 复制 / 粘贴 | 鼠标完成选择自动复制；中键单击粘贴一次，不额外加回车；多行粘贴先确认 |
| 右键菜单 | 重新连接、断开、复制、粘贴、全选、取消选择、查找、上传文件 |
| 查找 | `⌘F` / `Ctrl+Shift+F`；上下、大小写、正则、循环、输入时查找、关闭清除高亮；当前或本窗口全部标签 |
| 快捷命令 | 底部按钮栏、分组、排序和保存；预览/发送不回车/发送并执行；危险标记后二次确认 |
| 主题 / 关于 | “外观 → 主题”默认跟随系统，也可浅色/深色；“关于 Docklark”显示版本、Harry 和站点；使用官网原始矢量图标及明暗配色 |

上传前先进入目标主机 Shell 并 `cd` 到可写目录。这里的“当前目录”是该 SSH 会话的远端目录，不是本机目录；客户端不自动判断堡垒机后最终主机，也不额外直连资产。快捷命令使用前需人工勾选“已进入 Shell”，登录提示、菜单、编辑器中不要启用。

`sz` 已完整保存、校验通过并交换有效 ZFIN 后，缺少 OO 或出现重复 ZFIN/紧接提示符不再导致断开；收尾最多短暂等待后恢复输入，不自动发送回车。CRC/长度错误、未完成传输、主动取消等仍按失败处理并断开当前标签，其他会话不受影响。

图标已与官网源码对齐：默认浅色界面使用深绿底 / 浅绿标记，深色界面使用浅底 / 深绿标记。运行时 Dock 和关于页随应用外观同步；应用包额外携带原生 `.icon` 编译资源，支持 macOS 的默认/深色/单色图标样式。Finder 与未运行应用的外观仍受系统图标样式及缓存控制，不通过修改签名包或强制刷新 Finder 来实现。

`bash scripts/build-dmg.sh` 是同一构建流程的兼容入口，不再按随机临时目录名称寻找旧应用。

## 兼容、安全与边界

旧配置继续使用 `~/Library/Application Support/XShellMac/catalog.json` 和原 Bundle ID；改名不要求搬迁收藏/快捷命令。密码、私钥内容和验证码不保存在配置里，不要将秘密写进快捷命令。旧类型字段仅为兼容保留。多个应用副本争用配置锁时请退出旧副本再打开。

单文件≤512 MiB，每批≤256个普通文件/2 GiB；同名文件自动改名，不覆盖、不自动打开。暂不支持目录拖拽、符号链接文件、断点续传、SFTP 浏览器或云同步。堡垒机策略可能更严格。

继续以 `-F /dev/null` 隔离 SSH config，不支持依赖 Host 别名/ProxyCommand/ProxyJump 的自定义配置；保留入口主机密钥检查。终端查找仅覆盖已保留输出，每标签最多导航1000个匹配。

自动化测试与真实服务器验收是两回事。历史 0.1.0 报告在 `docs/TEST_REPORT.md`；本轮修复范围见 `docs/DOCKLARK_020.md`。请在本机统一验证下载后继续输入、真实鼠标交互、主题切换和拖拽安装。

**源码只通过本仓库 main 交付，由用户自行拉取，不发送源码压缩包。**
