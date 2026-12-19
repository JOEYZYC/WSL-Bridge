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
        '^GET /api/info$' {
            if ($run.client) { return & $wireHttp $run $method $path }
            return @{version='2.5.0'}
        }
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

function Test-BridgeVersions($timer,$target,$q) {
    . "$PSScriptRoot/../wsl-sidebar/sidebar/status.ps1"
    $client=[pscustomobject]@{body='';MaxResponseContentBufferSize=0}
    $client | Add-Member ScriptMethod OpenClient { return $this }
    $client | Add-Member ScriptMethod Dispose {}
    $client | Add-Member ScriptMethod SendAsync {
        param($request,$token)
        return $this.GetAsync($request.RequestUri.OriginalString,$token)
    }
    $client | Add-Member ScriptMethod GetAsync {
        param($path,$token)
        Must ($path -ceq '/api/info') 'Unexpected version probe'
        $response=[Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::OK)
        $response.Content=[Net.Http.StringContent]::new($this.body)
        return [Threading.Tasks.Task]::FromResult[Net.Http.HttpResponseMessage]($response)
    }
    $cases=@{
        ready=@('2.0.0','2.4.3','2.15.102','2.5.0+CI-1.002')
        version=@('1.9.9','3.0.0','2.1.0-rc.1','2.1.0-beta+build','2.01.0','2.1.00','2.1','2.1.0.0',
            'v2.1.0',' 2.1.0','2.1.0 ',"2.1.0`n","2.1.0+ci`r`n",'2.１.0','2.1.0+','2.1.0+a..b','2.1.0+a_1','2.1.0+a.','')
        unconfirmed=@($null,2,$true,@{},@('2.4.3'))
    }
    $count=0
    foreach ($expected in $cases.Keys) {
        foreach ($value in $cases[$expected]) {
            $client.body=ConvertTo-Json -Compress -InputObject @{version=$value}
            Must ((Read-BridgeVersion $client 'fixture') -ceq $expected) "Sidebar expected $expected for $($client.body)"
            $script:requests.Clear()
            $run=@{target=$target;timer=$timer;client=$client}
            if ($expected -ceq 'ready') {
                Must ((Invoke-Dialogue $run $q).status -ceq 'Submitted') "Dispatch rejected $($client.body)"
            } else {
                Expect-Failure VersionMismatch { Invoke-Dialogue $run $q }
                Must ($script:requests.Count -eq 1) 'Version mismatch reached a session request'
            }
            $count++
        }
    }
    $client.body='[{"version":"2.4.3"}]'
    Must ((Read-BridgeVersion $client 'fixture') -ceq 'unconfirmed') 'Sidebar accepted a wrapped info object'
    Expect-Failure VersionMismatch { Invoke-Dialogue @{target=$target;timer=$timer;client=$client} $q }
    Write-Output "Version fixtures passed: $($count+1) cases per entry point"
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

function Test-Recovery($read,$resolved,$timer) {
    $verify=$read.Clone(); $verify.mode='verify'
    Assert-Task $verify
    foreach ($field in 'proof','key','mode') {
        $bad=$verify.Clone(); $bad[$field]+='x'
        Expect-Failure InvalidInput { Assert-Task $bad }
    }
    $sid='ses_'+$verify.key
    function Invoke-BridgeHttp($run,$method,$path,$body) {
        $run.requests.Add("$method $path")
        Must ($method -ceq 'GET' -and $null -eq $body) 'Recovery mutation attempted'
        if ($path -ceq '/api/info') {
            if ($run.variant -eq 'version') { return @{version='wrong'} }
            return @{version='2.4.3'}
        }
        $base="/api/session/$sid"
        if ($path -ceq $base) {
            $s=$script:profile.Clone()
            switch ($run.variant) {
                'absent' { return @{data=$null} }
                'owner' { $s.metadata=@{wslDialogOwner='wrong';wslDialogProject='demo'} }
                'title' { $s.title='different' }
                'project' { $s.metadata=@{wslDialogOwner=$verify.key;wslDialogProject='other'} }
                'directory' { $s.location=@{directory='/root/zephyr'} }
                'permissions' { $s.permissions=@(@{effect='allow'}) }
            }
            return @{data=$s}
        }
        if ($path -ceq "$base/message?limit=16&order=asc") {
            $user=@{id='msg_'+$read.key;type='user';text=$read.text;sessionID=$sid;files=@()}
            $rows=@($user)
            switch ($run.variant) {
                'empty' { return @{data=@();cursor=@{}} }
                'timeout' { throw 'Timeout' }
                'id' { $user.id='msg_other' }
                'session' { $user.sessionID='ses_other' }
                'text' { $user.text='编译' }
                'type' { $user.type='assistant' }
                'files' { $user.files=@('other') }
                'skills' { $user.skills=@('other') }
                'agents' { $user.agents=@('other') }
                'metadata' { $user.metadata=@{other=$true} }
                'prior' { $rows=@(@{id='msg_prev';type='idle'},$user) }
                'extra' { $rows+=@{id='msg_extra';type='user';text='other'} }
                {$_ -match '^(failed|interrupted)'} {
                    $rows+=@{id='msg_end';type='idle';outcome=$run.variant.Split('-')[0]}
                    if ($_ -like '*-same') { $rows+=@{id='msg_extra';type='user';text='other'} }
                }
                'done' {
                    $rows+=@{id='msg_answer';type='assistant';agent='build';content=@();time=@{created=1}}
                    $rows+=@{id='msg_end';type='idle';outcome='succeeded'}
                }
            }
            return @{data=$rows;cursor=@{previous='prev';next='more'}}
        }
        if ($path -ceq "$base/message?limit=16&cursor=more") {
            if ($run.variant -like '*-next') {
                return @{data=@(@{id='msg_extra';type='user';text='other'});cursor=@{previous='p2';next='n2'}}
            }
            return @{data=@();cursor=@{}}
        }
        if ($path -ceq "$base/message/msg_answer") {
            return @{data=@{id='msg_answer';type='assistant';agent='build';time=@{created=1;completed=2};finish='stop';content=@(@{type='text';text='answer'})}}
        }
        if ($path -ceq "$base/form") { return @{data=@()} }
        if ($path -ceq "$base/permission") {
            if ($run.variant -ceq 'pending') { return @{data=@(@{id='pending'})} }
            return @{data=@()}
        }
        if ($path -ceq '/api/session/active') { return @{data=@{$sid=@{type='running'}}} }
        throw "Unexpected verification request $path"
    }
    $expected=@{pending='PendingPermission';running='Running';done='Succeeded';failed='TurnFailed';interrupted='TurnFailed'}
    $cases=@('version','absent','owner','title','project','directory','permissions','empty','timeout','id','session',
        'text','type','files','skills','agents','metadata','prior','extra','pending','running','done','failed','interrupted',
        'failed-same','failed-next','interrupted-same','interrupted-next')
    foreach ($case in $cases) {
        $run=@{target=$resolved;timer=$timer;variant=$case;requests=[Collections.Generic.List[string]]::new()}
        $result=$null
        try { $result=Invoke-Dialogue $run $verify } catch { if ($expected.Contains($case)) { throw } }
        Must ($run.requests.Count -gt 0 -and !($run.requests -cnotmatch '^GET ') -and !$run.promptAttempted -and !$run.attempted) "Mutation: $case"
        if ($expected.Contains($case)) {
            Must ($run.accepted -and $result.verified -and $result.remoteSessionID -ceq $sid -and $result.status -ceq $expected[$case]) "Unverified: $case"
            if ($case -eq 'done') { Must ($result.text -ceq 'answer') 'Missing detail text' }
        } else {
            Must (!$run.accepted -and $null -eq $result -and !($run.requests -match '/permission$')) "False acceptance: $case"
        }
        if ($case -match '^(failed|interrupted)') {
            $status=if ($expected.Contains($case)) { 'TurnFailed' } else { 'UnexpectedTranscript' }
            Expect-Failure $status { Invoke-Dialogue $run $read }
        }
    }
    Write-Output "Recovery GET fixtures: $($cases.Count) passed"
}

function Test-PageBudget($q) {
    function Invoke-BridgeHttp($run,$method,$path) {
        if ($method -cne 'GET' -or $path -cnotmatch '/message\?limit=(\d+)&(.+)$') { throw 'Unexpected fixture request' }
        $limit=[int]$Matches[1]
        $expected=if ($run.offset) { 'cursor=n'+$run.offset } else { 'order=asc' }
        Must ($Matches[2] -ceq $expected) 'Size retry advanced cursor'
        $run.calls++
        if ($run.offset -eq $run.sizes.Count) { return @{data=@();cursor=@{}} }
        $end=[Math]::Min($run.offset+$limit,$run.sizes.Count)
        $bytes=0
        $rows=@(for ($n=$run.offset+1;$n -le $end;$n++) {
            $bytes+=$run.sizes[$n-1]
            if ($bytes -gt 1MB) {
                $run.overflows+=$run.offset
                throw 'ResponseTooLarge'
            }
            if ($n -eq 1) { @{id='msg_'+$q.key;type='user';text=$q.text} }
            else { @{id="msg_$n";type='assistant';agent='build';content=@()} }
        })
        $run.offset=$end
        return @{data=$rows;cursor=@{previous="p$end";next="n$end"}}
    }
    $sizes=@(1KB)*65
    $sizes[1]=$sizes[2]=600KB
    $run=@{sizes=$sizes;offset=0;calls=0;overflows=@()}
    $sample=Read-TurnSample $run $q
    Must ($sample.anchored -and $run.offset -eq 65 -and $run.calls -le 20) 'Mixed-width scan failed to recover'
    Write-Output "Mixed-width scan: $($run.offset) rows in $($run.calls) list GETs"
    foreach ($recovery in $false,$true) {
        $run=@{sizes=@(600KB)*8+@(1KB)*112;offset=0;calls=0;overflows=@();accepted=!$recovery}
        $sample=Read-TurnSample $run $q -Verify:$recovery
        Must ($sample.anchored -and $run.offset -eq 120 -and $run.calls -le 33) 'Wide prefix prevented recovery'
        Must (!$recovery -or $run.anchored) 'Missing verification anchor'
        Write-Output "Wide prefix (verify=$recovery): $($run.offset) rows in $($run.calls) list GETs"
        # Five initial overflows, successful growth back to 16, then four more
        # overflows at the next wide cluster: no ninth retry at that cursor.
        $run=@{sizes=@(600KB)*4+@(1KB)*30+@(600KB)*16;offset=0;calls=0;overflows=@();accepted=!$recovery}
        Expect-Failure ScanLimit { Read-TurnSample $run $q -Verify:$recovery }
        Must ($run.overflows.Count -eq 9 -and $run.offset -eq 34 -and $run.calls -eq 21) 'Overflow retry budget reset'
    }
    foreach ($width in 1,4,16) {
        $run=@{sizes=@(1MB/$width)*(32*$width);offset=0;calls=0;overflows=@()}
        $sample=Read-TurnSample $run $q
        $retries=if ($width -eq 16) { 0 } else { 4+[Math]::Log2(16/$width) }
        Must ($sample.anchored -and $sample.expensive -and $run.calls -eq (33+$retries)) 'Unexpected scan budget'
        if ($width -eq 1) { Must (($run.overflows -join ',') -eq '0,0,0,0,2,6,14,30') 'Missing probe backoff' }
    }
    $run=@{sizes=@(600KB)*33;offset=0;calls=0;overflows=@()}
    Expect-Failure ScanLimit { Read-TurnSample $run $q }
    Must ($run.calls -eq 41 -and $run.offset -eq 33) 'Unbounded pagination'
    $run=@{sizes=@(2MB);offset=0;calls=0;overflows=@()}
    Expect-Failure ResponseTooLarge { Read-TurnSample $run $q }
    Must ($run.calls -eq 5) 'Single-row overflow retried'
}
Test-PageBudget $q

# No connection code is loaded; the only filesystem write is this disposable fixture.
$tempRoot=[IO.Path]::GetTempPath()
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
        Test-BridgeVersions $timer $resolved $project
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
        Test-Recovery $read $resolved $timer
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
