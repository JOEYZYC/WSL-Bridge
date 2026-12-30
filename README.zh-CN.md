# WSL Bridge

[English](README.md) · 简体中文

从 Windows 上的 OpenCode 向 WSL 中已有的 OpenCode 服务派发任务。**wsl-dialog** 插件为 `subagent` 工具增加 `wsl-remote` 入口。可选的 **wsl-sidebar** 插件独立检查默认端点，不派发任务，也不监控各个项目。

## 部署插件

下文的源码路径和命令均以仓库根目录为基准。表格最后一列的安装路径以 Windows 端 OpenCode 实际加载的配置目录为基准。

| 插件 ID | Git 跟踪的源文件 | 安装目录 |
| --- | --- | --- |
| `workstation.wsl-dialog` | [index.ts](index.ts)、[connection/](connection/)、[plugin/](plugin/) | `plugins/wsl-dialog/` |
| `workstation.wsl-sidebar` | [wsl-sidebar/](wsl-sidebar/) 下的内容 | `plugins/wsl-sidebar/` |

1. Windows 端 OpenCode 宿主需提供 `@opencode/plugin`。侧栏 TUI 还需 `@opentui/solid` 和 `solid-js`。不要在本地注册名为 `wsl-remote` 的 Agent。
2. 启动目标 WSL 发行版及其中的 OpenCode 服务。确认 Windows 回环端口由预期的 WSL relay 监听，并已为该发行版和端口登记匹配的 Windows 凭据。relay 可执行文件检查和 `Enroll` 接口见 [ConnectionHost.cs](connection/ConnectionHost.cs)。插件不会代为搭建后端。不要把凭据写入项目登记文件或仓库。
3. 安装 PowerShell 7.5 或更高版本。在 [spawn.mjs](plugin/spawn.mjs) 和 [worker.mjs](wsl-sidebar/sidebar/worker.mjs) 的本地副本中，将固定的可执行文件路径改为本机可信的 `pwsh.exe` 路径。两个启动器都不会搜索 `PATH`。离线验证前，还需同步修改 [verify.ps1](tests/verify.ps1) 中的预期路径。
4. 只复制表中列出的受跟踪插件文件，保留目录结构。两个插件各有一份 `connection/ConnectionHost.cs`，都定义了 `WslOpenCodeConnection.Host`，但只有侧栏副本提供监听器标识核验接口，不要混用。升级时保留已部署的项目登记文件。代码更新后重新加载插件。Git 提交不会自动更新部署副本。

<a id="project-mode"></a>

## 登记项目

以**已部署的 wsl-dialog 目录**为基准，编辑 `plugin/projects.json`。仓库中的[模板](plugin/projects.json) 保持为 `[]`。每次项目调用都会重新读取登记文件，无需重载插件。

每行格式为 `[ID, 发行版, relay 端口, WSL 工作目录]`。以下是模板，不能直接使用：

```json
[
  ["demo", "<WSL_DISTRO>", 18080, "<ABSOLUTE_WSL_DIRECTORY>"]
]
```

将 `<WSL_DISTRO>` 换成准确的发行版名称，`18080` 换成该发行版实际配置的 relay 端口。在目标 WSL 目录中运行 `pwd -P`，用输出完整替换 `<ABSOLUTE_WSL_DIRECTORY>`。这里必须填写**已存在的 Linux 绝对路径**，不能填相对路径或 Windows 路径。桥接不会创建目录。不要使用文件系统根目录、末尾斜杠、空路径段、`.` 或 `..`。

ID 必须唯一并符合 `^[a-z][a-z0-9-]{0,31}$`。登记文件使用 UTF-8 编码，最多 32 条，大小不超过 16 KiB。发行版与端口一一对应，多个项目可共用同一对发行版和端口。[projects.mjs](plugin/projects.mjs) 中的内置发行版和端口必须成对使用，[projects.ps1](plugin/projects.ps1) 会再次核对映射关系。

## 派发任务

在 Windows 端原始 `orchestrator` 会话中调用 `subagent`，传入已登记的 ID，不传路径：

```json
{
  "agent": "wsl-remote",
  "description": "Check demo directory",
  "prompt": "Run pwd -P and report the output.",
  "project": "demo"
}
```

桥接检查调用方和原生 `subagent` 权限，再用独立的 PowerShell 进程运行 [dispatch.ps1](plugin/dispatch.ps1)。创建会话时和发送任务前各核对一次目录。项目未登记或工具输入结构不受支持时，调用不会退回纯文字模式。

如需**纯文字模式**，新调用时省略 `project`。桥接使用内置目标，拒绝所有远端工具调用。此时请直接提问，不要要求执行命令。

`Submitted` 只表示已受理。保存 `remoteSessionID` 后即可继续其他工作。桥接会将等待用户输入、任务完成或停止跟踪的通知排队发回原父会话。`Succeeded` 才会返回结果正文。

## 回查结果或核实未确认的派发

**派发结果不确定时，不要重发任务。** `DispatchUnconfirmed`、异常响应帧或管道中断都可能导致无法确认远端是否已受理。若有回执或可核查的未确认记录，请在原父会话中回查。将 `<remoteSessionID>` 换成返回的完整 ID，保留 `ses_` 前缀。不要传 `project`，也不要附上原任务。

```json
{
  "agent": "wsl-remote",
  "description": "Read demo result",
  "prompt": "read-result",
  "sessionID": "<remoteSessionID>"
}
```

`read-result` 仍需通过权限检查，只向远端发 GET 请求，不能回复、审批或创建会话。派发未确认时，插件在内存中保留原始调用证明、标题、完整任务文字和目标信息。核查时会比对目标、版本、会话档案，以及首条用户消息的 ID 和完整文字（含项目提示前缀）。只有同名会话或待审批状态不足以确认受理。证据不足时，可在原期限内稍后再查。核实后，未结束的任务可在容量允许时恢复跟踪；已读到终态则直接返回，不再重复安排跟踪。

确认受理后，自动跟踪最多持续 **30 分钟**。回执在**派发预留满 24 小时或插件重载时**失效，以先到者为准。核查不会延长期限。回执过期后，即使回查已在进行，也不能返回结果正文。原始记录丢失后，无法仅凭 ID 恢复。回执失效或跟踪结束都不会取消远端任务。

## 权限与限制

项目任务沿用后端进程的 Linux 用户和 OpenCode 原生权限。工作目录和提示词不能隔离文件访问，后端可写的 Windows 挂载仍然可写。请明确允许导出的目标目录、文件和覆盖规则。项目提示前缀要求只导出指定文件，不删除 Windows 文件，烧录和硬件测试留在 Windows 端进行。

描述经规范化后最多为 160 个 UTF-8 字节。任务文字连同项目提示前缀不得超过 4 KiB。返回正文最多 16 KiB、1,000 行。

## 排查问题

| 状态 | 检查方法 |
| --- | --- |
| `ProjectUnavailable` | 检查工具输入结构、登记格式和 ID。使用已有回执时，恢复原发行版、端口和目录绑定。 |
| `ProjectOffline` | 检查发行版、relay 和 OpenCode 服务。自动回查会在有限时间内重试。 |
| `ProjectCredentialUnavailable` | 检查 Windows 凭据是否已登记、有效且可读。 |
| `ProjectUnauthorized` / `ProjectForbidden` | HTTP 401 时核对认证设置，HTTP 403 时检查访问策略。 |
| `VersionMismatch` / `ProfileMismatch` | 检查服务版本，或核对原会话及工作目录。 |

注意区分发送前明确拒绝与受理后回查受阻。任务已受理时，回查失败只说明结果未知。凭据、权限或会话档案错误可能导致自动跟踪停止。修复后可在回执有效期内用 `read-result` 手动回查。

侧栏只检查默认端点。用户启用检查后，同一安装在同一服务进程内每 60 秒最多发起一次服务检查。命中缓存时按剩余等待时间调度；缺少 `retryAfterMs` 时等待一分钟。检查结果有效期为 120 秒。relay 代际变化后需重新启用检查。

`ready` 表示 `/api/info` 接口返回的版本符合稳定版 `2.x.y` 规则，可带合法的 SemVer `+build` 元数据。不接受预发布版、前后空白或其他大版本。这项检查不能验证工具钩子、项目路由、权限或新版本的端到端兼容性。参见官方[服务端插件文档](https://opencode.ai/v2/docs/build/plugins/server)和 [API 参考](https://opencode.ai/docs/build/api)。

## 离线验证

在 Windows 上启用 Node.js 24 并适配启动器路径后，从仓库根目录运行：

```powershell
pwsh -NoProfile -NonInteractive -File ./tests/verify.ps1
```

脚本核对两个启动器的路径和 PowerShell 版本，检查 MJS、可擦除类型的 TypeScript 和 PowerShell 语法，分别编译两份 C# 宿主并检查接口。Node.js 和 PowerShell 测试使用模拟传输和临时文件，不启动 WSL、不读取凭据、不连接服务。通过验证不代表已检查 TypeScript 类型、TSX、插件加载或真实链路。
