# Internal to wire.ps1. No endpoint, session ID, cursor or route comes from a tool argument.
function Test-ReceiptProof($q) {
    # A bare remote ID is not a read capability, even at the private pipe boundary.
    if ($q.proof -isnot [string] -or $q.proof.Length -gt 4096) { return $false }
    try { $fields=ConvertFrom-Json -InputObject $q.proof -NoEnumerate -Depth 2 -DateKind String -ErrorAction Stop } catch { return $false }
    if ($fields -isnot [array] -or $fields.Count -ne 4 -or !(Test-WireString $fields[0] 'wsl-remote:v1')) { return $false }
    foreach ($field in $fields[1..3]) { if ($field -isnot [string] -or !$field.Length) { return $false } }
    $key = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($q.proof)))
    return (Test-WireString $q.key $key)
}

function Read-MessagePage($run, $base, $next, $limit) {
    $query = if ($null -eq $next) { 'order=asc' } else { 'cursor=' + [Uri]::EscapeDataString($next) }
    $page = Invoke-BridgeHttp $run GET "$base/message?limit=$limit&$query"
    if ($page -isnot [Collections.IDictionary] -or $page.data -isnot [array] -or $page.data.Count -gt $limit -or
        $page.cursor -isnot [Collections.IDictionary]) { throw 'UnexpectedTranscript' }
    # 2.4.3 issues BOTH opaque base64url links on EVERY nonempty page, including the last.
    if (!$page.data.Count) {
        # The stock JSON serializer emits both absent links as explicit nulls.
        # Preserve the empty-map form too, but never mistake a missing or extra key for a null link.
        if ($page.cursor.psbase.Count) {
            $keys=$page.cursor.psbase.Keys
            if ($page.cursor.psbase.Count -ne 2 -or $keys -cnotcontains 'previous' -or $keys -cnotcontains 'next' -or
                $null -ne $page.cursor['previous'] -or $null -ne $page.cursor['next']) { throw 'UnexpectedTranscript' }
        }
    } else {
        if ($page.cursor.psbase.Count -ne 2) { throw 'UnexpectedTranscript' }
        foreach ($name in 'previous','next') {
            if ($page.cursor[$name] -isnot [string] -or $page.cursor[$name] -cnotmatch '\A[A-Za-z0-9_-]{1,2048}\z') { throw 'UnexpectedTranscript' }
        }
        if (Test-WireString $page.cursor.previous $page.cursor.next) { throw 'UnexpectedTranscript' }
    }
    return $page
}

function Assert-WireAssistant($m) {
    if ($m -isnot [Collections.IDictionary] -or !(Test-WireString $m.type 'assistant') -or
        !(Test-WireString $m.agent 'build') -or $m.content -isnot [array]) { throw 'UnexpectedTranscript' }
    foreach ($part in $m.content) {
        if ($part -isnot [Collections.IDictionary] -or $part.type -isnot [string] -or
            $part.type -cnotin @('text','tool','reasoning')) { throw 'UnexpectedTranscript' }
    }
}

function Read-TurnSample($run, $q, [switch]$Verify) {
    $sid = 'ses_'+$q.key; $mid = 'msg_'+$q.key; $base = "/api/session/$sid"
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $links = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $started = $false; $boundary = $true; $idle = $false; $lastID = $null; $created = $null; $next = $null; $limit = 16
    $lengthStep=$false; $failed=$false
    # 33 valid pages including the terminator + 8 overflow retries = 41 list GETs.
    # Only actual overflows spend retry budget, not successful growth.
    $retriesLeft=8; $probe=$false; $streak=0; $threshold=2
    for ($i=0; $i -lt 33;) {
        try { $page = Read-MessagePage $run $base $next $limit } catch {
            # A wide tool row may overflow the 1 MiB HTTP cap even with a short answer.
            # Retry this cursor. Back off only when a speculative doubling failed.
            if ((Get-WireFailure $_.Exception) -ceq 'ResponseTooLarge' -and $limit -gt 1) {
                if (!$retriesLeft) { throw 'ScanLimit' }
                $retriesLeft--
                if ($probe) { $threshold*=2 }
                $probe=$false; $streak=0; $limit=[int]($limit/2)
                continue
            }
            throw
        }
        if (!$page.data.Count) {
            if ($Verify -and !$started) { throw 'DispatchUnconfirmed' }
            if ($failed) { throw 'TurnFailed' } # Only after proving no rows follow idle.
            if (!$idle) { return @{anchored=$started;expensive=($i -ge 4)} }
            # List pages are not a snapshot: an earlier page can contain the streaming
            # version of the same row that was completed before the next page's idle.
            $unknown=@{status='AcceptedUnconfirmed';remoteSessionID=$sid}
            if ($null -eq $lastID) { return $unknown }
            if ($lastID -cnotmatch '\Amsg_[A-Za-z0-9_-]{1,252}\z' -or
                !($created -is [long] -or $created -is [int])) { throw 'UnexpectedTranscript' }
            $detail=Invoke-BridgeHttp $run GET "$base/message/$lastID"
            if ($null -eq $detail.data) { return $unknown }
            $last=$detail.data
            Assert-WireAssistant $last
            if (!(Test-WireString $last.id $lastID) -or
                !($last.time.created -is [long] -or $last.time.created -is [int]) -or
                $last.time.created -ne $created) { throw 'UnexpectedTranscript' }
            if ($null -ne $last.error -or $null -eq $last.time.completed -or $null -eq $last.finish) { return $unknown }
            if (!($last.time.completed -is [long] -or $last.time.completed -is [int]) -or
                $last.time.completed -lt $created -or $last.finish -isnot [string]) { throw 'UnexpectedTranscript' }
            if (!(Test-WireString $last.finish 'stop') -and !(Test-WireString $last.finish 'tool-calls')) { throw 'NoConfirmedText' }
            $buffer = [Text.StringBuilder]::new()
            $lastTool=-1
            for ($j=0;$j -lt $last.content.Count;$j++) { if (Test-WireString $last.content[$j].type 'tool') { $lastTool=$j } }
            for ($j=0;$j -lt $last.content.Count;$j++) {
                $part=$last.content[$j]
                if (!(Test-WireString $part.type 'text')) { continue }
                if ($part.text -isnot [string]) { throw 'UnexpectedTranscript' }
                # Pinned timeline/commentary.ts: explicit phase wins over tool order.
                # Unlike its UI fallback, never promote commentary merely to show something.
                if ($null -ne $part.native -and $part.native -isnot [Collections.IDictionary]) { throw 'UnexpectedTranscript' }
                if ($null -ne $part.native -and $part.native.Contains('phase')) {
                    if (Test-WireString $part.native.phase 'commentary') { continue }
                    if (!(Test-WireString $part.native.phase 'final_answer')) { throw 'NoConfirmedText' }
                } elseif ($j -lt $lastTool) { continue }
                if ($buffer.Length + $part.text.Length -gt 16384) { throw 'NoBoundedText' }
                $null = $buffer.Append($part.text)
            }
            $text = $buffer.ToString()
            if (!$text.Length) { throw 'NoConfirmedText' }
            if ([Text.Encoding]::UTF8.GetByteCount($text) -gt 16384 -or ($text.Split("`n")).Length -gt 1000) { throw 'NoBoundedText' }
            return @{status='Succeeded';remoteSessionID=$sid;text=$text}
        }
        foreach ($name in 'previous','next') { if (!$links.Add($page.cursor[$name])) { throw 'UnexpectedTranscript' } }
        foreach ($m in $page.data) {
            if ($m -isnot [Collections.IDictionary] -or $m.id -isnot [string] -or !$m.id.StartsWith('msg_', [StringComparison]::Ordinal) -or
                $m.id.Length -gt 256 -or !$ids.Add($m.id) -or $m.type -isnot [string]) { throw 'UnexpectedTranscript' }
            if (!$started) {
                # Before dispatch this session had no messages. For recovery, never
                # skip earlier turns or infer acceptance from session activity alone.
                if ($Verify) {
                    if (!(Test-WireString $m.id $mid) -or $null -ne $m.metadata -or
                        ($null -ne $m.sessionID -and !(Test-WireString $m.sessionID $sid)) -or
                        ($null -ne $m.delivery -and !(Test-WireString $m.delivery 'steer'))) { throw 'UnexpectedTranscript' }
                    foreach ($name in 'files','skills','agents') {
                        if ($null -ne $m[$name] -and $m[$name] -isnot [array]) { throw 'UnexpectedTranscript' }
                    }
                }
                if (!(Test-WireString $m.id $mid)) { $boundary = Test-WireString $m.type 'idle'; continue }
                if (!$boundary -or !(Test-WireString $m.type 'user') -or !(Test-WireString $m.text $q.text) -or
                    $m.files.Count -or $m.skills.Count -or $m.agents.Count) { throw 'UnexpectedTranscript' }
                $started=$true
                if ($Verify) { $run.anchored=$true }
                continue
            }
            if ($idle) { throw 'UnexpectedTranscript' } # A send-only session should not have another turn.
            if (Test-WireString $m.type 'assistant') {
                Assert-WireAssistant $m
                $lastID=$m.id; $created=$m.time.created # never use a list-page text part for output
                $lengthStep=Test-WireString $m.finish 'length'
            } elseif ((Test-WireString $m.type 'synthetic') -and $lengthStep -and $null -eq $m.description -and $null -eq $m.metadata -and
                (Test-WireString $m.text 'Your last response hit the output token limit (stop reason: length). Do not apologize, recap, or repeat yourself. Break the remaining work into smaller pieces.')) {
                $lastID=$null; $lengthStep=$false # runner/llm.ts: only a later assistant may answer
            } elseif ((Test-WireString $m.type 'compaction') -and (Test-WireString $m.reason 'auto') -and
                ((Test-WireString $m.status 'completed') -or (Test-WireString $m.status 'running')) -and $null -eq $m.error) {
                $lastID=$null; $lengthStep=$false # discard any summary and pre-compaction output
            } elseif (Test-WireString $m.type 'idle') {
                $failed=(Test-WireString $m.outcome 'failed') -or (Test-WireString $m.outcome 'interrupted')
                if (!$failed -and (!(Test-WireString $m.outcome 'succeeded') -or $null -ne $m.error)) { throw 'UnexpectedTranscript' }
                $idle=$true
            } else { throw 'UnexpectedTranscript' }
        }
        $next=$page.cursor.next
        $i++
        if ($probe) { $threshold=2; $probe=$false }
        $streak++
        if ($limit -lt 16 -and $retriesLeft -gt 0 -and $streak -ge $threshold) {
            $limit*=2; $probe=$true; $streak=0
        }
    }
    throw 'ScanLimit'
}

function Read-Blocker($run,$sid) {
    $forms=(Invoke-BridgeHttp $run GET "/api/session/$sid/form").data
    $permissions=(Invoke-BridgeHttp $run GET "/api/session/$sid/permission").data
    if ($forms -isnot [array] -or $permissions -isnot [array]) { throw 'UnexpectedTranscript' }
    if ($forms.Count -or $permissions.Count) {
        $status = if (!$forms.Count) { 'PendingPermission' } elseif (!$permissions.Count) { 'PendingQuestion' } else { 'PendingQuestionAndPermission' }
        return @{status=$status;remoteSessionID=$sid}
    }
}

function Read-DialogueResult($run,$q,[switch]$Wait,[switch]$Verify) {
    $sid='ses_'+$q.key
    # GET only. Recovery must anchor the original user message before any blocker
    # or result can be returned; accepted receipts keep their blocker-first path.
    $clock=[Diagnostics.Stopwatch]::StartNew()
    for ($i=0; ; $i++) {
        $profile=(Invoke-BridgeHttp $run GET "/api/session/$sid").data
        Confirm-Profile $profile $sid $q.title $run.target -AfterSend
        if (!$Verify) {
            $pending=Read-Blocker $run $sid
            if ($pending) { return $pending }
        }
        $sampleError=$null
        try { $sample=Read-TurnSample $run $q -Verify:$Verify } catch {
            if ($Verify) {
                $status=Get-WireFailure $_.Exception
                if (!$run.anchored -or $status -cnotin @('TurnFailed','NoConfirmedText','NoBoundedText')) { throw }
                return @{status=$status;remoteSessionID=$sid}
            }
            $sampleError=$_.Exception
        }
        if ($Verify -and $sample.status) { return $sample }
        $pending=Read-Blocker $run $sid
        $run.timer.Token.ThrowIfCancellationRequested()
        if ($pending) { return $pending }
        if ($sampleError) { throw $sampleError }
        if ($sample.status) { return $sample }
        if (!$Wait -or $sample.expensive -or $i -ge 15 -or $clock.Elapsed.TotalSeconds -ge 45) {
            if ($sample.anchored) {
                $active=(Invoke-BridgeHttp $run GET '/api/session/active').data
                if ($active -isnot [Collections.IDictionary]) { throw 'UnexpectedTranscript' }
                if ($active.Contains($sid) -and (Test-WireString $active[$sid].type 'running')) { return @{status='Running';remoteSessionID=$sid} }
            }
            return @{status='AcceptedUnconfirmed';remoteSessionID=$sid}
        }
        $null=$run.timer.Token.WaitHandle.WaitOne(3000)
        $run.timer.Token.ThrowIfCancellationRequested()
    }
}
