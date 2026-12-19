. "$PSScriptRoot/result.ps1"
. "$PSScriptRoot/projects.ps1"
function Invoke-BridgeHttp($run, $method, $path, $body) {
    # Do not let a subsequent transcript/blocker probe mask a project read auth rejection.
    if ($run.projectAuthFailure) { throw $run.projectAuthFailure }
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($method), $path)
    try {
        if ($null -ne $body) {
            $request.Content = [Net.Http.StringContent]::new(($body | ConvertTo-Json -Compress -Depth 8), [Text.Encoding]::UTF8, 'application/json')
        }
        $response = $run.client.SendAsync($request, $run.timer.Token).GetAwaiter().GetResult()
        try {
            if (!$response.IsSuccessStatusCode) {
                $code=[int]$response.StatusCode
                if ($run.target.id) {
                    if ($code -in @(401,403)) {
                        $status=if ($code -eq 401) { 'ProjectUnauthorized' } else { 'ProjectForbidden' }
                        if ($run.accepted) { $run.projectAuthFailure=$status }
                        throw $status
                    }
                    if ($code -in @(502,503,504)) { throw 'ProjectOffline' }
                    if ($code -in @(404,410) -and $run.accepted -and $method -ceq 'GET' -and
                        $path -cmatch '\A/api/session/ses_[0-9a-f]{64}\z') { throw 'ProfileMismatch' }
                }
                # Only a pinned conflict for THIS message proves the submitted ID was rejected.
                # A generic HTTP error (even a 4xx) does not establish queue state.
                if ($method -ceq 'POST' -and $run.promptAttempted -and $code -eq 409) {
                    $str=$response.Content.ReadAsStringAsync($run.timer.Token).GetAwaiter().GetResult()
                    $problem=ConvertFrom-Json -InputObject $str -AsHashtable -Depth 8 -DateKind String -ErrorAction Stop
                    if ((Test-WireString $problem._tag 'ConflictError') -and (Test-WireString $problem.resource $body.id)) { throw 'PromptRejected' }
                }
                throw 'TransportError'
            }
            $str = $response.Content.ReadAsStringAsync($run.timer.Token).GetAwaiter().GetResult()
            return ConvertFrom-Json -InputObject $str -AsHashtable -NoEnumerate:($path -ceq '/api/info') -Depth 64 -DateKind String -ErrorAction Stop
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Assert-Task($q) {
    if ($q -isnot [Collections.IDictionary]) { throw 'InvalidInput' }
    $keys=@('key','text','title')
    if ($q.psbase.Keys -ccontains 'mode') {
        if (!((Test-WireString $q.mode 'read') -or (Test-WireString $q.mode 'verify')) -or !(Test-ReceiptProof $q)) { throw 'InvalidInput' }
        $keys+=@('mode','proof')
    }
    if ($q.psbase.Keys -ccontains 'target') {
        if (!(Test-ProjectTarget $q.target)) { throw 'InvalidInput' }
        $keys+='target'
    }
    if (!(Test-BridgeKeys $q $keys) -or
        $q.title -isnot [string] -or [string]::IsNullOrWhiteSpace($q.title) -or $q.title -cne $q.title.Trim() -or
        $q.title -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]' -or [Text.Encoding]::UTF8.GetByteCount($q.title) -gt 160 -or
        $q.key -isnot [string] -or $q.key -cnotmatch '\A[0-9a-f]{64}\z' -or
        $q.text -isnot [string] -or [string]::IsNullOrWhiteSpace($q.text) -or
        [Text.Encoding]::UTF8.GetByteCount($q.text) -gt 4096) { throw 'InvalidInput' }
}

function Test-WireString($value, [string]$expected) {
    return ($value -is [string] -and [string]::Equals($value,$expected,[StringComparison]::Ordinal))
}

function Confirm-Profile($s, $id, $title, $target, [switch]$AfterSend) {
    if ($s -isnot [System.Collections.IDictionary] -or !(Test-WireString $s.id $id) -or !(Test-WireString $s.title $title) -or
        !(Test-WireString $s.agent 'build') -or !(Test-BridgeKeys $s.location @('directory')) -or
        !(Test-WireString $s.location.directory $target.directory) -or
        $null -ne $s.parentID -or $null -ne $s.fork -or $null -ne $s.model -or
        !(Test-WireString $s.metadata.wslDialogOwner $id.Substring(4)) -or $null -ne $s.revert -or $null -ne $s.time.archived -or
        (!$AfterSend -and ($null -ne $s.time.busy -or $null -ne $s.time.idle))) { throw 'ProfileMismatch' }
    if ($target.id) {
        if (!(Test-BridgeKeys $s.metadata @('wslDialogOwner','wslDialogProject')) -or
            !(Test-WireString $s.metadata.wslDialogProject $target.id) -or $null -ne $s.permissions) { throw 'ProfileMismatch' }
        return
    }
    if (!(Test-BridgeKeys $s.metadata @('wslDialogOwner')) -or $s.permissions -isnot [array] -or $s.permissions.Count -ne 1) { throw 'ProfileMismatch' }
    $rule = $s.permissions[0]
    if ($rule -isnot [System.Collections.IDictionary] -or $rule.Count -ne 3 -or !(Test-WireString $rule.action '*') -or
        !(Test-WireString $rule.resource '*') -or !(Test-WireString $rule.effect 'deny')) { throw 'ProfileMismatch' }
}

function Invoke-Dialogue($run, $q) {
    $id = 'ses_' + $q.key; $mid = 'msg_' + $q.key; $title = $q.title
    $base = "/api/session/$id"
    $info=Invoke-BridgeHttp $run GET '/api/info'
    if ($info -isnot [Collections.IDictionary] -or $info['version'] -isnot [string] -or
        $info['version'] -cnotmatch '\A2\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z') { throw 'VersionMismatch' }
    if (Test-WireString $q.mode 'read') {
        $run.accepted=$true # private pipe, validated by same-parent Windows bridge before spawn
        return Read-DialogueResult $run $q
    }
    if (Test-WireString $q.mode 'verify') {
        # Unlike read, neither the local proof nor a matching session proves delivery.
        $run.anchored=$false
        $result=Read-DialogueResult $run $q -Verify
        if (!$run.anchored) { throw 'DispatchUnconfirmed' }
        $run.timer.Token.ThrowIfCancellationRequested()
        $run.accepted=$true
        $result.verified=$true
        return $result
    }
    if ($null -ne $q.mode) { throw 'InvalidInput' }
    $create = @{id=$id; title=$title; agent='build'; metadata=@{wslDialogOwner=$q.key}}
    if ($run.target.id) {
        $create.location=@{directory=$run.target.directory}
        $create.metadata.wslDialogProject=$run.target.id
    } else { $create.permissions=@(@{action='*'; resource='*'; effect='deny'}) }
    $run.attempted = $true # A lost create response does not prove no session was created.
    $s = (Invoke-BridgeHttp $run POST '/api/session' $create).data
    Confirm-Profile $s $id $title $run.target
    if ((Read-MessagePage $run $base $null 1).data.Count) { throw 'ExistingTurn' }
    $inbox = (Invoke-BridgeHttp $run GET "$base/inbox").data
    if ($inbox -isnot [array] -or $inbox.Count) { throw 'ExistingTurn' }
    $s = (Invoke-BridgeHttp $run GET $base).data
    Confirm-Profile $s $id $title $run.target
    $run.promptAttempted=$true # From here a lost/malformed receipt cannot prove non-acceptance.
    $receipt = (Invoke-BridgeHttp $run POST "$base/prompt" @{id=$mid; text=$q.text; delivery='steer'}).data
    if ($receipt -isnot [Collections.IDictionary] -or !(Test-WireString $receipt.id $mid) -or !(Test-WireString $receipt.sessionID $id) -or
        !(Test-WireString $receipt.type 'user') -or !(Test-WireString $receipt.delivery 'steer') -or $receipt.payload -isnot [Collections.IDictionary] -or
        !(Test-WireString $receipt.payload.text $q.text) -or $receipt.payload.files.Count -or $receipt.payload.skills.Count -or $receipt.payload.agents.Count -or
        $null -ne $receipt.payload.metadata) { throw 'InvalidReceipt' }
    $run.accepted=$true
    return @{status='Submitted';remoteSessionID=$id}
}

function Get-WireFailure($e) {
    $cause = $e.GetBaseException()
    if ($cause -is [OperationCanceledException] -or $cause -is [TimeoutException]) { return 'Timeout' }
    if ($cause -is [Net.Http.HttpRequestException] -and $cause.HttpRequestError -eq [Net.Http.HttpRequestError]::ConfigurationLimitExceeded) { return 'ResponseTooLarge' }
    if ([Array]::IndexOf(@('InvalidInput','VersionMismatch','ProfileMismatch','ProjectUnavailable','ProjectOffline','ProjectCredentialUnavailable','ProjectUnauthorized','ProjectForbidden','ExistingTurn','InvalidReceipt','UnexpectedTranscript','TurnFailed','NoConfirmedText','PromptRejected','NoBoundedText','Timeout','ScanLimit','ResponseTooLarge'),$cause.Message) -ge 0) { return $cause.Message }
    return 'TransportError'
}

function Get-DispatchFailure($run,$e) {
    $status=Get-WireFailure $e
    if ($run.promptAttempted -and !$run.accepted -and $status -cne 'PromptRejected') { return 'DispatchUnconfirmed' }
    if ($run.target.id -and $status -ceq 'TransportError') {
        for ($cause=$e; $null -ne $cause; $cause=$cause.InnerException) {
            if ($cause -is [Net.Http.HttpRequestException] -and $cause.HttpRequestError -in @('ConnectionError','ResponseEnded')) { return 'ProjectOffline' }
        }
    }
    if ($run.accepted -and $status -in @('Timeout','TransportError')) { return 'AcceptedUnconfirmed' }
    return $status
}
