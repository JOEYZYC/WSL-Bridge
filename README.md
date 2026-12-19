# WSL Bridge

让 Windows 上的 OpenCode 把任务派给 WSL 里已有的 OpenCode。本仓库是这套插件的源码，包含两个独立插件：

| 插件 | 源码 | 部署位置 |
| --- | --- | --- |
| wsl-dialog（ID `workstation.wsl-dialog`） | 根目录 `index.ts`、`connection/`、`plugin/` | `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-dialog/` |
| wsl-sidebar（ID `workstation.wsl-sidebar`） | `wsl-sidebar/` | `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-sidebar/` |

wsl-dialog 在 `subagent` 工具里提供 `wsl-remote` 入口，orchestrator 在 Windows 会话中调用它，任务经本机 WSL relay 送到 WSL OpenCode 执行。wsl-sidebar 是独立的状态栏，在侧栏显示 WSL 后端是否可达。OpenCode 只从部署目录加载插件，不加载此仓库；提交不会自动更新部署。

## 使用方式

<a id="project-mode"></a>

### 登记项目

项目登记在生产插件的 `plugin/projects.json`（即 `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-dialog/plugin/projects.json`），格式为 `[ID, 发行版, 端口, WSL 工作目录]`：

```json
[
  ["bridge-test", "Ubuntu-24_04", 17861, "/mnt/g/WSL-Bridge-Test"],
  ["second-demo", "Ubuntu-24_04", 17861, "/root/work/second-demo"]
]
```

一个发行版对应一个端口，同一端口可以登记多个工作目录。`second-demo` 一行只是格式示例，实际部署目前只有 `bridge-test`。仓库里的 [`plugin/projects.json`](plugin/projects.json) 固定为 `[]`，只是模板，不要把本机目录提交进来。

登记前先确认目录已在 WSL 中存在——桥接不建目录。每次调用时重新读取该文件，改完立即生效，无需重启 OpenCode。`project` 参数是登记 ID，不是任意 workdir。

### 派发任务

在 orchestrator 会话里用 `subagent` 工具调用 `wsl-remote`，传入 `project`：

```json
{
  "agent": "wsl-remote",
  "description": "bridge-test pwd check",
  "prompt": "运行 pwd -P 并报告输出。",
  "project": "bridge-test"
}
```

`Submitted` 只表示任务已被受理，不代表完成；`Succeeded` 才是完成。任务在远端异步执行，桥接会监视进度，把等待权限、完成或跟踪过期等通知排队发回原父会话。提交后继续做别的事即可，不要重发结果不确定的任务。

### 回查结果

用 `read-result` 回查：把回执里完整的 `remoteSessionID` 原样填入 `sessionID`（该 ID 本身已带 `ses_` 前缀），无需再传 `project`——回执已绑定原发行版、端口和目录：

```json
{
  "agent": "wsl-remote",
  "description": "read bridge-test result",
  "prompt": "read-result",
  "sessionID": "<remoteSessionID>"
}
```

回查只允许原父会话、只读。确认受理后自动跟踪最多 **30 分钟**。手动 `read-result` 仍可用，直到插件重载或派发预留满 **24 小时**，以先到者为准。跟踪停止、回执失效都不会取消远端任务。

### 派发未确认时

**`DispatchUnconfirmed` 不表示发送失败，不要重发。** 原父会话可用上面的 `read-result` 示例核查：填写返回的 `remoteSessionID`，不传 `project`，也不要再附原任务。新派发的未确认记录仅在插件内存中保留原始调用证明、标题、完整任务文字及目标绑定，期限与回执相同。旧版没有保存这些内容的记录、已过期或重载前的记录，不能凭 ID 恢复。

核查仍需通过原权限检查，只向远端发 GET，不创建会话、不投递任务、不批准权限。桥接核对原目标、版本、会话档案和首条用户消息的 ID 与完整文字（含项目提示前缀）。仅有同名会话、待审批状态或空记录都不够。未找到、尚未写入消息、改绑、超时或证据不符时仍为 `DispatchUnconfirmed`，可在原期限内稍后再查。核实后，未结束的任务按正常容量恢复跟踪；已读到终态则直接返回，不再安排重复通知。核查不会延长 24 小时期限。

### 权限边界

项目任务沿用后端进程的 Linux 用户（当前为 root）和 OpenCode 原有的工具权限。工作目录和提示词都不是文件权限边界：后端可写的 Windows 挂载仍然可写。需要在 Windows 侧产出文件时，在任务里写明允许的输出目录和覆盖规则，例如「在 WSL 编译，只把生成的 `zephyr.hex` 导出到 `/mnt/g/Builds/demo/`，不要覆盖其他文件」。桥接会在任务前附加一段提示（只在明确请求时写回 Windows、不烧录硬件），任务文字与该提示合计不超过 4 KiB。

### 故障状态

- `ProjectUnavailable`：项目未登记或已改绑。旧回执只认原发行版、端口和目录。
- `ProjectOffline`：WSL、relay 或 OpenCode 后端不可达。
- `ProjectCredentialUnavailable` / `ProjectUnauthorized` / `ProjectForbidden`：分别对应本地凭据缺失、无效或不可读，后端返回 401，后端返回 403。
- `VersionMismatch` / `ProfileMismatch`：后端版本或会话目录不匹配。

任务未发出时这些状态是终态；已受理后出现这些状态，含义取决于具体状态：永久停止回查（如凭据、权限、档案不匹配）只表示远端结果未知，不代表任务已完成或被取消，而 `ProjectOffline` 期间自动回查会继续有限次重试。修复后可凭回执用 `read-result` 手动查。

### 纯文字模式

不传 `project` 时走旧的纯文字模式：发到 `Ubuntu-24_04`、端口 17861、目录 `/root`，远端会话的工具权限全部拒绝。它适合纯问答或链路连通性检查，不能执行需要工具的任务。

## 项目原理

Windows 侧 OpenCode（当前 2.4.4）加载 wsl-dialog 后，流程是：

1. 插件改写 `subagent` 工具：为 `wsl-remote` 增加 `project` 输入字段和输出校验。找不到可用的输入 schema 时，带 `project` 的调用直接拒绝，不会退化成纯文字模式。
2. 调用时先做本地校验：只允许 orchestrator 的原始会话发起，`description` 与任务文字的长度、字符集受限；`read-result` 只认本插件在原父会话下保存的已受理回执或可核查的未确认记录。
3. 带 `project` 的调用先按登记文件解析目标端点，再走 OpenCode 原生的 `subagent` 权限检查（`ctx.permission.assert`，视配置可能弹出审批）。通过后启动一个独立的 pwsh 进程执行 `plugin/dispatch.ps1`，由它再次解析并交叉核对登记。
4. dispatch 经 `connection/ConnectionHost.cs` 连本机 loopback 上的 WSL relay 访问目标发行版里的 OpenCode。`/api/info` 的 `version` 必须是稳定版 `2.x.y` 字符串，可带合法的 SemVer `+构建元数据`，不接受预发布版、前后空白或其他大版本。版本通过不替代身份、权限、协议和回执检查。默认目标是 `Ubuntu-24_04` 的 `127.0.0.1:17861`；登记的项目可以使用其他已配置的 relay 端口。
5. 创建远端会话并核对创建响应中的目录，投递任务前再取一次会话核对目录，两次都与登记一致才发送任务，否则报 `ProfileMismatch` 或不发任务。项目会话沿用后端原生工具权限，不带额外放行。
6. Windows 侧不等待任务完成。受理成功后登记回执，由后台 watch 定期回查，把权限等待、完成或跟踪停止作为通知发回原父会话。本地管道失败只说明结果未知，不会推断远端已取消。

路由或会话档案不符在发送前即失败，任务不会投递；任务已投递之后出现的失败则结果未知，按对应状态处理。

wsl-sidebar 单独监控默认端点：侧栏显示 `Ubuntu-24_04` 的系统状态和 relay 端口，不参与派单。用户启用监控后，同一安装在同一服务进程内每 60 秒最多启动一次服务检查。命中缓存时按剩余限流时间调度；旧响应没有 `retryAfterMs` 时仍等待一分钟。`ready` 表示 `/api/info` 版本符合上述稳定版 `2.x.y` 规则，证据有效期 120 秒。relay 代际变化后需重新启用。

## 环境与离线验证

- Windows 插件由 OpenCode 加载，依赖宿主的 `@opencode/plugin`、TUI 的 `@opentui/solid` 和 `solid-js`。仓库没有独立的包清单、锁文件、`tsconfig` 或 `.csproj`。Node.js 24 用于离线测试，不替代插件宿主。
- 脚本要求 PowerShell 7.5 或更高版本。`plugin/spawn.mjs` 与 `wsl-sidebar/sidebar/worker.mjs` 均使用工作站稳定绝对路径 `D:/Dev/Utilities/PowerShell/pwsh.exe`（本机验证为 7.6.6，.NET 10.0.12），不依赖版本目录，也不回退到 PATH。
- 在仓库根目录，用本工作站的 PowerShell 运行：

```powershell
pwsh -NoProfile -NonInteractive -Command '. D:/Dev/Station/Profiles/node-24.ps1; & ./tests/verify.ps1'
```

验证脚本读取两个启动器的路径，核对文件后分别启动 PowerShell 查询版本，不执行派发或探测脚本。随后检查 MJS、可擦除类型的 TS 和 PowerShell 语法，分别编译两份 C# 并检查所需 API，再运行 `node --test tests/projects.test.mjs tests/sidebar.test.mjs` 和 `pwsh -NoProfile -NonInteractive -File tests/projects.test.ps1`。夹具只用模拟传输和系统临时目录，不启动 WSL、不读取凭据、不连接服务。通过不代表 TS 类型、TSX、插件加载或真实链路已验证。

## 维护

- Git 仓库是唯一源码。部署时只复制仓库中已跟踪的插件文件（wsl-dialog：`index.ts`、`connection/`、`plugin/`；wsl-sidebar 整目录），不带 `sandbox/`、`stage/` 和 `tests/`。
- 两份 `connection/ConnectionHost.cs` 都定义 `WslOpenCodeConnection.Host`，须分别编译，不能混用或互相覆盖。dialog 用 `CheckListener()` 和 `OpenClient()`；sidebar 还依赖 `ListenerWitness()` 和 `OpenClient(string expectedWitness)`。
- 部署副本里的 `plugin/projects.json` 是运行数据，更新代码时保留现有登记。
- 改代码后需要 OpenCode 重新加载插件才生效（改 `projects.json` 不用）。
- WSL 侧后端保持现状：官方 `Ubuntu-24_04`，root 运行，OpenCode 2.4.3，relay 端口 17861。
