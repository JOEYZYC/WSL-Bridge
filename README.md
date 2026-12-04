# WSL Bridge

此仓库的维护基线来自 OpenCode 已部署的 WSL Bridge，包含两个独立插件：

| 插件 | 源码位置 | OpenCode 部署位置 |
| --- | --- | --- |
| WSL 派单 | `index.ts`、`connection/`、`plugin/` | `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-dialog/` |
| WSL 状态侧栏 | `wsl-sidebar/` | `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-sidebar/` |

两个插件各自带有 `connection/ConnectionHost.cs`，版本不同，不要互相覆盖。OpenCode 从部署目录加载插件，不直接加载此开发仓库；提交不会自动更新部署。

本地标签 `verified-baseline-20261204` 标记从部署目录核对的基线。核对范围为两个插件的相对路径和 SHA-256，不包括运行时测试。权限审批分支的改动未合入 `main`。

<a id="project-mode"></a>

## 桥接项目模式

不传 `project` 时，仍走原来的文字模式：`Ubuntu-24_04`、`17861`、`/root`，会话工具权限全部拒绝。

新派单可传 `project: "zephyr-demo"`，复用已运行的 WSL OpenCode 后端，不另建用户或 worker。一个发行版对应一个端口，同一端口可以登记多个工作目录。以下只是 [`plugin/projects.json`](plugin/projects.json) 的格式示例，仓库内的登记默认留空：

```json
[
  ["zephyr-demo", "Ubuntu-24_04", 17861, "/root/work/zephyr-demo"],
  ["zephyr-tools", "Ubuntu-24_04", 17861, "/root/work/zephyr-tools"]
]
```

- `project` 是登记 ID，不是任意 `workdir`。请先确认目录已存在，再登记其 WSL 绝对路径。桥接不会建目录；它在创建会话后和发送任务前分别核对后端返回的会话目录，不匹配就不发任务，也不回退到文字模式。
- 项目任务沿用后端进程的 Linux 用户和 OpenCode 原有的工具权限。后端以 `root` 运行时，可以复用现有 Zephyr 环境；如果工具链只在交互式 shell 中初始化，任务仍需显式加载该环境。桥接不代批工具权限。
- **工作目录和提示词都不是文件权限边界。** 后端原本可写的 Windows 挂载仍然可写，只应派发你信任的任务。派单时写明允许的 Windows 产物目录、文件和覆盖规则，例如「在 WSL 编译，只把生成的 `zephyr.hex` 导出到 `/mnt/g/Builds/demo/`，不要覆盖其他文件」。桥接附加提示，要求只在明确请求时写回 Windows，不执行烧录；任务文字与该提示合计最多 4 KiB（UTF‑8）。烧录由 Windows 侧另行执行。
- `Submitted` 只代表任务已受理。用 `read-result` 回查时不再传 `project`；回执绑定原发行版、端口和目录。项目改绑后不会改走其他后端，也不要重发结果不确定的任务。
- Windows 仍只连本机 WSL relay，后端仍限定 OpenCode `2.4.3`。登记其他后端前要核对实际的发行版与端口对应关系；检查到 relay 不等于验证了目标发行版。侧栏仍只显示原端口状态。旧 `sandbox/` 方案不是本模式的前置条件，不应继续按它部署。

部署只使用 Git 中的插件文件，不包含本地 `sandbox/`、`stage/` 或测试。正式部署默认不登记项目；新增目录时只更新部署副本的 `plugin/projects.json`，不要把本机目录提交到仓库。插件在 OpenCode 下次加载时生效。

### 项目派单故障

| 状态 | 检查项 |
| --- | --- |
| `ProjectUnavailable` | 检查项目登记；旧回执只认原发行版、端口和目录。 |
| `ProjectOffline` | 检查 WSL、relay 和 OpenCode 后端是否可达。已受理任务会继续有限回查。 |
| `ProjectCredentialUnavailable`、`ProjectUnauthorized`、`ProjectForbidden` | 分别检查 Windows 凭据是否可用、后端是否接受该凭据、后端是否允许访问。 |
| `VersionMismatch`、`ProfileMismatch` | 检查 OpenCode 版本、远端会话目录及配置是否匹配。 |
| `DispatchUnconfirmed` | 任务可能已送达，不要重发；该状态不授予回查权限。 |

自动回查因配置、凭据、访问或会话不匹配而停止，不表示远端任务已完成或取消。修复后，可凭已确认回执在原父会话中使用 `read-result`。
