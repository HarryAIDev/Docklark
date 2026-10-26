# Docklark 数据迁移与名称统一

## 目录与启动流程

正式应用默认使用当前用户的 `~/Library/Application Support/Docklark/`，使用说明显示实际配置库 URL，而非某台开发机器的用户名。`DocklarkDataPaths` 为配置库和管理私钥库提供同一个目录入口。

正式启动在创建配置库和加载工作区之前取得 `.docklark-data.lock`，并在旧目录存在时同时持有旧 `application.lock`、`catalog.lock`。旧版与新版运行期间继续互斥；首次安装不会创建 `XShellMac/`。显式指定配置 URL 的测试和预览不会启动生产迁移。

迁移先在同一 Application Support 目录内创建私有暂存目录，将旧目录内普通文件和子目录完整复制（排除顶层运行锁），校验复制内容、配置、工作区及私钥元数据，然后通过不覆盖目标的原子目录重命名发布。完成标记为 `.docklark-data.json`；配置格式和所有连接、命令、工作区 UUID 不变。

只在 `catalog.json` 的连接和 `workbench.json` 的模板中更新旧管理 `Keys/` 下的私钥绝对路径，并确认新副本存在。JSON 其余字段及未知扩展字段保留；外部私钥路径、用户命令和说明不替换。迁移文件权限为 0600、目录为 0700；密码始终留在已有钥匙串中，不导出或搬迁密码。

存在未标记的新目录数据、损坏或不支持的配置、异常链接、权限错误或复制失败时，迁移中止并保留原数据，不启动空配置覆盖它。失败重试重新创建自己的暂存目录，不删除不属于当前尝试的目录；发布时如果目标被其他程序创建，不覆盖目标。

成功后新版始终使用 Docklark，旧目录的业务数据保留原样作迁移时备份，不建立符号链接，也不进行双向同步。请勿删除锁文件以绕过另一个运行实例。

## 回退

先退出所有 Docklark／旧版应用，另行备份两个目录和最新加密连接备份。旧版只认识 `XShellMac/`，直接启动旧版只能看到迁移时的数据。要带回迁移后的更改，需要人工整理恢复到旧目录，并恢复管理私钥的旧路径引用；不要直接覆盖旧目录，或把原样复制的新 JSON 当成已经完成回退。新旧目录冲突时同样先保存两份数据再处理，不由程序自动合并。

## 名称与保留清单

| 分类 | 当前约定 |
| --- | --- |
| Swift 包、应用／测试目标 | `Docklark`、`DocklarkTests`；源码位于 `Sources/Docklark/`、`Tests/DocklarkTests/` |
| 构建、预览、测试结果解析 | 使用新目标名；资源为 `Docklark_SessionCore.bundle`，打包依旧生成 `Docklark.app` |
| 应用身份 | 保留 `dev.harry.xshellmac.prototype`，避免创建第二套应用身份、偏好或权限 |
| 钥匙串 | 保留已有 `com.docklark.ssh-password-vault` 等服务和账户键 |
| 旧数据目录名 | 只出现在迁移入口、备份／回退说明及兼容测试 |
| 旧应用／资源包名 | 只用于识别并清理本仓库生成的旧构建副本，以及验证清理保护 |
| 截图环境变量 | 使用 `DOCKLARK_UI_EVIDENCE`、`DOCKLARK_COMMAND_TARGET_EVIDENCE`，测试辅助入口集中兼容旧 `XSHELL_*` 变量 |
| 本地传输暂存文件 | 新建文件使用 `.docklark-UUID.part`；不扫描或删除旧版残留文件 |
| SessionCore、CSafeFiles、C 接口 | 保持职责和现有名称；新增不覆盖式目录发布辅助函数 |
| Xshell 产品名、Git 仓库地址、历史记录 | 属于第三方产品说明或历史事实，保留原文；不改动第三方终端实现 |

当前构建命令为 `xcrun swift build --arch arm64 --product Docklark`；测试入口为 `xcrun swift test --arch arm64`。历史验收记录中的旧构建命令、模块名和路径表示当时状态，不作为当前命令使用。

## 右键操作

连接侧栏按保存连接／已打开会话分别提供连接管理和会话操作；目录提供展开、折叠和进入管理。右键只更新侧栏选中项，不会先连接或切换终端；实际操作绑定 UUID。会话移动窗口后按当前所属窗口执行，重连换代或移除后拒绝旧菜单中的失效操作。删除连接、断开和关闭仍使用原有确认。

文件面板的传输详情与独立文件窗口共用任务右键菜单。单选支持 Finder 定位实际结果、打开本地目录、复制路径及跳转原任务的远端目录；自动改名后使用最终文件名，不从显示文字还原路径。远端路径保留原始字节，经原 SFTP 浏览器导航，不发送 `cd` 等终端命令。连接失效后本地路径操作仍可用，远端导航和重试／取消禁用。

任务支持多选取消、重试、复制结果／错误和移除已结束记录。右键已选中的行保留多选；右键其他行改为选中该行；空白处清空选中且不给出上一项的操作。菜单捕获任务 ID，列表刷新或移除其他记录不改变其目标。移除记录不会删除任何本地或远端文件。

## 验证记录

2026-10-26 完成以下验证，均使用 `build/docklark-validation.noindex` 全新构建目录或隔离临时数据：

- arm64 Debug、Release 构建成功；生成的应用目标、测试目标和资源包均使用新名称。预览包只包含 `Docklark_SessionCore.bundle`，本地签名校验通过。
- 完整 XCTest 共 1,081 项：1,071 项通过、10 项按原有条件跳过、0 失败。SessionCore 535 项（8 项跳过），Docklark 546 项（2 项跳过）。之后的本地化键名整理另通过本地化布局专项。
- 新增迁移 9 项、隔离 SSH 私钥迁移 1 项、侧栏菜单 2 项、传输菜单 4 项。实际回环 SFTP 验证了下载同名改名、Finder 动作的最终 URL、原始内容保留、远端导航、嵌入／分离切换、结果文件消失及仅移除任务记录。
- 版本规则、构建结果解析、旧构建清理保护和第三方许可脚本通过；修改脚本语法、Git 差异及新目录新增行的空白检查通过。
- 使用独立 lrzsz 0.13.1 对端通过双向五文件批次、CRC16／CRC32 损坏恢复、8 MiB 延迟恢复及两端同名保护，文件 SHA-256 一致。原临时对端已被系统清理，本轮从[官方源码](https://www.ohse.de/uwe/releases/lrzsz-0.13.1.tar.gz)重新构建；下载包 SHA-256 与 [Homebrew 配方](https://github.com/Homebrew/homebrew-core/blob/HEAD/Formula/l/lrzsz.rb)一致（`112f91059fbd118e016d800c1a5c5a1702e965d8b9bfbda6015e44e20bfb93c9`），未全局安装。

界面验收独立记录：在离线预览中实际打开了保存连接、已打开会话和传输任务的右键菜单；定位会话切换到正确标签；Finder 实际选中了改名后的 `server-logs(1).tar.gz`。已查看中英文、深浅主题、嵌入及独立文件窗口，失效远端操作显示禁用。远端目录跳转的真实行为由上述隔离回环 SFTP 测试验证，离线预览不连接服务器。

截图位于 `build/preview.noindex/evidence/context-menus/`，包含 `connection-{zh,en}-{dark,light}.png`、`session-zh-dark.png`、`transfer-{zh,en}-dark.png` 及 `transfer-detached-{zh,en}-light.png`。可通过 `bash scripts/dev/preview-workspace.sh --operations` 构建并打开隔离预览复查。

日志：`build/docklark-full-tests.log`、`build/docklark-rename-debug.log`、`build/docklark-rename-release.log`、`build/docklark-localization-tests.log`、`build/docklark-zmodem-interop.log`。

没有搬动当前真实用户数据，也未替换安装版或制作正式发布 DMG；当前用户的旧目录仍存在，新 Docklark 数据目录尚未创建。真实用户数据将在新版本首次正式启动时迁移。实际安装升级、业务服务器与系统钥匙串授权仍需安装版验收；本机隔离验证不能替代这些环境。
