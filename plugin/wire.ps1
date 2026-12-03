. "$PSScriptRoot/result.ps1"
function Invoke-BridgeHttp($run, $method, $path, $body) {
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($method), $path)
    try {
        if ($null -ne $body) {
            $request.Content = [Net.Http.StringContent]::new(($body | ConvertTo-Json -Compress -Depth 8), [Text.Encoding]::UTF8, 'application/json')
        }
        $response = $run.client.SendAsync($request, $run.timer.Token).GetAwaiter().GetResult()
        try {
            if (!$response.IsSuccessStatusCode) {
                # Only a pinned conflict for THIS message proves the submitted ID was rejected.
                # A generic HTTP error (even a 4xx) does not establish queue state.
                if ($method -ceq 'POST' -and $run.promptAttempted -and [int]$response.StatusCode -eq 409) {
                    $str=$response.Content.ReadAsStringAsync($run.timer.Token).GetAwaiter().GetResult()
                    $problem=ConvertFrom-Json -InputObject $str -AsHashtable -Depth 8 -DateKind String -ErrorAction Stop
                    if ((Test-WireString $problem._tag 'ConflictError') -and (Test-WireString $problem.resource $body.id)) { throw 'PromptRejected' }
                }
                throw 'TransportError'
            }
            $str = $response.Content.ReadAsStringAsync($run.timer.Token).GetAwaiter().GetResult()
            return ConvertFrom-Json -InputObject $str -AsHashtable -Depth 64 -DateKind String -ErrorAction Stop
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Assert-Task($q) {
    if ($q -isnot [System.Collections.IDictionary] -or
        !($q.Count -eq 3 -or ($q.Count -eq 5 -and (Test-WireString $q.mode 'read') -and (Test-ReceiptProof $q))) -or
        $q.title -isnot [string] -or [string]::IsNullOrWhiteSpace($q.title) -or $q.title -cne $q.title.Trim() -or
        $q.title -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]' -or [Text.Encoding]::UTF8.GetByteCount($q.title) -gt 160 -or
        $q.key -isnot [string] -or $q.key -cnotmatch '\A[0-9a-f]{64}\z' -or
        $q.text -isnot [string] -or [string]::IsNullOrWhiteSpace($q.text) -or
        [Text.Encoding]::UTF8.GetByteCount($q.text) -gt 4096) { throw 'InvalidInput' }
}

function Test-WireString($value, [string]$expected) {
    return ($value -is [string] -and [string]::Equals($value,$expected,[StringComparison]::Ordinal))
}

function Confirm-Profile($s, $id, $title, [switch]$AfterSend) {
    if ($s -isnot [System.Collections.IDictionary] -or !(Test-WireString $s.id $id) -or !(Test-WireString $s.title $title) -or
        !(Test-WireString $s.agent 'build') -or $s.location -isnot [System.Collections.IDictionary] -or
        !(Test-WireString $s.location.directory '/root') -or $s.location.Count -ne 1 -or
        $null -ne $s.parentID -or $null -ne $s.fork -or $null -ne $s.model -or
        $s.metadata -isnot [Collections.IDictionary] -or $s.metadata.Count -ne 1 -or !(Test-WireString $s.metadata.wslDialogOwner $id.Substring(4)) -or
        $null -ne $s.revert -or $null -ne $s.time.archived -or (!$AfterSend -and ($null -ne $s.time.busy -or $null -ne $s.time.idle)) -or
        $s.permissions -isnot [array] -or $s.permissions.Count -ne 1) { throw 'ProfileMismatch' }
    $rule = $s.permissions[0]
    if ($rule -isnot [System.Collections.IDictionary] -or $rule.Count -ne 3 -or !(Test-WireString $rule.action '*') -or
        !(Test-WireString $rule.resource '*') -or !(Test-WireString $rule.effect 'deny')) { throw 'ProfileMismatch' }
}

function Invoke-Dialogue($run, $q) {
    Assert-Task $q
    $id = 'ses_' + $q.key; $mid = 'msg_' + $q.key; $title = $q.title
    $base = "/api/session/$id"
    if (!(Test-WireString (Invoke-BridgeHttp $run GET '/api/info').version '2.4.3')) { throw 'VersionMismatch' }
    if (Test-WireString $q.mode 'read') {
        $run.accepted=$true # private pipe, validated by same-parent Windows bridge before spawn
        return Read-DialogueResult $run $q
    }
    $create = @{id=$id; title=$title; agent='build'; metadata=@{wslDialogOwner=$q.key}; permissions=@(@{action='*'; resource='*'; effect='deny'})}
    $run.attempted = $true # A lost create response does not prove no session was created.
    $s = (Invoke-BridgeHttp $run POST '/api/session' $create).data
    Confirm-Profile $s $id $title
    if ((Read-MessagePage $run $base $null 1).data.Count) { throw 'ExistingTurn' }
    $inbox = (Invoke-BridgeHttp $run GET "$base/inbox").data
    if ($inbox -isnot [array] -or $inbox.Count) { throw 'ExistingTurn' }
    $s = (Invoke-BridgeHttp $run GET $base).data
    Confirm-Profile $s $id $title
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
    if ([Array]::IndexOf(@('InvalidInput','VersionMismatch','ProfileMismatch','ExistingTurn','InvalidReceipt','UnexpectedTranscript','TurnFailed','NoConfirmedText','PromptRejected','NoBoundedText','Timeout','ScanLimit','ResponseTooLarge'),$cause.Message) -ge 0) { return $cause.Message }
    return 'TransportError'
}
