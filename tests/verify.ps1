#requires -Version 7.5
# Offline only. Run from a Windows shell with Node 24 active.
$ErrorActionPreference='Stop'
if (!$IsWindows) { throw 'Windows is required by the bridge fixtures' }
$pwsh=Join-Path $PSHOME 'pwsh.exe'
Push-Location "$PSScriptRoot/.."
try {
    Write-Output "PowerShell $($PSVersionTable.PSVersion) ($pwsh), .NET $([Environment]::Version)"
    # Validate the literal before launching it; never run the business scripts.
    foreach ($launcher in 'plugin/spawn.mjs','wsl-sidebar/sidebar/worker.mjs') {
        $source=Get-Content -Raw -LiteralPath $launcher
        if ($source -cnotmatch "(?m)^const pwsh\s*=\s*'([^']+)'\s*$") { throw "Missing pwsh literal: $launcher" }
        $exe=$Matches[1]
        if ($exe -cne 'D:/Dev/Utilities/PowerShell/pwsh.exe' -or !(Test-Path -LiteralPath $exe -PathType Leaf)) {
            throw "Invalid or missing PowerShell path in $launcher"
        }
        $version=& $exe -NoLogo -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()'
        if ($LASTEXITCODE -or [version]$version -lt [version]'7.5') { throw "PowerShell 7.5+ required: $launcher" }
        Write-Output "$launcher -> $exe ($version)"
    }
    node --version
    if ($LASTEXITCODE) { throw 'Node unavailable' }
    $files=Get-ChildItem -File -Path '.',plugin,wsl-sidebar,wsl-sidebar/sidebar
    $js=@($files | Where-Object Extension -eq '.mjs') + @(Get-Item tests/projects.test.mjs,tests/sidebar.test.mjs)
    foreach ($file in $js) {
        node --check $file.FullName
        if ($LASTEXITCODE) { throw "Invalid JavaScript: $file" }
    }
    $ts=@($files | Where-Object Extension -eq '.ts')
    node --experimental-vm-modules --input-type=module -e '
        import {stripTypeScriptTypes} from "node:module"
        import {readFileSync} from "node:fs"
        import {SourceTextModule} from "node:vm"
        for (const file of process.argv.slice(1)) {
            const js=stripTypeScriptTypes(readFileSync(file,"utf8"),{sourceUrl:file})
            new SourceTextModule(js,{identifier:file})
        }' $ts.FullName
    if ($LASTEXITCODE) { throw 'TypeScript syntax check failed' }
    $scripts=@($files | Where-Object Extension -eq '.ps1') + @(Get-Item tests/projects.test.ps1,tests/verify.ps1)
    foreach ($file in $scripts) {
        $errors=$null
        $null=[Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$null,[ref]$errors)
        if ($errors) { throw "$file : $errors" }
    }
    Write-Output "Syntax OK: $($js.Count) MJS, $($ts.Count) TS (no TSX/type checking), $($scripts.Count) PS1"

    # Same fully qualified type name. Compile separately, never instantiate the host.
    foreach ($component in 'dialog','sidebar') {
        & $pwsh -NoProfile -NonInteractive -Command {
            param($component)
            $ErrorActionPreference='Stop'
            $sidebar=$component -eq 'sidebar'
            $root=if ($sidebar) { 'wsl-sidebar' } else { '.' }
            $source=Get-Content -Raw -LiteralPath "$root/connection/ConnectionHost.cs"
            $call=if ($sidebar) { 'return host.OpenClient(host.ListenerWitness());' }
                else { 'host.CheckListener(); return host.OpenClient();' }
            Add-Type -TypeDefinition ($source+"`ninternal static class ApiCheck {
                internal static System.Net.Http.HttpClient CompileOnly(string distro, int port) {
                    var host = new Host(distro, port);
                    host.RequireRunning(Host.ListRunning());
                    $call
                }
            }")
            if (!$sidebar -and [WslOpenCodeConnection.Host].GetMethod('ListenerWitness')) { throw 'Sidebar host in dialog tree' }
            Write-Output "$component C# API OK"
        } -Args $component
        if ($LASTEXITCODE) { throw "$component C# API failed" }
    }
    node --test tests/projects.test.mjs tests/sidebar.test.mjs
    if ($LASTEXITCODE) { throw 'Node tests failed' }
    & $pwsh -NoProfile -NonInteractive -File tests/projects.test.ps1
    if ($LASTEXITCODE) { throw 'PowerShell fixtures failed' }
} finally { Pop-Location }
