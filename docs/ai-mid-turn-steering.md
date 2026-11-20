# 终端 AI：运行中追加想法

生成或执行工具期间，输入框可以继续提交文字。生成中发送按钮的辅助功能名称为“追加”，旁边保留独立的“停止”按钮。Enter 提交，Shift+Enter 换行，中文输入法确认候选词不会发送。

## 行为

- 追加作为独立用户消息显示，并区分等待处理、正在发送、已发送、发送未确认及已取消。“已发送”表示请求已被接受，不表示任务已完成。
- 普通 HTTP 助手会取消当前模型生成，保留已输出文字，并携带本轮原始问题、已完成工具及补充继续请求。前一段标明已转入补充后的回答；空白占位不留在历史中。
- 当前 SSH 命令继续执行至返回，不因追加而取消。其余尚未开始的旧命令取消，回传明确的未执行结果，再按新要求规划。追加不会改变本轮绑定的 SSH 会话、连接代次、目录或权限。
- 连续追加按提交顺序处理；尚未送入模型的多条补充会在同一处理节点提交。完整工具调用和对应结果保持配对，Gemini thought signature、Anthropic 签名及 Responses 加密推理载荷完整保留。
- 原任务的时间、调用次数上限不会因追加而重置。同一轮已请求的相同修改命令不会因续答再次执行；比较以实际命令内容为准。
- 首版在运行中接收文字。携带新附件或新终端文本附件的草稿会明确提示并保留，等待本轮结束后发送；已有附件仍在上下文中。
- 停止会取消模型、当前工具及尚未处理的补充。崩溃恢复后，未确认发送的补充显示为发送未确认，可复制重发，不自动继续。原有历史无需迁移，新增状态字段可以缺省。

## 原生追加与兼容续答

**Codex Agent** 沿用官方 app-server stdio 客户端，保存活动运行实例，通过 `turn/steer` 提交 `threadId`、`expectedTurnId` 和新输入。当前工具返回后才提交追加；排队的旧工具收到未执行回执。运行时明确不支持该方法或活动轮次已结束时，从 Docklark 已有记录继续；保留本轮调用计数及修改去重。仍只以 `turn/completed` 的实际状态判定任务结束。

**OpenAI 官方 Responses** 在 HTTPS `api.openai.com/v1/responses`、标准 Bearer、流式 GPT-6 配置下使用 WebSocket。普通网关、自定义端点、其他模型及关闭流式的配置使用 HTTP 兼容续答。

- `response.create` 使用既有指令、工具、输出限制和 `store=false`；连接使用临时 URLSession，不存 Cookie、磁盘缓存或原始协议日志，不跟随携带凭据的重定向。
- 等待 `response.created` 后发送 `response.steer`。收到 `response.steer.accepted` 只更新交付状态，继续等待后续响应。
- `response.incomplete(reason=steered)` 不是任务失败。跟踪自动后续响应，不额外发送重复的 `response.create` 或已接受的补充。
- 如果需要客户端工具结果，回传全部真实或取消回执，并使用原响应 ID 继续；显式续答仍携带完整工具及指令配置。
- 初次 WebSocket 建连失败可改用 HTTP。工具结果返回后，如果服务端在创建新响应前明确报告 `previous_response_not_found` 或 `websocket_connection_limit_reached`，Docklark 会通过同一供应商的 HTTP Responses 接口发送原问题、已完成的工具调用及对应回执，继续回答。每份回执只提交一次到恢复请求。运行中补充的交付结果不确定时，保留内容并停止。明确的 `steering_not_supported` 仍可采用兼容续答。
- 内置助手会告诉模型本轮还可调用几次工具。超额批次中的所有工具均未执行，模型有一次机会根据已有结果缩小计划。运行日志中的 `ai / response_failed` 记录出错阶段、已使用的调用次数、已知错误码和恢复方式。

**其他内置供应商** 继续使用现有五种 HTTP 协议。运行中补充由客户端取消生成并续答，不要求更换模型。兼容续答产生新模型请求，等待时间和 Token 用量取决于供应商；连接取消不保证供应商立即停止计费。

运行时密码、SSH 私钥及 AI 凭据仍从本地主密码加密库读取。追加消息在持久化前应用既有脱敏规则；明文对话和协议载荷不写入外部运行时的历史文件。

## 验证与待验收项

自动化覆盖五种 HTTP 协议的连续追加、旧响应隔离、部分输出保留、脱敏、等待当前命令、取消旧批次、工具结果顺序、修改去重、停止及历史恢复；覆盖 Codex stdio 的原生追加和旧运行时兼容续答；覆盖 WebSocket 的确认、自动后续响应、工具结果边界、明确拒绝与断线分流。界面测试检查追加/停止同时可见、可点击及草稿清空。

2026-11-15 本机验证：环境检查通过；`xcrun swift test --arch arm64` 共 1357 项，21 项跳过，0 失败。最后调整后的 AI/Codex 相关回归共 171 项，8 项跳过，0 失败。跳过项包含须显式启用的真实服务验收，不能算作通过。另从本机 `codex-cli 0.169.0-alpha.11.1` 导出的 Schema 核对了 `turn/steer` 必填字段；这不代表真实模型调用通过。

本机界面截图输出至 `build/acceptance/ai-mid-turn-steering-20261115/`，均使用模拟供应商和测试数据。该证据不代表真实模型、真实 SSH 或安装版验收。

外部验收仍需分别执行：

1. Gemini：输出中追加“只分析某挂载点，以表格回答”，检查已有查询结果被保留且回答遵循补充。
2. SSH：第一条命令执行时追加，核对当前命令实际结束，其余旧命令未执行，再按新要求继续。
3. OpenAI 官方 GPT-6 Responses：验证当前账户、网络和模型对 WebSocket 原生追加的实际支持，补充只提交一次。
4. Codex：使用实际安装的运行时验证追加，并核对主机工具回执、审批和停止行为。

官方参考：[Codex turn/steer](https://learn.chatgpt.com/docs/app-server#steer-an-active-turn)、[Responses Mid-turn steering](https://developers.openai.com/api/docs/guides/steering)、[Responses WebSocket mode](https://developers.openai.com/api/docs/guides/websocket-mode)。
