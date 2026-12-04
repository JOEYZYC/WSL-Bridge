function Test-BridgeKeys($value, [string[]]$keys) {
    if ($value -isnot [Collections.IDictionary] -or $value.psbase.Count -ne $keys.Count) { return $false }
    $actual=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($key in $value.psbase.Keys) { if ($key -isnot [string] -or !$actual.Add($key)) { return $false } }
    return $actual.SetEquals($keys)
}

function Test-ProjectID($value) {
    return ($value -is [string] -and $value -cmatch '\A[a-z][a-z0-9-]{0,31}\z')
}

function Test-ProjectDirectory($value) {
    if ($value -isnot [string] -or !$value.StartsWith('/',[StringComparison]::Ordinal) -or
        $value -cmatch '[\\\p{Cc}\p{Zl}\p{Zp}]') { return $false }
    try { $null=[Text.UTF8Encoding]::new($false,$true).GetByteCount($value) } catch { return $false }
    foreach ($part in $value.Substring(1).Split('/')) {
        if (!$part.Length -or (Test-WireString $part '.') -or (Test-WireString $part '..')) { return $false }
    }
    return $true
}

function Test-ProjectRoute($distroName,$port,$directory) {
    # Match the connection Host grammar. The text endpoint remains reserved in both directions.
    if ($distroName -isnot [string] -or $distroName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z' -or
        !($port -ge 1 -and $port -le 65535 -and $port -eq [Math]::Truncate($port))) { return $false }
    if (($port -eq 17861 -or [string]::Equals($distroName,'Ubuntu-24_04',[StringComparison]::OrdinalIgnoreCase)) -and
        !($port -eq 17861 -and (Test-WireString $distroName 'Ubuntu-24_04'))) { return $false }
    return (Test-ProjectDirectory $directory)
}

function Test-ProjectTarget($target) {
    return ((Test-BridgeKeys $target @('id','distroName','port','directory')) -and (Test-ProjectID $target.id) -and
        ($target.port -is [long] -or $target.port -is [int]) -and (Test-ProjectRoute $target.distroName $target.port $target.directory))
}

function Resolve-BridgeTarget($q, [string]$registry = "$PSScriptRoot/projects.json") {
    if ($q.psbase.Keys -cnotcontains 'target') { return @{distroName='Ubuntu-24_04';port=17861;directory='/root'} }
    $target=$q.target
    try {
        # Strict JSON without duplicate object keys (the registry only permits tuples).
        $stream=[IO.File]::OpenRead($registry)
        try {
            $buf=[byte[]]::new(16385); $size=0
            while ($size -lt $buf.Length) {
                $n=$stream.Read($buf,$size,$buf.Length-$size)
                if (!$n) { break }; $size+=$n
            }
        } finally { $stream.Dispose() }
        if (!$size -or $size -eq $buf.Length) { throw 'ProjectUnavailable' }
        $json=[Text.Json.JsonDocument]::Parse([Text.UTF8Encoding]::new($false,$true).GetString($buf,0,$size))
        try {
            if ($json.RootElement.ValueKind -ne 'Array' -or $json.RootElement.GetArrayLength() -gt 32) { throw 'ProjectUnavailable' }
            $ids=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $ports=[Collections.Generic.Dictionary[int,string]]::new()
            $distros=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
            $match=$null
            foreach ($row in $json.RootElement.EnumerateArray()) {
                if ($row.ValueKind -ne 'Array' -or $row.GetArrayLength() -ne 4) { throw 'ProjectUnavailable' }
                $id=$row[0].GetString(); $distroName=$row[1].GetString(); $port=$row[2].GetDouble(); $directory=$row[3].GetString()
                if (!(Test-ProjectID $id) -or !$ids.Add($id) -or !(Test-ProjectRoute $distroName $port $directory)) { throw 'ProjectUnavailable' }
                $port=[int]$port
                $prior=$distros[$distroName]
                if (($prior -and (!(Test-WireString $prior.distroName $distroName) -or $prior.port -ne $port)) -or
                    ($ports.ContainsKey($port) -and !(Test-WireString $ports[$port] $distroName))) { throw 'ProjectUnavailable' }
                $route=@{id=$id;distroName=$distroName;port=$port;directory=$directory}
                $ports[$port]=$distroName; $distros[$distroName]=$route
                if (Test-WireString $id $target.id) { $match=$route }
            }
            if ($null -eq $match -or $match.port -ne $target.port -or !(Test-WireString $match.distroName $target.distroName) -or
                !(Test-WireString $match.directory $target.directory)) { throw 'ProjectUnavailable' }
            return $match
        } finally { $json.Dispose() }
    } catch { throw 'ProjectUnavailable' }
}
