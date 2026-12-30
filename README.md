# WSL Bridge

English · [简体中文](README.zh-CN.md)

Send a task from OpenCode on Windows to an existing OpenCode server in WSL. The **wsl-dialog** plugin adds `wsl-remote` to the `subagent` tool. The optional **wsl-sidebar** plugin checks the default endpoint independently. It neither submits tasks nor monitors individual projects.

## Deploy the plugins

Source paths and commands below are relative to the repository root. Installation paths in the last column are relative to the Windows OpenCode configuration directory that your host loads.

| Plugin ID | Tracked source files | Install under |
| --- | --- | --- |
| `workstation.wsl-dialog` | [index.ts](index.ts), [connection/](connection/), [plugin/](plugin/) | `plugins/wsl-dialog/` |
| `workstation.wsl-sidebar` | Contents of [wsl-sidebar/](wsl-sidebar/) | `plugins/wsl-sidebar/` |

1. Use a Windows OpenCode host that provides `@opencode/plugin` and, for the sidebar TUI, `@opentui/solid` and `solid-js`. Do not register a local agent named `wsl-remote`.
2. Start the target WSL distribution and its OpenCode server. Check that the Windows loopback listener is the expected WSL relay and that the matching Windows credential is enrolled for this distribution and port. See [ConnectionHost.cs](connection/ConnectionHost.cs) for the relay image check and `Enroll` interface. The plugins do not provision the backend. Keep credentials out of the registry and repository.
3. Install PowerShell 7.5 or later. In your local copies of [spawn.mjs](plugin/spawn.mjs) and [worker.mjs](wsl-sidebar/sidebar/worker.mjs), set the fixed executable paths to your trusted `pwsh.exe`. Neither launcher searches `PATH`. Update the expected path in [verify.ps1](tests/verify.ps1) to match before offline testing.
4. Copy only the tracked plugin files listed above, preserving their layout. Keep the two `connection/ConnectionHost.cs` files separate: both define `WslOpenCodeConnection.Host`, but only the sidebar copy supplies the listener witness API. Preserve the installed project registry on upgrades. Reload the plugins after code changes. A Git commit does not update installed copies.

<a id="project-mode"></a>

## Register a project

Edit `plugin/projects.json` **relative to the installed wsl-dialog directory**. The repository [template](plugin/projects.json) stays `[]`. The plugin rereads the registry on each project call. No reload is needed.

Each row is `[ID, distribution, relay port, WSL working directory]`. This is a template, not a working configuration:

```json
[
  ["demo", "<WSL_DISTRO>", 18080, "<ABSOLUTE_WSL_DIRECTORY>"]
]
```

Replace `<WSL_DISTRO>` with the exact distribution name and `18080` with its configured relay port. Replace the entire `<ABSOLUTE_WSL_DIRECTORY>` value with the output of `pwd -P` in the intended WSL directory. It must be an **existing absolute Linux path**, not a relative path or a Windows path. The bridge does not create directories. Do not use the filesystem root, a trailing slash, empty components, `.` or `..`.

Use a unique ID matching `^[a-z][a-z0-9-]{0,31}$`. The UTF-8 registry accepts up to 32 rows and 16 KiB. Each distribution maps to one port and vice versa. Multiple projects may share that pair. The built-in distribution and port in [projects.mjs](plugin/projects.mjs) are reserved as a pair; [projects.ps1](plugin/projects.ps1) checks the mapping again.

## Submit a task

From the original Windows `orchestrator` session, call `subagent` with the registered ID, not a path:

```json
{
  "agent": "wsl-remote",
  "description": "Check demo directory",
  "prompt": "Run pwd -P and report the output.",
  "project": "demo"
}
```

The bridge checks the caller and native `subagent` permission, then runs [dispatch.ps1](plugin/dispatch.ps1) in a separate PowerShell process. It checks the directory at session creation and again before sending the prompt. A missing project or unsupported input schema never falls back to text-only mode.

For **text-only mode**, omit `project` on a new call. The bridge uses the built-in target and denies all remote tools. Use a plain question instead of a command.

`Submitted` means accepted, not finished. Save `remoteSessionID` and continue working. The bridge queues notices for the original parent about pending input, completion or tracking stops. `Succeeded` carries the result text.

## Read a result or verify an uncertain submission

**Do not resend an uncertain task.** `DispatchUnconfirmed`, a malformed response frame or a broken pipe can leave acceptance unknown. If you have a receipt or a recoverable unconfirmed record, use the original parent session. Replace `<remoteSessionID>` with the full returned ID, including `ses_`. Omit `project` and the original prompt.

```json
{
  "agent": "wsl-remote",
  "description": "Read demo result",
  "prompt": "read-result",
  "sessionID": "<remoteSessionID>"
}
```

`read-result` requires permission and uses GET only. It cannot send replies, approve requests or create sessions. For an uncertain submission, the plugin keeps the original call proof, title, full prompt and target in memory. It verifies the target, version, session profile and first user message ID and exact text, including the project prefix. A matching title or pending approval alone is insufficient. If evidence is missing, check again later within the original deadline. A verified active task can resume tracking if capacity permits. A terminal result returns directly without a duplicate watch.

Automatic tracking lasts at most **30 minutes** after confirmation. Receipts expire **24 hours after reservation or on plugin reload**, whichever comes first. Verification never extends this deadline. An expired receipt cannot return result text, even if a read was already in progress. An ID alone cannot recover lost context. Neither expiry nor the end of tracking cancels the remote task.

## Permissions and limits

Project tasks run as the backend Linux user with its native OpenCode permissions. The working directory and prompt are not a sandbox. Writable Windows mounts remain writable. Specify the allowed output destination, files and overwrite rules. The project prefix instructs the agent to export only requested files, avoid deleting Windows files and leave flashing and hardware tests to Windows.

The normalized description is limited to 160 UTF-8 bytes. The prompt, including the project prefix, must fit in 4 KiB. Returned text is limited to 16 KiB and 1,000 lines.

## Troubleshooting

| Status | What to check |
| --- | --- |
| `ProjectUnavailable` | Check the tool schema, registry format and ID. Restore the original distribution, port and directory for an existing receipt. |
| `ProjectOffline` | Check the distribution, relay and OpenCode server. Automatic reads retry for a limited time. |
| `ProjectCredentialUnavailable` | Check whether the Windows credential is enrolled, valid and readable. |
| `ProjectUnauthorized` / `ProjectForbidden` | For HTTP 401, compare authentication settings. For HTTP 403, check access policy. |
| `VersionMismatch` / `ProfileMismatch` | Check the server version or the original session and its working directory. |

Distinguish an explicit pre-send rejection from a blocked result read. After acceptance, a failed read leaves the outcome unknown. Credential, access or profile errors can stop automatic tracking. Once corrected, use `read-result` while the receipt is valid.

The sidebar checks only the default endpoint. After opt-in, the same installation in one server process starts at most one service check per 60 seconds. Cached responses use the remaining delay, or a minute if `retryAfterMs` is absent. Evidence expires after 120 seconds. Re-enable checks after the relay changes generation.

`ready` means the `/api/info` API returned a stable `2.x.y` version, optionally with valid SemVer `+build` metadata. Prereleases, surrounding whitespace and other major versions fail this check. It does not verify tool hooks, project routing, permissions or end-to-end compatibility with newer releases. See the official [server plugin documentation](https://opencode.ai/v2/docs/build/plugins/server) and [API reference](https://opencode.ai/docs/build/api).

## Verify offline

On Windows with Node.js 24 active and the launcher paths adapted, run from the repository root:

```powershell
pwsh -NoProfile -NonInteractive -File ./tests/verify.ps1
```

The script checks both launcher paths and PowerShell versions, parses MJS, erasable TypeScript and PowerShell, compiles the two C# hosts separately and checks their APIs. It runs the Node.js and PowerShell fixtures with mock transports and temporary files. It does not start WSL, read credentials or contact services. Passing does not verify TypeScript types, TSX, plugin loading or a live round trip.
