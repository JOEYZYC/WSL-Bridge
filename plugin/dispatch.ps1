#requires -Version 7.5
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
. "$PSScriptRoot/wire.ps1"
$run = @{client=$null;timer=$null;attempted=$false}
try {
    # stdin is a single UTF-8 JSON frame terminated by EOF. Never evaluate its contents.
    $buf = [byte[]]::new(32769); $n = 0; $stream = [Console]::OpenStandardInput()
    while ($n -lt $buf.Length) {
        $len = $stream.Read($buf,$n,$buf.Length-$n); if (!$len) { break }; $n += $len
    }
    if (!$n -or $n -ge $buf.Length) { throw 'InvalidInput' }
    $q = ConvertFrom-Json -AsHashtable -DateKind String -Depth 3 -InputObject ([Text.UTF8Encoding]::new($false,$true).GetString($buf,0,$n))
    Assert-Task $q
    if (Test-WireString $q.mode 'read') { $run.accepted=$true }
    $run.target=Resolve-BridgeTarget $q
    Add-Type -LiteralPath (Join-Path $PSScriptRoot '../connection/ConnectionHost.cs')
    try {
        $bridge = [WslOpenCodeConnection.Host]::new($run.target.distroName,$run.target.port)
        $bridge.RequireRunning([WslOpenCodeConnection.Host]::ListRunning()); $bridge.CheckListener()
        $run.client = $bridge.OpenClient()
    } catch {
        if ($run.target.id) {
            if ($_.Exception.GetBaseException().Message -cin @('NotEnrolled','InvalidCredential','CredentialUnavailable')) { throw 'ProjectCredentialUnavailable' }
            throw 'ProjectOffline'
        }
        throw
    }
    $run.timer = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(80))
    $result = Invoke-Dialogue $run $q
} catch {
    $status=if (Test-WireString $q.mode 'verify') { 'DispatchUnconfirmed' } else { Get-DispatchFailure $run $_.Exception }
    $result=@{status=$status}
    if ($run.attempted -or $run.accepted) { $result.remoteSessionID='ses_'+$q.key }
} finally {
    if ($run.client) { $run.client.Dispose() }; if ($run.timer) { $run.timer.Dispose() }
}
# Private pipe evidence, never forwarded as tool output. Create attempts are not receipts.
$result.accepted=($run.accepted -is [bool] -and $run.accepted)
[Console]::WriteLine(($result | ConvertTo-Json -Compress -Depth 3))
