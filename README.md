# WSL Bridge

此仓库的维护基线来自 OpenCode 已部署的 WSL Bridge，包含两个独立插件：

| 插件 | 源码位置 | OpenCode 部署位置 |
| --- | --- | --- |
| WSL 派单 | `index.ts`、`connection/`、`plugin/` | `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-dialog/` |
| WSL 状态侧栏 | `wsl-sidebar/` | `D:/AgentConfig/Opencode/Config/opencode/plugins/wsl-sidebar/` |

两个插件各自带有 `connection/ConnectionHost.cs`，版本不同，不要互相覆盖。OpenCode 从部署目录加载插件，不直接加载此开发仓库；提交不会自动更新部署。

本地标签 `verified-baseline-20261204` 标记从部署目录核对的基线。核对范围为两个插件的相对路径和 SHA-256，不包括运行时测试。权限审批分支的改动未合入 `main`。
