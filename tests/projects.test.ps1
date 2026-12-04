#requires -Version 7.5
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../plugin/wire.ps1"

function Must($condition,[string]$message) { if (!$condition) { throw $message } }
function Expect-Failure([string]$status,[scriptblock]$fn) {
    $actual=$null
    try { $null=& $fn } catch { $actual=Get-WireFailure $_.Exception }
    Must ($actual -ceq $status) "Expected $status, received $actual"
}

$distro='Ubuntu-24_04'; $directory='/root/Zephyr'; $windowsDirectory='/mnt/g/_MyProject/示例 😀 workspace'
$target=@{id='demo';distroName=$distro;port=17861;directory=$directory}
$windowsTarget=@{id='windows';distroName=$distro;port=17861;directory=$windowsDirectory}
$otherTarget=@{id='other';distroName='Debian.Test-1';port=18333;directory='/root'}
$q=@{key='a'*64;text='hello';title='Fixture task'}
$project=$q.Clone(); $project.target=$target; $project.text="Fixture project cue`n`nTask:`n编译"
$script:requests=[Collections.Generic.List[string]]::new()
$script:variant=''
$script:profile=$null
$script:create=$null
$script:prompt=$null
$wireHttp=${function:Invoke-BridgeHttp}

function Invoke-BridgeHttp($run,$method,$path,$body) {
    $script:requests.Add("$method $path")
    switch -Regex ("$method $path") {
        '^GET /api/info$' { return @{version=if ($script:variant -eq 'version') { 'wrong' } else { '2.4.3' }} }
        '^POST /api/session$' {
            $script:create=$body
            $dir=if ($body.location) { $body.location.directory } else { '/root' }
            if ($script:variant -eq 'create-directory') { $dir=$windowsDirectory }
            $script:profile=@{id=$body.id; title=$body.title; agent=$body.agent; location=@{directory=$dir}; metadata=$body.metadata}
            if ($body.permissions) { $script:profile.permissions=$body.permissions }
            if ($script:variant -eq 'create-permission') { $script:profile.permissions=@(@{action='*';resource='*';effect='allow'}) }
            return @{data=$script:profile}
        }
        '^GET /api/session/ses_[0-9a-f]{64}$' {
            if ($script:variant -eq 'get-directory') { $script:profile.location.directory='/root/zephyr' }
            return @{data=$script:profile}
        }
        '/message\?' { return @{data=@();cursor=@{previous=$null;next=$null}} }
        '/inbox$' { return @{data=@()} }
        '/form$' { return @{data=@()}; }
        '/permission$' { return @{data=@(@{id='pending-fixture'})} }
        '/prompt$' {
            $script:prompt=$body
            if ($script:variant -eq 'prompt-lost') { throw 'Timeout' }
            $text=if ($script:variant -eq 'receipt-plain') { '编译' } else { $body.text }
            return @{data=@{id=$body.id;sessionID=$script:profile.id;type='user';delivery='steer';payload=@{text=$text}}}
        }
        default { throw "Unexpected fake request: $method $path" }
    }
}

function Test-HttpDiagnostic($timer,$target,$q) {
    # Exercise the real HTTP classifier against an in-memory client, including invalid bodies.
    $client=[pscustomobject]@{code=0;calls=0}
    $client | Add-Member ScriptMethod SendAsync {
        param($request,$token)
        $this.calls++
        $response=[Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$this.code)
        $response.Content=[Net.Http.StringContent]::new('opaque-fixture-content')
        return [Threading.Tasks.Task]::FromResult[Net.Http.HttpResponseMessage]($response)
    }
    foreach ($case in @(
        @(401,$target,$false,$false,'/api/info','ProjectUnauthorized'),
        @(403,$target,$false,$true,'/prompt','DispatchUnconfirmed'),
        @(403,$target,$true,$false,'/message','ProjectForbidden'),
        @(503,$target,$true,$false,'/api/info','ProjectOffline'),
        @(404,$target,$true,$false,('/api/session/ses_'+$q.key),'ProfileMismatch'),
        @(401,@{},$false,$false,'/api/info','TransportError'),
        @(403,@{},$true,$false,'/api/info','AcceptedUnconfirmed')
    )) {
        $client.code,$route,$accepted,$attempted,$path,$expected=$case
        $run=@{target=$route;timer=$timer;client=$client;accepted=$accepted;promptAttempted=$attempted}
        $method=if ($attempted) { 'POST' } else { 'GET' }
        $status=$null
        try { $null=& $wireHttp $run $method $path } catch { $status=Get-DispatchFailure $run $_.Exception }
        Must ($status -ceq $expected) "Expected HTTP diagnostic $expected, got $status"
        if ($expected -ceq 'ProjectForbidden') {
            $calls=$client.calls; $client.code=500
            Expect-Failure ProjectForbidden { & $wireHttp $run GET '/permission' }
            Must ($client.calls -eq $calls) 'Follow-up probe masked project auth rejection'
        }
    }
    $socket=[Net.Sockets.SocketException]::new([int][Net.Sockets.SocketError]::ConnectionRefused)
    $failure=[Net.Http.HttpRequestException]::new([Net.Http.HttpRequestError]::ConnectionError,'not exposed',$socket)
    Must ((Get-DispatchFailure @{target=$target;accepted=$true} $failure) -ceq 'ProjectOffline') 'Wrapped connection error not classified'
    $failure=[Net.Http.HttpRequestException]::new([Net.Http.HttpRequestError]::ResponseEnded,'not exposed',[IO.IOException]::new())
    Must ((Get-DispatchFailure @{target=$target} $failure) -ceq 'ProjectOffline') 'Premature disconnect not classified'
}

# No connection code is loaded; the only filesystem write is this disposable fixture.
$tempRoot=Join-Path $env:LOCALAPPDATA 'Temp/opencode'
$file=Join-Path $tempRoot ('wsl-bridge-fixture-'+[guid]::NewGuid()+'.json')
function Write-Registry($rows) { [IO.File]::WriteAllText($file,(ConvertTo-Json -InputObject $rows -Compress -Depth 5)) }
try {
    Assert-Task $q
    Assert-Task $project
    $default=Resolve-BridgeTarget $q 'never-read-registry'
    Must ($default.port -eq 17861 -and $default.directory -ceq '/root' -and $default.distroName -ceq 'Ubuntu-24_04') 'Legacy route changed'
    $bad=$project.Clone(); $bad.unexpected='extra'; Expect-Failure InvalidInput { Assert-Task $bad }
    foreach ($case in @(@{id='demo';distroName='Debian';port=17861;directory=$directory},
        @{id='demo';distroName=$distro;port='17861';directory=$directory},@{id='demo';distroName=$distro;port=17861;directory='/'},
        @{id='demo';distroName=$distro;port=17861;directory=$directory;hostDirectory=$directory})) {
        $bad=$project.Clone(); $bad.target=$case
        Expect-Failure InvalidInput { Assert-Task $bad }
    }
    $edge=$project.Clone(); $edge.text='é'*2048
    Assert-Task $edge
    $edge.text+='x'
    Expect-Failure InvalidInput { Assert-Task $edge }
    foreach ($json in @('[]','{}','[','[["demo",17861,"/root"]]','[["Demo","Ubuntu-24_04",17861,"/root"]]',
        '[["demo","Ubuntu-24_04","17861","/root"]]','[["demo","Ubuntu-24_04",17861.5,"/root"]]',
        '[["demo","Test",0,"/root"]]','[["demo","Test",65536,"/root"]]',
        '[["demo","Ubuntu-24_04",17861,"/root/\ud800"]]')) {
        [IO.File]::WriteAllText($file,$json)
        Expect-Failure ProjectUnavailable { Resolve-BridgeTarget $project $file }
    }
    $row=@('demo',$distro,17861,$directory)
    foreach ($path in @('/','//root','root','/root/','/root//test','/root/.','/root/../test','/root\test',
        "/root/`n","/root/`0","/root/`u{0085}","/root/`u{2028}","/root/`u{2029}")) {
        Write-Registry @($row,@('bad',$distro,17861,$path))
        Expect-Failure ProjectUnavailable { Resolve-BridgeTarget $project $file }
    }
    foreach ($case in @(@('demo',$distro,17861,$directory),@('bad',$distro,17862,$directory),@('bad','Debian',17861,$directory),
        @('bad','ubuntu-24_04',17861,$directory),@('bad','ubuntu-24_04',17862,$directory),@('bad','Distro Name',18880,$directory),
        @('bad',"Test`n",18880,$directory),@('bad','test',18880,$directory),@('bad','test',18881,$directory),
        @('bad','Test',18881,$directory),@('bad','Other',18880,$directory))) {
        Write-Registry @($row,@('next','Test',18880,'/root'),$case)
        Expect-Failure ProjectUnavailable { Resolve-BridgeTarget $project $file }
    }
    Write-Registry @($row,@('windows',$distro,17861,$windowsDirectory),@('nested',$distro,17861,($directory+'/child')),
        @('same',$distro,17861,$directory),@('other',$otherTarget.distroName,$otherTarget.port,$otherTarget.directory),
        @('first','X',1,'/root'),@('last','Y',65535,'/root'))
    $resolved=Resolve-BridgeTarget $project $file
    Must ($resolved.port -eq 17861 -and (Test-WireString $resolved.directory $directory) -and $resolved.distroName -ceq $distro) 'Project route changed'
    $windows=$project.Clone(); $windows.target=$windowsTarget
    Assert-Task $windows
    $windowsResolved=Resolve-BridgeTarget $windows $file
    Must ($windowsResolved.port -eq $resolved.port -and $windowsResolved.distroName -ceq $resolved.distroName -and
        (Test-WireString $windowsResolved.directory $windowsDirectory)) 'Second project on endpoint did not select its own directory'
    $other=$project.Clone(); $other.target=$otherTarget
    $otherResolved=Resolve-BridgeTarget $other $file
    Must ($otherResolved.port -eq 18333 -and $otherResolved.distroName -ceq 'Debian.Test-1') 'Alternate endpoint did not resolve'
    foreach ($case in @(@{directory=$windowsDirectory},@{directory='/root/zephyr'},@{distroName='Debian';port=18333})) {
        $override=$project.Clone(); $override.target=$target.Clone()
        foreach ($name in $case.Keys) { $override.target[$name]=$case[$name] }
        Assert-Task $override
        Expect-Failure ProjectUnavailable { Resolve-BridgeTarget $override $file }
    }
    Must (!$script:requests.Count) 'Registry validation issued an API request'
    $timer=[Threading.CancellationTokenSource]::new()
    try {
        Test-HttpDiagnostic $timer $resolved $project
        $run=@{target=$default;timer=$timer}
        $r=Invoke-Dialogue $run $q
        Must ($r.status -ceq 'Submitted' -and (Test-BridgeKeys $script:create @('id','title','agent','metadata','permissions')) -and
            (Test-WireString $script:create.id ('ses_'+$q.key)) -and (Test-WireString $script:create.agent 'build') -and
            (Test-BridgeKeys $script:create.metadata @('wslDialogOwner'))) 'Legacy create changed'
        $deny=$script:create.permissions[0]
        Must ($script:create.permissions.Count -eq 1 -and (Test-BridgeKeys $deny @('action','resource','effect')) -and
            $deny.effect -ceq 'deny' -and $deny.action -ceq '*' -and $deny.resource -ceq '*') 'Legacy deny overlay changed'
        Must ((Test-BridgeKeys $script:prompt @('id','text','delivery')) -and (Test-WireString $script:prompt.text $q.text) -and
            (Test-WireString $script:prompt.id ('msg_'+$q.key)) -and (Test-WireString $script:prompt.delivery 'steer')) 'Legacy prompt changed'
        $script:variant='version'; $script:requests.Clear()
        Expect-Failure VersionMismatch { Invoke-Dialogue @{target=$resolved;timer=$timer} $project }
        Must ($script:requests.Count -eq 1) 'Version mismatch reached a session request'
        foreach ($script:variant in 'create-directory','get-directory','create-permission') {
            $script:requests.Clear()
            $run=@{target=$resolved;timer=$timer}
            Expect-Failure ProfileMismatch { Invoke-Dialogue $run $project }
            Must (!$run.promptAttempted -and !($script:requests -match '/prompt$')) 'Mismatch reached prompt'
        }
        $script:requests.Clear(); $script:variant=''
        $run=@{target=$resolved;timer=$timer}
        $r=Invoke-Dialogue $run $project
        Must ($r.status -ceq 'Submitted' -and (Test-WireString $script:create.location.directory $directory) -and
            (Test-BridgeKeys $script:create @('id','title','agent','metadata','location')) -and $script:create.agent -ceq 'build' -and
            $script:create.metadata.wslDialogProject -ceq 'demo') 'Project create profile mismatch'
        Must ((Test-WireString $script:prompt.text $project.text)) 'Project text changed in the wire layer'
        Must ($script:requests.Count -eq 6 -and $script:requests[4] -cmatch '^GET /api/session/ses_' -and $script:requests[5] -cmatch '/prompt$') 'Missing repeat GET before prompt'
        $r=Invoke-Dialogue @{target=$windowsResolved;timer=$timer} $windows
        Must ($r.status -ceq 'Submitted' -and (Test-WireString $script:create.location.directory $windowsDirectory)) 'Windows-mounted directory not used in create'
        $r=Invoke-Dialogue @{target=$resolved;timer=$timer} $project
        $proof='["wsl-remote:v1","ses_parent","msg_parent","tool1"]'
        $read=$project.Clone(); $read.mode='read'; $read.proof=$proof
        $read.key=[Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($proof)))
        $script:profile.id='ses_'+$read.key; $script:profile.metadata.wslDialogOwner=$read.key
        Assert-Task $read
        $script:requests.Clear()
        $r=Invoke-Dialogue @{target=$resolved;timer=$timer} $read
        Must ($r.status -ceq 'PendingPermission' -and !($script:requests -cnotmatch '^GET ')) 'Read used a mutating route'
        $script:requests.Clear(); $script:variant='get-directory'
        Expect-Failure ProfileMismatch { Invoke-Dialogue @{target=$resolved;timer=$timer} $read }
        Must ($script:requests.Count -eq 2) 'Read queried transcript after mismatch'
        $script:variant='receipt-plain'; $run=@{target=$resolved;timer=$timer}
        Expect-Failure InvalidReceipt { Invoke-Dialogue $run $project }
        Must ($run.promptAttempted -and !$run.accepted) 'Receipt without the exact effective text was accepted'
        $script:variant='prompt-lost'; $run=@{target=$resolved;timer=$timer}
        Expect-Failure Timeout { Invoke-Dialogue $run $project }
        Must ($run.promptAttempted -and !$run.accepted) 'Prompt timeout no longer marked uncertain'
    } finally { $timer.Dispose() }
} finally { [IO.File]::Delete($file) }
Write-Output 'Project wire fixtures passed (no connection loaded).'
