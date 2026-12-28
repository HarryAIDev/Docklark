# 对话表格、供应商与 Codex Agent

## 对话表格

Markdown 表格使用原生表格卡片：表头、轻量网格线、自动换行，以及右上角的复制、导出、放大按钮。列数严格来自 Markdown 表头，不添加空白列；列宽随对话面板变化，较多列可以横向滚动。

表格不限制为 100 行或 260 点高。所有已生成行直接融入回答，纵向滚动统一交给外层对话。单元格按最长内容确定行高，不以省略号丢掉内容。放大后打开独立窗口，可调整大小或使用 macOS 全屏。

复制支持 Markdown、CSV、电子表格 TSV；导出支持 `.csv`、`.md`，均包含完整表格。CSV/TSV 保留既有公式前缀保护，Markdown 处理管道符、反斜杠与多行单元格。

## 供应商页面

设置按“供应商与模型”“Agent”分组。左侧选择已保存连接，右侧分为连接、模型及可折叠高级选项。添加供应商菜单、连接列表、聊天模型菜单使用真实品牌图标；深浅主题分别适配。

预设覆盖 OpenAI、Anthropic、Google Gemini、Ollama、OpenRouter、通义千问、DeepSeek、Kimi、智谱、豆包、Xiaomi MiMo 及自定义服务。预设为标准 API 服务，Coding/Token Plan 等专用地址可在高级选项修改。账户权限与特定模型能力须通过真实请求确认，不把目录读取当作推理权限验证。

品牌图标来自固定版本 LobeHub Icons，MIT 许可与来源随应用分发。没有复制 Netcatty 的实现代码。

当前品牌资源均为单色图形，统一使用模板图像，按实际承载菜单/控件的主题、选中及灰显状态着色；不在创建菜单时固化深浅位图。品牌卡片使用动态标签色，因此窗口覆盖主题及反复切换时同样保持可见。回归覆盖全部供应商、Codex 和自定义回退图标，复用同一图标对象切换明暗及高对比度主题，并检查原生控件的实际像素对比度。

## Codex 接入

使用官方 `codex app-server --listen stdio://` 协议的独立 Swift 客户端，不需要 Node.js 或 TypeScript SDK。自动发现常用安装位置及 ChatGPT/Codex 应用内的运行时；也可手动选择可执行文件。

- 默认可复用已保存在 Docklark 钥匙串中的标准 Bearer / Responses 连接，无需重复填写 Key。自定义认证头或端点覆盖继续使用内置助手。
- 可从 Agent 页发起官方 ChatGPT 登录。Codex 使用应用独立账户目录与系统钥匙串，不读取或修改其他 Codex 应用的登录配置。
- API Key 通过子进程 stdin RPC 传递，认证只留在进程内存；ChatGPT 认证强制使用系统钥匙串。启动后先检查实际生效的凭据存储策略，拒绝明文文件或自动回退策略。
- 不向子进程传递 API Key、SSH 密码或带密码的代理 URL；不记录原始 RPC、stderr 或登录 URL。
- 会话与原有本地加密聊天记录兼容。每轮 Codex 使用临时线程，并从 Docklark 的已完成记录恢复可读上下文；不将明文对话保存成 Codex 历史。
- 通过动态工具回调复用受限 SSH 工具、当前目录定位、连接代次绑定与[命令审批](ai-terminal-agent-refresh.md#命令审批)。选择「完全信任」只影响当前 SSH 目标的命令审批。本机 Shell、外部插件和子 Agent 仍禁用。Codex 的内置通信宿主保留，用于把工具请求转交给 Docklark。
- 动态工具串行执行，保持可见终端单一执行者。拒绝未公布的工具及本机权限请求。停止会中断当前轮并取消当前 SSH 操作，不重放修改。
- 只以 `turn/completed` 的实际 `completed` 状态判定运行时完成；可重试通知不算失败或成功，进程退出也不算完成。stdout 按顺序处理，结束事件早于客户端挂起时也保留真实结果。

内置助手继续支持原有五种 AI 协议。Codex 当前使用 Responses 服务或其自身的 ChatGPT 认证，不表示其他供应商均可用 Codex。

## 验证

自动化覆盖精确列数、140 行完整展示、长文本换行、纵向滚动转交、Markdown 完整导出、深浅主题与 Agent 设置、RPC 事件顺序、失败/取消、串行工具、禁止未公布工具及凭据策略。

真实 Codex 测试需显式设置 `DOCKLARK_LIVE_CODEX=1`，只从钥匙串读取已有 Key。普通测试不会读取凭据或请求真实模型。该测试区分“真实模型与宿主工具回调 + 固定测试数据”与安装版的真实 SSH 验收。

安装版验收另存于本机 `build/acceptance/`，包括真实 SSH 命令、表格滚动、CSV/Markdown 文件内容、放大视图、供应商品牌菜单与 Codex 设置/对话。ChatGPT 账户登录必须由用户完成，未完成的账户登录不算真实认证通过。

参考：[Codex app-server](https://developers.openai.com/codex/app-server/)、[凭据存储配置](https://developers.openai.com/codex/config-reference/)、[Netcatty](https://netcatty.app/)、[LobeHub Icons](https://github.com/lobehub/lobe-icons)。
