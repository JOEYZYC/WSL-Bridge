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
    Add-Type -LiteralPath (Join-Path $PSScriptRoot '../connection/ConnectionHost.cs')
    $bridge = [WslOpenCodeConnection.Host]::new('Ubuntu-24_04',17861)
    $bridge.RequireRunning([WslOpenCodeConnection.Host]::ListRunning()); $bridge.CheckListener()
    $run.client = $bridge.OpenClient(); $run.timer = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(80))
    $result = Invoke-Dialogue $run $q
} catch {
    $status=Get-WireFailure $_.Exception
    if ($run.accepted -and $status -in @('Timeout','TransportError')) { $status='AcceptedUnconfirmed' }
    if ($run.promptAttempted -and !$run.accepted -and $status -cne 'PromptRejected') { $status='DispatchUnconfirmed' }
    $result=@{status=$status}
    if ($run.attempted -or $run.accepted) { $result.remoteSessionID='ses_'+$q.key }
} finally {
    if ($run.client) { $run.client.Dispose() }; if ($run.timer) { $run.timer.Dispose() }
}
# Private pipe evidence, never forwarded as tool output. Create attempts are not receipts.
$result.accepted=($run.accepted -is [bool] -and $run.accepted)
[Console]::WriteLine(($result | ConvertTo-Json -Compress -Depth 3))
