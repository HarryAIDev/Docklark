# Docklark AI 助手

## 使用

1. 点击顶部工具栏的星光图标「AI 助手」。该入口在简洁和完整工具栏中都可用。
2. 在 AI 面板点「设置」，填写名称、协议、API 根地址、模型 ID 和 API Key。模型可以手动输入，也可以点「获取模型列表」。
3. 点「测试连接」验证所选模型，随后保存。测试只发送简短测试问题，不附带终端内容；测试本身可能产生供应商用量。
4. 在侧栏描述需求。默认附带已知会话信息；终端选区和最近输出必须主动添加。右键选中文字也可选择「添加到 AI 助手」。
5. 点击「预览」查看按当前配置准备的系统提示词、问题、上下文及预算范围内的聊天历史。认证密钥不在预览中。
6. AI 回复中的完整 Shell 代码块可以复制、填入底部命令框，或保存为快捷命令。填入后需要通过原有「发送」按钮／回车手动执行。

AI 和资源监控是两个独立右侧面板，可同时展开、分别调整宽度。窗口空间不足时，AI 使用独立窗口；空间恢复后重新停靠，对话不中断。隐藏面板不会取消请求，「停止」或关闭工作区会取消请求。AI 输入框中 Enter 提问、Shift+Enter 换行；中文输入法的确认回车不会发送问题。空 AI 输入框中的 Ctrl+C 不会转发到 SSH。

## 协议与端点

| 协议 | 默认 API 根地址 | 生成接口 | 默认认证 |
| --- | --- | --- | --- |
| OpenAI Chat Completions | `https://api.openai.com/v1` | `/chat/completions` | Bearer |
| OpenAI Responses | `https://api.openai.com/v1` | `/responses` | Bearer |
| Anthropic Messages | `https://api.anthropic.com/v1` | `/messages` | `x-api-key` |
| Gemini | `https://generativelanguage.googleapis.com/v1beta` | `/models/{model}:streamGenerateContent?alt=sse` | `x-goog-api-key` |
| Ollama | `http://localhost:11434/api` | `/chat` | 无需认证 |

每套配置独立保存协议、模型及凭据引用。复制配置可以为同一供应商保存多个模型。设置页支持完整端点覆盖、自定义认证头、额外请求头 JSON、系统提示词、最大输出量、输入预算、超时和可选温度；额外请求头整体保存在钥匙串。

Chat Completions 对官方 `api.openai.com` 端点自动使用 `max_completion_tokens`，也兼容旧配置中保存的 `max_tokens` 选择；兼容网关仍使用其配置的字段，可手动切换。新 OpenAI 模型也可选 Responses。模型是否支持温度等参数由该模型／网关决定，默认不发送温度。Ollama 云端或带认证的代理可显式选择 Bearer。不会自动换供应商、切换协议或重试计费请求。

获取列表使用 `/models`（Ollama 为 `/tags`）；完整端点覆盖只影响生成请求。网关不提供模型列表时直接填写模型 ID。模型列表不作为白名单，不限制用户使用未列出的模型。

请求使用 macOS 系统代理、系统 TLS 校验、独立的无缓存 HTTP 会话。回环 HTTP 可直接使用；其他 HTTP 地址需要显式开启「允许 HTTP」。请求不跟随 HTTP 重定向，避免把密钥、认证头和上下文转发到另一地址。

## 会话、上下文和命令边界

- 对话跟随终端标签及连接代次。后台回复只更新发起请求的对话，切换标签不会改投消息。
- 默认上下文只包含已经存在的连接入口和目录提示，不执行环境探测。远端上报的目录是不可信提示；堡垒机、二次 SSH、容器、sudo 环境不能用连接入口信息代替。
- 最近输出通过终端锁保护的有界快照读取，最多 200 行／32 KiB，不遍历整个滚动缓冲区。附件可预览、移除；常见凭据模式和当前供应商已知凭据会脱敏。脱敏不是任意敏感信息识别器，用户仍可检查预览。
- 输入预算以 UTF-8 字节数加消息开销作保守 Token 估计；过长时从旧轮次开始省略，当前问题不会静默丢弃。完整历史仍保存在本机。
- 原生流式解析覆盖 SSE 和 NDJSON，支持跨网络分片的 UTF-8。错误、取消、截断、缺少结束事件或工具调用不会生成可填入的命令卡片。
- AI 只能调用专用 `stageAICommand` 草稿入口。它校验窗口、会话、连接代次和可用状态，固定单个接收会话，不继承广播，不展开快捷命令模板，不调用 PTY 写入。
- 替换已有草稿需要确认，并在确认后重新校验目标。历史命令与当前目标不一致时，需明确重新绑定。实际发送继续使用现有命令验证与历史／「不记录」设置。
- 首版没有自动执行、工具调用、MCP、ACP、多主机 Agent 或图片附件。

## 存储与维护

数据位于标准 Docklark 应用支持目录的 `AI/` 子目录：

- `providers.json`：版本化的非敏感配置，只保存凭据 UUID 引用。
- `History/{conversation-id}.chat`：AES-GCM 加密的聊天记录，以对话 ID 作为附加认证数据。密钥仅保存在本机钥匙串，不生成明文历史缓存。
- 钥匙串服务 `com.docklark.ai-secrets`：AI Key、自定义请求头和历史加密密钥。与 SSH 密码服务、SSH 导出和旧数据迁移分开，不启用钥匙串同步。

配置和历史原子写入。配置损坏时不覆盖原文件；历史认证失败时保留原文件。保存与删除按对话串行处理，取消请求或删除记录后旧请求不能恢复已删除内容。退出应用会取消生成并等待历史写入完成，包括已经关闭的工作区；配置凭据正在保存时沿用现有等待保存提示。钥匙串不可用时报告错误，不降级成明文存储。

聊天历史按保存连接 ID 和实际连接入口区分，支持打开、重命名、删除。历史列表扫描最近 500 个记录并筛选当前连接；旧文件不会自动删除。无 Docklark 云端中转或聊天同步。模型服务商对已收到的数据采用其自身政策。

## 验证

自动化测试：`AIProtocolTests`、`AITransportTests`、`AIAssistantTests`，以及原有工具栏、布局、命令输入和终端生命周期回归。

```sh
xcrun swift build --arch arm64 --product Docklark
xcrun swift test --arch arm64
DOCKLARK_UI_LANGUAGE=zh-Hans DOCKLARK_UI_EVIDENCE=/tmp/docklark-ai-ui-evidence \
  xcrun swift test --arch arm64 --filter AIAssistantTests
```

测试使用模拟 HTTP 响应、独立内存凭据库和临时数据目录；PTY 验证使用独立本地 Shell。界面截图使用离线样例，不代表真实模型回答或生产 SSH 验收。

发布前人工验收：

- [ ] 五类协议分别使用真实账号／本地服务完成多轮对话、停止及重试。
- [ ] 至少一个 OpenAI 兼容网关验证端点、Token 字段、额外请求头及系统代理。
- [ ] 普通 SSH、堡垒机及二次 SSH 环境确认上下文提示与命令目标。
- [ ] 使用真实登录钥匙串检查锁定／解锁和应用签名变化后的访问行为。
- [ ] 安装包中检查中文输入、分屏、两种主题、窄窗口浮窗与历史恢复。

正式 DMG 使用 `bash scripts/build-and-run.sh --build-only`；按仓库规则，构建输入须先提交，不能绕过版本脚本的工作区检查。

## 2026-11-06 首次实现验证（0.2.104，离线验收）

- 新增 AI 专项 26 项全部通过，覆盖五协议、URLSession 流式传输与取消、脱敏与预览、加密历史及退出等待、命令目标与 PTY 写入隔离、中文输入、历史分页和面板布局。
- 最终打包快照全量 XCTest：DocklarkTests 580 项（2 项跳过），SessionCoreTests 570 项（8 项跳过），合计 1,150 项、0 失败。跳过项为原有 Linux `/proc` 或需显式开启的真实 SSH、吞吐、系统钥匙串、原生面板验收，不包含新增 AI 专项。
- 开发构建、Release 编译、第三方声明、版本规则、构建清理保护和构建报告脚本检查通过；DMG 本地签名、Finder 布局、背景资源及 SHA-256 校验通过。
- 中文深／浅主题和模型配置截图、测试与打包日志、校验记录位于 `build/ai-assistant-evidence-20261106/`，截图使用离线样例。
- 打包使用保留完整 Git 历史的隔离副本 `.build/ai-package-validation-sl9gebcw`，验证提交 `2c19493959425d04e1ec28d5cd0c9b787b24db9a`；与主工作区的 714 个构建输入逐文件校验一致。主工作区保留未提交修改。隔离副本复用了提交号与清洁状态均已校验的锁定依赖缓存，未更改依赖版本。
- 安装包：`dist/ai-assistant-preview-2c194939/Docklark_0.2.104_2026.11.06_arm64.dmg`，使用本地 ad-hoc 签名，未做 Developer ID 公证。
- SHA-256：`8c485d0457da21a45f43437a14d3b49b49ed1ca6838a0c04db075f3fc35f9af6`。
- 真实供应商账号、兼容网关、生产 SSH／堡垒机和安装后钥匙串行为仍按上面的人工清单验收。本轮未使用真实 API Key 或生产 SSH 执行命令。

## 真实 OpenAI 验收入口

普通测试不会读取凭据或调用模型。明确需要实际调用时，在终端执行：

```sh
bash scripts/test-ai-live.sh
# 也可指定模型 ID：
bash scripts/test-ai-live.sh gpt-5-mini
```

仅在 `LIVE_AI_READY_FOR_SECRET_INPUT` 提示后输入 Key，输入无回显。Key 不作为脚本参数、环境变量或源码内容，只在内存和本次临时钥匙串条目中处理；脚本退出时清理该临时条目。

验收覆盖模型列表、Chat Completions 默认配置与多轮流式、Responses 流式与普通 JSON、设置页连接测试、实际 AI 面板提问、命令填入、显式发送白名单本地只读命令、加密历史和停止流式生成。只有严格匹配 `uname -s` 的测试命令会被发送到隔离的本地 Shell；不连接生产服务器。

报告及截图保存在 `build/ai-live-日期时间/`。HTTP 诊断只保留状态码、接口路径和格式受限的错误类型／参数名，不记录认证头和原始错误正文。

## 2026-11-06 OpenAI 真实验收与修复

使用用户授权提供的 Key，对官方 `https://api.openai.com/v1` 和 `gpt-5-mini` 执行真实验证。Key 通过关闭回显的标准输入接收，没有写入源码、命令行参数、环境变量或日志；临时钥匙串条目已由验收脚本删除并验证不存在。

真实请求发现并修复：

- Chat Completions 原默认 `max_tokens` 被模型以 `unsupported_parameter` 拒绝。官方端点现统一使用 `max_completion_tokens`，旧配置也直接生效；兼容网关保留其显式字段配置。
- Responses 普通 JSON 中的 `error: null` 原被误判为错误；现在只有非空错误对象才触发错误处理，并增加包含真实响应结构的回归样本。
- AI 首次从侧栏转为浮窗时，内容控制器会改写原窗口尺寸；现在保留浮窗尺寸，首次按 460×720 内容区域展示，后续保留用户调整。

最终使用 `bash scripts/test-ai-live.sh gpt-5-mini` 验收通过，覆盖：

| 项目 | 结果 |
| --- | --- |
| 真实模型列表 | HTTP 200，96 个模型 |
| Chat Completions 默认配置、中文流式、多轮追问 | 通过 |
| Responses 流式与普通 JSON | 均通过 |
| 真实钥匙串配置保存、读取 | 通过 |
| AppKit 设置页「测试连接」 | 通过 |
| AI 面板提问、生成 Shell 命令、填入底部命令框 | 通过；填入时没有发送 PTY 数据 |
| 显式发送白名单本地命令 | `uname -s` 返回 `Darwin` |
| 加密聊天历史恢复 | 通过 |
| 流式输出开始后点击「停止」 | 生成中止，状态为 interrupted |
| 临时测试凭据清理 | 通过 |

本轮 27 项 AI 离线回归通过。最终真实记录位于 `build/ai-live-20261106-213942/`；普通全量测试默认跳过两个显式开启的真实验收／凭据清理用例，避免自动读取凭据和产生 API 用量。此次实测结论限定于 OpenAI 两类协议及本地终端流程，其他供应商和生产 SSH／堡垒机仍需对应环境验收。

修正版交付：

- 版本 `0.2.105_2026.11.06`，安装包 `dist/ai-assistant-live-91c8f76f/Docklark_0.2.105_2026.11.06_arm64.dmg`。
- 最终全量 XCTest：DocklarkTests 582 项（4 项跳过），SessionCoreTests 571 项（8 项跳过），合计 1,153 项、0 失败。真实 OpenAI 验收脚本和临时凭据清理另行实际执行通过。
- Release 编译、本地签名、DMG Finder 布局、背景资源及 SHA-256 校验通过；未做 Developer ID 公证。
- 隔离验证提交 `91c8f76f0a82b8d92981ad68720d9e2ee4388ca4` 继承上一版验证快照；716 个构建输入与主工作区一致。主工作区没有自动提交。
- SHA-256：`e694d4f900ca2916e9c8b344a42afc3ceadc977187f75e6999a6d2037f62ba36`。
- 汇总、最终真实响应截图、回归与打包日志位于 `build/ai-live-acceptance-20261106/`，其中 `validation.json` 和 `final-live-results.json` 可用于核对。
