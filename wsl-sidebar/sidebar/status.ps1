#requires -Version 7.5
param([ValidateSet('local','check')][string]$Mode='local',[string]$ExpectedWitness)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
function Read-BridgeVersion($bridge,[string]$expected) {
    # Opt-in checks only. OpenClient rechecks the listener, pins the accepted socket,
    # refuses redirects/proxies and owns the credential for this short-lived process.
    $client=$null; $response=$null
    $timer=[Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(4))
    try {
        $client=$bridge.OpenClient($expected)
        $client.MaxResponseContentBufferSize=65536
        $response=$client.GetAsync('/api/info',$timer.Token).GetAwaiter().GetResult()
        if ([int]$response.StatusCode -in 401,403) {return 'denied'}
        if ([int]$response.StatusCode -ne 200) {return 'unconfirmed'}
        $body=$response.Content.ReadAsStringAsync($timer.Token).GetAwaiter().GetResult()
        $info=ConvertFrom-Json -InputObject $body -AsHashtable -NoEnumerate -Depth 12 -DateKind String
        if ($info -isnot [Collections.IDictionary] -or $info['version'] -isnot [string]) {return 'unconfirmed'}
        if ($info['version'] -cmatch '\A2\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z') {return 'ready'}
        return 'version'
    } catch {
        # A different relay could appear briefly and disappear before the final
        # local sample. An actual pin rejection must still invalidate consent.
        $e=$_.Exception
        while ($e) {
            if ($e.Message -cin @('RelayWitnessChanged','RelayUnavailable','UnexpectedListener')) {return 'relayChanged'}
            $e=$e.InnerException
        }
        return 'unconfirmed'
    } finally {
        if ($response) {$response.Dispose()}; if ($client) {$client.Dispose()}; $timer.Dispose()
    }
}

function Read-BridgeStatus($Mode,$bridge,[scriptblock]$running,[string]$expected) {
    $sample=@{system='unknown';witness='';service='unchecked'}
    try {
        $bridge.RequireRunning((& $running))
        $sample.system='running'
        $sample.witness=$bridge.ListenerWitness()
        if ($Mode -ceq 'check' -and $expected -and [string]::Equals($sample.witness,$expected,[StringComparison]::Ordinal)) {
            $service=Read-BridgeVersion $bridge $expected
            # Clear before re-sampling: never retain a confirmed endpoint when its second lookup fails.
            $before=$sample.witness; $sample.witness=''
            if ($service -ceq 'relayChanged') {return $sample}
            $sample.witness=$bridge.ListenerWitness()
            if ($sample.witness -ceq $before) {$sample.service=$service}
        }
    } catch {
        if ($sample.system -ceq 'unknown' -and $_.Exception.GetBaseException().Message -ceq 'DistroNotRunning') {$sample.system='stopped'}
    }
    return $sample
}
# Local helper result only. Do not emit exceptions, API response data or endpoint credentials.
if ($MyInvocation.InvocationName -ne '.') {
    Add-Type -LiteralPath (Join-Path $PSScriptRoot '../connection/ConnectionHost.cs')
    $bridge=[WslOpenCodeConnection.Host]::new('Ubuntu-24_04',17861)
    $sample=Read-BridgeStatus $Mode $bridge { ,([WslOpenCodeConnection.Host]::ListRunning()) } $ExpectedWitness
    [Console]::WriteLine(($sample | ConvertTo-Json -Compress))
}
