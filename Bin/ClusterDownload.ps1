[CmdletBinding()]
param(
    [string]$ManifestPath = '.\downloads.json',
    [string]$OutputPath = (Get-Location).Path,
    [ValidateRange(1, 65535)]
    [int]$DiscoveryPort = 47994,
    [ValidateSet('', 'Service', 'Worker', 'Merge')]
    [string]$InternalMode = '',
    [string]$ConfigPath,
    [int]$WorkerIndex = 0,
    [int]$MergeFileIndex = -1
)

$ErrorActionPreference = 'Stop'
$script:ClusterDiscoveryRevision = 4
$script:ClusterScriptPath = $PSCommandPath
$script:ChildOutputTasks = @{}
$script:ClusterLocalChunkCache = @{}

function ConvertTo-ClusterJsonBytes {
    param([Parameter(Mandatory = $true)]$Value)
    return ,([System.Text.Encoding]::UTF8.GetBytes(
        (ConvertTo-Json -InputObject $Value -Depth 12 -Compress)
    ))
}

function Write-ClusterJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )
    $temporaryPath = $Path + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    [System.IO.File]::WriteAllBytes($temporaryPath, (ConvertTo-ClusterJsonBytes $Value))
    if ([System.IO.File]::Exists($Path)) {
        [System.IO.File]::Delete($Path)
    }
    [System.IO.File]::Move($temporaryPath, $Path)
}

function Write-ClusterLog {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$NodeId,
        [Parameter(Mandatory = $true)][string]$Process,
        [Parameter(Mandatory = $true)][string]$Level,
        [Parameter(Mandatory = $true)][string]$Event,
        [string]$Message = '',
        [hashtable]$Data = @{}
    )
    $safeMessage = [regex]::Replace($Message, '(?i)https?://[^\s''"<>]+', '[url]')
    $record = [ordered]@{
        timestamp = [DateTime]::UtcNow.ToString('o')
        nodeId = $NodeId
        process = $Process
        level = $Level
        event = $Event
        message = $safeMessage
        data = $Data
    }
    [System.IO.File]::AppendAllText(
        $Path,
        ((ConvertTo-Json -InputObject $record -Depth 8 -Compress) + [Environment]::NewLine),
        (New-Object System.Text.UTF8Encoding($false))
    )
}

function Write-ClusterFailureReport {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$Process,
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$ReportName = 'failure.json',
        [int]$ExitCode = 1
    )
    if ($ReportName -notmatch '^failure(?:-[A-Za-z0-9_-]+)?\.json$') {
        throw "Invalid failure report name: $ReportName"
    }
    $reportPath = Join-Path $Config.RuntimePath $ReportName
    $safeMessage = [regex]::Replace($Message, '(?i)https?://[^\s''"<>]+', '[url]')
    Write-ClusterJsonFile -Path $reportPath -Value ([ordered]@{
        timestamp = [DateTime]::UtcNow.ToString('o')
        sessionHash = $Config.SessionHash
        nodeId = $Config.NodeId
        process = $Process
        exitCode = $ExitCode
        message = $safeMessage
        statusUrl = "http://$($Config.LocalIp):$($Config.Port)/status"
        logsUrl = "http://$($Config.LocalIp):$($Config.Port)/logs?tail=100"
        runtimePath = $Config.RuntimePath
    })
    return $reportPath
}

function Read-ClusterJsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    return ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText(
        $Path, [System.Text.Encoding]::UTF8
    ))
}

function ConvertTo-ClusterLiteral {
    param([Parameter(Mandatory = $true)][string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function Test-ClusterAdministrator {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-ClusterSourceInfo {
    param([Parameter(Mandatory = $true)][string]$Url)

    $request = [System.Net.HttpWebRequest]::Create([Uri]$Url)
    $request.Method = 'GET'
    $request.AddRange(0, 0)
    $request.AllowAutoRedirect = $true
    $request.AutomaticDecompression = [System.Net.DecompressionMethods]::None
    $request.Headers['Accept-Encoding'] = 'identity'
    $request.Timeout = 30000
    $request.ReadWriteTimeout = 30000
    $response = $null
    $stream = $null
    try {
        $response = $request.GetResponse()
        $contentRange = [string]$response.Headers['Content-Range']
        $match = [regex]::Match($contentRange, '^bytes 0-0/([0-9]+)$')
        if ([int]$response.StatusCode -ne 206 -or -not $match.Success) {
            throw "Source must support byte-range requests (HTTP 206 and Content-Range): $Url"
        }
        $stream = $response.GetResponseStream()
        $probe = $stream.ReadByte()
        if ($probe -lt 0) {
            throw "Source returned an empty range probe: $Url"
        }
        $etag = [string]$response.Headers['ETag']
        if ([string]::IsNullOrWhiteSpace($etag) -and
            $response.LastModified -gt [DateTime]::MinValue) {
            $etag = $response.LastModified.ToUniversalTime().ToString('R')
        }
        return [pscustomobject]@{
            Url = $response.ResponseUri.AbsoluteUri
            Length = [long]$match.Groups[1].Value
            ETag = $etag
        }
    }
    finally {
        if ($stream) { $stream.Dispose() }
        if ($response) { $response.Dispose() }
    }
}

function Get-ClusterSessionHash {
    param(
        [Parameter(Mandatory = $true)][string]$SessionId,
        [Parameter(Mandatory = $true)][int]$BlockSizeMiB,
        [Parameter(Mandatory = $true)][object[]]$Files
    )
    $identity = $SessionId + "`n" +
        "blockSizeMiB=$BlockSizeMiB`n" +
        (($Files | ForEach-Object {
            $_.name + "`t" + $_.sourceId + "`t" + $_.Length
        }) -join "`n")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString(
            $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))
        )).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Get-ClusterHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Get-ClusterChunkPath {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][int]$FileIndex,
        [Parameter(Mandatory = $true)][int]$ChunkIndex
    )
    return Join-Path $Config.CachePath ("f{0}_c{1}.part" -f $FileIndex, $ChunkIndex)
}

function Get-ClusterChunkMetaPath {
    param([Parameter(Mandatory = $true)][string]$ChunkPath)
    return $ChunkPath + '.json'
}

function Test-ClusterLocalChunk {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][int]$FileIndex,
        [Parameter(Mandatory = $true)][int]$ChunkIndex
    )
    $path = Get-ClusterChunkPath -Config $Config -FileIndex $FileIndex -ChunkIndex $ChunkIndex
    $metaPath = Get-ClusterChunkMetaPath -ChunkPath $path
    $key = "$FileIndex`:$ChunkIndex"
    if ($script:ClusterLocalChunkCache.ContainsKey($key)) {
        if ([System.IO.File]::Exists($path) -and [System.IO.File]::Exists($metaPath) -and
            (Get-Item -LiteralPath $path).Length -eq
            [long]$Config.Files[$FileIndex].Chunks[$ChunkIndex].Length) {
            return $true
        }
        $script:ClusterLocalChunkCache.Remove($key)
    }
    if (-not [System.IO.File]::Exists($path) -or -not [System.IO.File]::Exists($metaPath)) {
        return $false
    }
    $expectedLength = [long]$Config.Files[$FileIndex].Chunks[$ChunkIndex].Length
    $valid = ((Get-Item -LiteralPath $path).Length -eq $expectedLength)
    if ($valid) { $script:ClusterLocalChunkCache[$key] = $true }
    return $valid
}

function Save-ClusterChunk {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][int]$FileIndex,
        [Parameter(Mandatory = $true)][int]$ChunkIndex,
        [Parameter(Mandatory = $true)][string]$TemporaryPath,
        [Parameter(Mandatory = $true)][string]$Sha256
    )
    $path = Get-ClusterChunkPath -Config $Config -FileIndex $FileIndex -ChunkIndex $ChunkIndex
    $metaPath = Get-ClusterChunkMetaPath -ChunkPath $path
    if ([System.IO.File]::Exists($path)) { [System.IO.File]::Delete($path) }
    [System.IO.File]::Move($TemporaryPath, $path)
    Write-ClusterJsonFile -Path $metaPath -Value @{
        length = [long]$Config.Files[$FileIndex].Chunks[$ChunkIndex].Length
        sha256 = $Sha256
    }
    $script:ClusterLocalChunkCache["$FileIndex`:$ChunkIndex"] = $true
}

function Get-ClusterHttpResponse {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [int]$TimeoutMilliseconds = 5000
    )
    $request = [System.Net.HttpWebRequest]::Create($Uri)
    $request.Method = 'GET'
    $request.Timeout = $TimeoutMilliseconds
    $request.ReadWriteTimeout = $TimeoutMilliseconds
    $request.AllowAutoRedirect = $true
    return $request.GetResponse()
}

function Get-ClusterLocalIp {
    $socket = [System.Net.Sockets.Socket]::new(
        [System.Net.Sockets.AddressFamily]::InterNetwork,
        [System.Net.Sockets.SocketType]::Dgram,
        [System.Net.Sockets.ProtocolType]::Udp
    )
    try {
        $socket.Connect([System.Net.IPEndPoint]::new(
            [System.Net.IPAddress]::Parse('192.0.2.1'), 9
        ))
        return ([System.Net.IPEndPoint]$socket.LocalEndPoint).Address.ToString()
    }
    finally {
        $socket.Dispose()
    }
}

function Get-ClusterBroadcastEndpoints {
    param([Parameter(Mandatory = $true)][int]$Port)
    $addresses = New-Object 'System.Collections.Generic.HashSet[string]' `
        ([StringComparer]::OrdinalIgnoreCase)
    [void]$addresses.Add([System.Net.IPAddress]::Broadcast.ToString())
    foreach ($network in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($network.OperationalStatus -ne
            [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
        foreach ($unicast in $network.GetIPProperties().UnicastAddresses) {
            if ($unicast.Address.AddressFamily -ne
                [System.Net.Sockets.AddressFamily]::InterNetwork -or
                $unicast.IPv4Mask -eq $null -or
                [System.Net.IPAddress]::IsLoopback($unicast.Address)) { continue }
            $ipBytes = $unicast.Address.GetAddressBytes()
            $maskBytes = $unicast.IPv4Mask.GetAddressBytes()
            $broadcastBytes = New-Object byte[] 4
            for ($i = 0; $i -lt 4; $i++) {
                $broadcastBytes[$i] = [byte]($ipBytes[$i] -bor (255 -bxor $maskBytes[$i]))
            }
            [void]$addresses.Add(([System.Net.IPAddress]::new($broadcastBytes)).ToString())
        }
    }
    foreach ($address in $addresses) {
        [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Parse($address), $Port)
    }
}

function Get-ClusterPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, 0)
    try {
        $listener.Start()
        return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    }
    finally {
        $listener.Stop()
    }
}

function Get-ClusterUri {
    param(
        [Parameter(Mandatory = $true)][string]$Address,
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$Route,
        [hashtable]$Query = @{}
    )
    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($key in $Query.Keys) {
        $pairs.Add(([Uri]::EscapeDataString([string]$key)) + '=' +
            [Uri]::EscapeDataString([string]$Query[$key]))
    }
    $uri = "http://${Address}:$Port/$Route"
    if ($pairs.Count -gt 0) { $uri += '?' + ($pairs -join '&') }
    return $uri
}

function Send-ClusterProgress {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$NodeId,
        [Parameter(Mandatory = $true)][int]$WorkerIndex,
        [long]$BytesTransferred = 0,
        [long]$CurrentBytes = 0,
        [string]$Task = '',
        [string]$ErrorText = ''
    )
    Write-ClusterJsonFile -Path $Path -Value @{
        nodeId = $NodeId
        worker = $WorkerIndex
        bytesTransferred = $BytesTransferred
        currentBytes = $CurrentBytes
        task = $Task
        error = $ErrorText
        updated = [DateTime]::UtcNow.ToString('o')
    }
}

function Receive-ClusterOriginChunk {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][int]$FileIndex,
        [Parameter(Mandatory = $true)][int]$ChunkIndex,
        [Parameter(Mandatory = $true)][string]$ProgressPath,
        [Parameter(Mandatory = $true)][int]$WorkerIndex,
        [Parameter(Mandatory = $true)][long]$BytesTransferred
    )
    $file = $Config.Files[$FileIndex]
    $chunk = $file.Chunks[$ChunkIndex]
    $request = [System.Net.HttpWebRequest]::Create([string]$file.Url)
    $request.Method = 'GET'
    $request.AddRange([long]$chunk.Start, ([long]$chunk.Start + [long]$chunk.Length - 1))
    $request.AllowAutoRedirect = $true
    $request.AutomaticDecompression = [System.Net.DecompressionMethods]::None
    $request.Headers['Accept-Encoding'] = 'identity'
    if (-not [string]::IsNullOrWhiteSpace([string]$file.ETag) -and
        -not ([string]$file.ETag).StartsWith('W/', [StringComparison]::OrdinalIgnoreCase)) {
        $request.Headers['If-Range'] = [string]$file.ETag
    }
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 30000
    $response = $null
    $source = $null
    $target = $null
    $temporaryPath = (Get-ClusterChunkPath $Config $FileIndex $ChunkIndex) +
        '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $received = [long]0
    try {
        $response = $request.GetResponse()
        $expectedEnd = [long]$chunk.Start + [long]$chunk.Length - 1
        $range = [regex]::Match([string]$response.Headers['Content-Range'],
            '^bytes ([0-9]+)-([0-9]+)/([0-9]+)$')
        if ([int]$response.StatusCode -ne 206 -or -not $range.Success -or
            [long]$range.Groups[1].Value -ne [long]$chunk.Start -or
            [long]$range.Groups[2].Value -ne $expectedEnd -or
            [long]$range.Groups[3].Value -ne [long]$file.Length) {
            throw "Origin returned an unexpected HTTP Range response for '$($file.name)'."
        }
        $source = $response.GetResponseStream()
        $target = [System.IO.File]::Open($temporaryPath, [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write, [IO.FileShare]::None)
        $buffer = New-Object byte[] 262144
        $lastReport = [DateTime]::UtcNow
        while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $target.Write($buffer, 0, $read)
            $received += $read
            if ($received -gt [long]$chunk.Length) {
                throw 'Origin sent more bytes than requested.'
            }
            if (([DateTime]::UtcNow - $lastReport).TotalMilliseconds -ge 250) {
                Send-ClusterProgress -Path $ProgressPath -NodeId $Config.NodeId `
                    -WorkerIndex $WorkerIndex -BytesTransferred ($BytesTransferred + $received) `
                    -CurrentBytes $received -Task ("Origin: {0}" -f $file.name)
                $lastReport = [DateTime]::UtcNow
            }
        }
        $target.Flush()
        if ($received -ne [long]$chunk.Length) {
            throw "Origin closed the range early ($received/$($chunk.Length) bytes)."
        }
        $target.Dispose()
        $target = $null
        $sha = Get-ClusterHash -Path $temporaryPath
        Save-ClusterChunk -Config $Config -FileIndex $FileIndex -ChunkIndex $ChunkIndex `
            -TemporaryPath $temporaryPath -Sha256 $sha
        $temporaryPath = $null
        return $received
    }
    finally {
        if ($target) { $target.Dispose() }
        if ($source) { $source.Dispose() }
        if ($response) { $response.Dispose() }
        if ($temporaryPath -and [System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
    }
}

function Receive-ClusterPeerChunk {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$ChunkInfo,
        [Parameter(Mandatory = $true)]$Owner,
        [Parameter(Mandatory = $true)][string]$ProgressPath,
        [Parameter(Mandatory = $true)][int]$WorkerIndex,
        [Parameter(Mandatory = $true)][long]$BytesTransferred
    )
    $fileIndex = [int]$ChunkInfo.file
    $chunkIndex = [int]$ChunkInfo.chunk
    $chunk = $Config.Files[$fileIndex].Chunks[$chunkIndex]
    $uri = Get-ClusterUri -Address ([string]$Owner.ip) -Port ([int]$Owner.port) `
        -Route 'chunk' -Query @{ f = $fileIndex; c = $chunkIndex }
    $response = $null
    $source = $null
    $target = $null
    $temporaryPath = (Get-ClusterChunkPath $Config $fileIndex $chunkIndex) +
        '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $received = [long]0
    try {
        $response = Get-ClusterHttpResponse -Uri $uri -TimeoutMilliseconds 30000
        if ([int]$response.StatusCode -ne 200) { throw 'Peer returned a non-success status.' }
        $expectedHash = [string]$response.Headers['X-Chunk-Sha256']
        if ($expectedHash -notmatch '^[0-9a-fA-F]{64}$') {
            throw 'Peer did not provide a valid chunk SHA-256.'
        }
        $source = $response.GetResponseStream()
        $target = [System.IO.File]::Open($temporaryPath, [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write, [IO.FileShare]::None)
        $buffer = New-Object byte[] 262144
        $lastReport = [DateTime]::UtcNow
        while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $target.Write($buffer, 0, $read)
            $received += $read
            if ($received -gt [long]$chunk.Length) {
                throw 'Peer sent more bytes than the chunk length.'
            }
            if (([DateTime]::UtcNow - $lastReport).TotalMilliseconds -ge 250) {
                Send-ClusterProgress -Path $ProgressPath -NodeId $Config.NodeId `
                    -WorkerIndex $WorkerIndex -BytesTransferred ($BytesTransferred + $received) `
                    -CurrentBytes $received -Task ("LAN: {0}" -f $Config.Files[$fileIndex].name)
                $lastReport = [DateTime]::UtcNow
            }
        }
        $target.Flush()
        if ($received -ne [long]$chunk.Length) {
            throw "Peer closed the chunk early ($received/$($chunk.Length) bytes)."
        }
        $target.Dispose()
        $target = $null
        $actualHash = Get-ClusterHash -Path $temporaryPath
        if (-not [string]::Equals($actualHash, $expectedHash,
            [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Peer chunk failed SHA-256 verification.'
        }
        Save-ClusterChunk -Config $Config -FileIndex $fileIndex -ChunkIndex $chunkIndex `
            -TemporaryPath $temporaryPath -Sha256 $actualHash
        $temporaryPath = $null
        return $received
    }
    finally {
        if ($target) { $target.Dispose() }
        if ($source) { $source.Dispose() }
        if ($response) { $response.Dispose() }
        if ($temporaryPath -and [System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
    }
}

function Invoke-ClusterWorker {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][int]$Index
    )
    $progressPath = Join-Path $Config.RuntimePath ("worker-{0}.json" -f $Index)
    $bytesTransferred = [long]0
    $claimed = @{}
    $missingChunks = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($fileIndex in 0..($Config.Files.Count - 1)) {
        for ($chunkIndex = 0; $chunkIndex -lt $Config.Files[$fileIndex].Chunks.Count; $chunkIndex++) {
            if (-not (Test-ClusterLocalChunk $Config $fileIndex $chunkIndex)) {
                [void]$missingChunks.Add("$fileIndex`:$chunkIndex")
            }
        }
    }
    try {
        Write-ClusterLog -Path (Join-Path $Config.RuntimePath ("events-worker-{0}.jsonl" -f $Index)) `
            -NodeId $Config.NodeId -Process "worker-$Index" -Level 'info' `
            -Event 'started' -Message 'Worker started.'
        while ($missingChunks.Count -gt 0) {

            Send-ClusterProgress -Path $progressPath -NodeId $Config.NodeId `
                -WorkerIndex $Index -BytesTransferred $bytesTransferred -Task 'Finding work'
            $stateResponse = $null
            try {
                $stateUri = Get-ClusterUri -Address '127.0.0.1' -Port $Config.Port -Route 'state'
                $stateResponse = Get-ClusterHttpResponse -Uri $stateUri
                $state = Read-ClusterResponseJson -Response $stateResponse
            }
            catch {
                Start-Sleep -Milliseconds 500
                continue
            }
            finally {
                if ($stateResponse) { $stateResponse.Dispose() }
            }
            if ([string]::IsNullOrWhiteSpace([string]$state.coordinatorId)) {
                Start-Sleep -Milliseconds 300
                continue
            }

            $didWork = $false
            foreach ($chunkInfo in @($state.chunks | Where-Object { $_.state -eq 'D' })) {
                $fileIndex = [int]$chunkInfo.file
                $chunkIndex = [int]$chunkInfo.chunk
                if (-not $missingChunks.Contains("$fileIndex`:$chunkIndex")) { continue }
                $claim = "$fileIndex`:$chunkIndex"
                if ($claimed.ContainsKey($claim) -and
                    ([DateTime]::UtcNow - $claimed[$claim]).TotalSeconds -lt 5) { continue }
                $owner = @($chunkInfo.owners | Where-Object {
                    $_.nodeId -ne $Config.NodeId -and $_.ip -and $_.port
                } | Select-Object -First 1)
                if ($owner.Count -eq 0) { continue }
                $claimed[$claim] = [DateTime]::UtcNow
                $claimPath = Join-Path $Config.CachePath ("claim-f{0}-c{1}.lock" -f
                    $fileIndex, $chunkIndex)
                $claimHandle = $null
                try {
                    $claimHandle = [System.IO.File]::Open($claimPath, [IO.FileMode]::CreateNew,
                        [IO.FileAccess]::Write, [IO.FileShare]::None)
                }
                catch { continue }
                try {
                    $received = Receive-ClusterPeerChunk -Config $Config -ChunkInfo $chunkInfo `
                        -Owner $owner[0] -ProgressPath $progressPath -WorkerIndex $Index `
                        -BytesTransferred $bytesTransferred
                    $bytesTransferred += $received
                    [void]$missingChunks.Remove("$fileIndex`:$chunkIndex")
                    $haveUri = Get-ClusterUri -Address ([string]$state.coordinatorIp) `
                        -Port ([int]$state.coordinatorPort) -Route 'have' `
                        -Query @{ node = $Config.NodeId; f = $fileIndex; c = $chunkIndex;
                            hash = (Get-ClusterHash (Get-ClusterChunkPath $Config $fileIndex $chunkIndex)) }
                    $ack = $null
                    try { $ack = Get-ClusterHttpResponse $haveUri; $ack.Dispose() }
                    catch { }
                    $didWork = $true
                    break
                }
                catch {
                    $claimed[$claim] = [DateTime]::UtcNow
                    $lostUri = Get-ClusterUri -Address ([string]$state.coordinatorIp) `
                        -Port ([int]$state.coordinatorPort) -Route 'lost' `
                        -Query @{ node = $Config.NodeId; owner = $owner[0].nodeId;
                            f = $fileIndex; c = $chunkIndex }
                    $lostResponse = $null
                    try { $lostResponse = Get-ClusterHttpResponse $lostUri; $lostResponse.Dispose() }
                    catch { }
                }
                finally {
                    if ($claimHandle) { $claimHandle.Dispose() }
                    if ([System.IO.File]::Exists($claimPath)) {
                        [System.IO.File]::Delete($claimPath)
                    }
                }
            }
            if ($didWork) { continue }

            $leaseUri = Get-ClusterUri -Address ([string]$state.coordinatorIp) `
                -Port ([int]$state.coordinatorPort) -Route 'lease' `
                -Query @{ node = $Config.NodeId }
            $leaseResponse = $null
            try {
                $leaseResponse = Get-ClusterHttpResponse -Uri $leaseUri
                $lease = Read-ClusterResponseJson -Response $leaseResponse
            }
            catch {
                Start-Sleep -Milliseconds 300
                continue
            }
            finally {
                if ($leaseResponse) { $leaseResponse.Dispose() }
            }
            if ($lease.state -eq 'LEASE') {
                try {
                    $received = Receive-ClusterOriginChunk -Config $Config `
                        -FileIndex ([int]$lease.file) -ChunkIndex ([int]$lease.chunk) `
                        -ProgressPath $progressPath -WorkerIndex $Index `
                        -BytesTransferred $bytesTransferred
                    $bytesTransferred += $received
                    [void]$missingChunks.Remove("$([int]$lease.file)`:$([int]$lease.chunk)")
                    $completeUri = Get-ClusterUri -Address ([string]$state.coordinatorIp) `
                        -Port ([int]$state.coordinatorPort) -Route 'complete' `
                        -Query @{ node = $Config.NodeId; f = $lease.file; c = $lease.chunk;
                            hash = (Get-ClusterHash (Get-ClusterChunkPath $Config `
                                ([int]$lease.file) ([int]$lease.chunk))) }
                    $ack = $null
                    try { $ack = Get-ClusterHttpResponse $completeUri; $ack.Dispose() }
                    catch { }
                    $didWork = $true
                }
                catch {
                    $failUri = Get-ClusterUri -Address ([string]$state.coordinatorIp) `
                        -Port ([int]$state.coordinatorPort) -Route 'fail' `
                        -Query @{ node = $Config.NodeId; f = $lease.file; c = $lease.chunk }
                    $failureResponse = $null
                    try { $failureResponse = Get-ClusterHttpResponse $failUri; $failureResponse.Dispose() }
                    catch { }
                    throw
                }
            }
            if (-not $didWork) { Start-Sleep -Milliseconds 200 }
        }
        Send-ClusterProgress -Path $progressPath -NodeId $Config.NodeId `
            -WorkerIndex $Index -BytesTransferred $bytesTransferred -Task 'Complete'
        Write-ClusterLog -Path (Join-Path $Config.RuntimePath ("events-worker-{0}.jsonl" -f $Index)) `
            -NodeId $Config.NodeId -Process "worker-$Index" -Level 'info' `
            -Event 'local_chunks_complete' -Message 'All chunks are present and verified locally.' `
            -Data @{ bytesTransferred = $bytesTransferred }
    }
    catch {
        Send-ClusterProgress -Path $progressPath -NodeId $Config.NodeId `
            -WorkerIndex $Index -BytesTransferred $bytesTransferred `
            -Task 'Failed' -ErrorText $_.Exception.Message
        $workerLogPath = Join-Path $Config.RuntimePath ("events-worker-{0}.jsonl" -f $Index)
        Write-ClusterLog -Path $workerLogPath -NodeId $Config.NodeId `
            -Process "worker-$Index" -Level 'error' -Event 'failed' `
            -Message $_.Exception.Message
        [void](Write-ClusterFailureReport -Config $Config -Process "worker-$Index" `
            -ReportName "failure-worker-$Index.json" -Message $_.Exception.ToString())
        throw
    }
}

function Read-ClusterResponseJson {
    param([Parameter(Mandatory = $true)]$Response)
    $reader = New-Object System.IO.StreamReader($Response.GetResponseStream())
    try {
        return ConvertFrom-Json -InputObject $reader.ReadToEnd()
    }
    finally {
        $reader.Dispose()
    }
}

function Get-ClusterChunkObjects {
    param([Parameter(Mandatory = $true)]$Config)
    $result = New-Object 'System.Collections.Generic.List[object]'
    for ($fileIndex = 0; $fileIndex -lt $Config.Files.Count; $fileIndex++) {
        for ($chunkIndex = 0; $chunkIndex -lt $Config.Files[$fileIndex].Chunks.Count; $chunkIndex++) {
            $result.Add([pscustomobject]@{
                fileIndex = $fileIndex
                chunk = $chunkIndex
                globalIndex = $result.Count
                state = 'P'
                owner = ''
                leaseUntil = [DateTime]::MinValue
                owners = @{}
            })
        }
    }
    return ,$result
}

function Get-ClusterCacheInventory {
    param([Parameter(Mandatory = $true)]$Config)
    $inventory = New-Object 'System.Collections.Generic.List[object]'
    for ($fileIndex = 0; $fileIndex -lt $Config.Files.Count; $fileIndex++) {
        for ($chunkIndex = 0; $chunkIndex -lt $Config.Files[$fileIndex].Chunks.Count; $chunkIndex++) {
            if (-not (Test-ClusterLocalChunk $Config $fileIndex $chunkIndex)) { continue }
            $path = Get-ClusterChunkPath $Config $fileIndex $chunkIndex
            $meta = Read-ClusterJsonFile (Get-ClusterChunkMetaPath $path)
            $inventory.Add([pscustomobject]@{
                file = $fileIndex
                chunk = $chunkIndex
                length = [long]$meta.length
                sha256 = [string]$meta.sha256
            })
        }
    }
    return ,$inventory
}

function Send-ClusterHttpJson {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Value,
        [int]$StatusCode = 200
    )
    $bytes = ConvertTo-ClusterJsonBytes $Value
    $Context.Response.StatusCode = $StatusCode
    $Context.Response.ContentType = 'application/json; charset=utf-8'
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.Close()
}

function Invoke-ClusterElection {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][hashtable]$Peers,
        [Parameter(Mandatory = $true)][System.Collections.Generic.List[object]]$Chunks,
        [Parameter(Mandatory = $true)][ref]$CoordinatorId,
        [Parameter(Mandatory = $true)][ref]$CoordinatorChanged
    )
    $now = [DateTime]::UtcNow
    foreach ($id in @($Peers.Keys)) {
        if ($id -ne $Config.NodeId -and ($now - $Peers[$id].lastSeen).TotalSeconds -gt 7) {
            $Peers.Remove($id)
        }
    }
    $winner = @($Peers.Values | Sort-Object `
        @{ Expression = { [long]$_.started } }, @{ Expression = { [string]$_.nodeId } } |
        Select-Object -First 1)
    $newCoordinator = if ($winner.Count) { [string]$winner[0].nodeId } else { '' }
    if ($newCoordinator -ne $CoordinatorId.Value) {
        $CoordinatorId.Value = $newCoordinator
        $CoordinatorChanged.Value = $true
    }
    else {
        $CoordinatorChanged.Value = $false
    }
}

function Import-ClusterPeerInventories {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][hashtable]$Peers,
        [Parameter(Mandatory = $true)][System.Collections.Generic.List[object]]$Chunks
    )
    foreach ($chunk in $Chunks) {
        $chunk.state = 'P'
        $chunk.owner = ''
        $chunk.leaseUntil = [DateTime]::MinValue
        $chunk.owners = @{}
    }
    foreach ($item in (Get-ClusterCacheInventory $Config)) {
        $globalIndex = 0
        for ($i = 0; $i -lt [int]$item.file; $i++) {
            $globalIndex += $Config.Files[$i].Chunks.Count
        }
        $globalIndex += [int]$item.chunk
        $chunk = $Chunks[$globalIndex]
        $chunk.state = 'D'
        $chunk.owners[$Config.NodeId] = [string]$item.sha256
    }
    foreach ($peer in @($Peers.Values)) {
        if ($peer.nodeId -eq $Config.NodeId) { continue }
        try {
            $uri = Get-ClusterUri -Address ([string]$peer.ip) -Port ([int]$peer.port) `
                -Route 'inventory'
            $response = Get-ClusterHttpResponse -Uri $uri -TimeoutMilliseconds 3000
            try { $inventory = Read-ClusterResponseJson $response }
            finally { $response.Dispose() }
            foreach ($item in @($inventory.items)) {
                if ([int]$item.file -lt 0 -or [int]$item.file -ge $Config.Files.Count -or
                    [int]$item.chunk -lt 0 -or
                    [int]$item.chunk -ge $Config.Files[[int]$item.file].Chunks.Count) {
                    continue
                }
                $globalIndex = 0
                for ($i = 0; $i -lt [int]$item.file; $i++) {
                    $globalIndex += $Config.Files[$i].Chunks.Count
                }
                $globalIndex += [int]$item.chunk
                if ($globalIndex -lt 0 -or $globalIndex -ge $Chunks.Count) { continue }
                $chunk = $Chunks[$globalIndex]
                if ([long]$item.length -ne [long]$Config.Files[[int]$item.file].Chunks[
                    [int]$item.chunk].Length) { continue }
                $chunk.state = 'D'
                $chunk.owners[[string]$peer.nodeId] = [string]$item.sha256
            }
        }
        catch { }
    }
}

function Invoke-ClusterService {
    param([Parameter(Mandatory = $true)]$Config)

    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add([string]$Config.ListenPrefix)
    $peers = @{}
    $self = [pscustomobject]@{
        nodeId = [string]$Config.NodeId
        ip = [string]$Config.LocalIp
        port = [int]$Config.Port
        started = [long]$Config.Started
        phase = 0
        percent = 0
        speedBytesPerSecond = 0
        eta = '--:--:--'
        lastSeen = [DateTime]::UtcNow
    }
    $peers[$Config.NodeId] = $self
    $chunks = Get-ClusterChunkObjects $Config
    $coordinatorId = ''
    $lastImportedCoordinator = ''
    try {
        $listener.Start()
        [System.IO.File]::WriteAllText($Config.ReadyPath, 'ready', [Text.Encoding]::ASCII)
        Write-ClusterLog -Path (Join-Path $Config.RuntimePath 'events-service.jsonl') `
            -NodeId $Config.NodeId -Process 'service' -Level 'info' `
            -Event 'listening' -Message 'HTTP service is ready.' `
            -Data @{ ip = $Config.LocalIp; port = $Config.Port }
        while ($true) {
            $context = $listener.GetContext()
            try {
                $request = $context.Request
                $route = $request.Url.AbsolutePath.Trim('/')
                $query = $request.QueryString
                $coordinatorChanged = $false
                Invoke-ClusterElection -Config $Config -Peers $peers -Chunks $chunks `
                    -CoordinatorId ([ref]$coordinatorId) `
                    -CoordinatorChanged ([ref]$coordinatorChanged)
                if ($coordinatorChanged -and $coordinatorId -ne $Config.NodeId) {
                    $lastImportedCoordinator = ''
                }
                if ($coordinatorId -eq $Config.NodeId -and
                    $lastImportedCoordinator -ne $Config.NodeId -and
                    ([DateTime]::UtcNow - $Config.StartedUtc).TotalSeconds -ge 5) {
                    Import-ClusterPeerInventories -Config $Config -Peers $peers -Chunks $chunks
                    $lastImportedCoordinator = $Config.NodeId
                }
                switch ($route) {
                    'health' {
                        Send-ClusterHttpJson $context @{ ok = $true; nodeId = $Config.NodeId }
                    }
                    'manifest' {
                        $manifestFiles = foreach ($file in $Config.Files) {
                            [pscustomobject]@{
                                name = [string]$file.name
                                sourceId = [string]$file.sourceId
                                url = [string]$file.Url
                                length = [long]$file.Length
                                etag = [string]$file.ETag
                                chunks = @($file.Chunks | ForEach-Object {
                                    [pscustomobject]@{
                                        start = [long]$_.Start
                                        length = [long]$_.Length
                                    }
                                })
                            }
                        }
                        Send-ClusterHttpJson $context @{
                            sessionId = [string]$Config.SessionId
                            sessionHash = [string]$Config.SessionHash
                            files = @($manifestFiles)
                        }
                    }
                    'node-status' {
                        if (-not $Config.StatusPath -or
                            -not [System.IO.File]::Exists([string]$Config.StatusPath)) {
                            Send-ClusterHttpJson $context `
                                @{ error = 'local node status is not available yet' } 503
                            break
                        }
                        Send-ClusterHttpJson $context (Read-ClusterJsonFile $Config.StatusPath)
                    }
                    'peer' {
                        $id = [string]$query['node']
                        $ip = [string]$query['ip']
                        $parsedIp = $null
                        $port = 0
                        $started = 0
                        $phase = 0
                        $percent = 0
                        $peerSpeed = 0
                        $peerEta = '--:--:--'
                        if ($id -notmatch '^[A-Fa-f0-9]{32}$' -or
                            -not [System.Net.IPAddress]::TryParse($ip, [ref]$parsedIp) -or
                            $parsedIp.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
                            -not [int]::TryParse([string]$query['port'], [ref]$port) -or
                            $port -lt 1 -or $port -gt 65535 -or
                            -not [long]::TryParse([string]$query['started'], [ref]$started)) {
                            Send-ClusterHttpJson $context @{ error = 'invalid peer announcement' } 400
                            break
                        }
                        [void][int]::TryParse([string]$query['phase'], [ref]$phase)
                        [void][int]::TryParse([string]$query['percent'], [ref]$percent)
                        [void][long]::TryParse([string]$query['speed'], [ref]$peerSpeed)
                        if ($phase -lt 0 -or $phase -gt 3 -or $percent -lt 0 -or $percent -gt 100) {
                            Send-ClusterHttpJson $context @{ error = 'invalid peer status' } 400
                            break
                        }
                        if (-not [string]::IsNullOrWhiteSpace([string]$query['eta'])) {
                            $peerEta = [string]$query['eta']
                        }
                        $peers[$id] = [pscustomobject]@{
                            nodeId = $id; ip = $ip; port = $port; started = $started
                            phase = $phase; percent = $percent
                            speedBytesPerSecond = [Math]::Max(0, $peerSpeed)
                            eta = $peerEta
                            lastSeen = [DateTime]::UtcNow
                        }
                        Send-ClusterHttpJson $context @{ ok = $true }
                    }
                    { $_ -in @('state', 'status', 'metrics') } {
                        $coordinator = $peers[$coordinatorId]
                        if ($coordinator -and $coordinatorId -ne $Config.NodeId) {
                            $coordinatorUri = Get-ClusterUri -Address ([string]$coordinator.ip) `
                                -Port ([int]$coordinator.port) -Route $route
                            $coordinatorResponse = $null
                            try {
                                $coordinatorResponse = Get-ClusterHttpResponse `
                                    -Uri $coordinatorUri -TimeoutMilliseconds 3000
                                $coordinatorState = Read-ClusterResponseJson $coordinatorResponse
                                Send-ClusterHttpJson $context $coordinatorState
                            }
                            finally {
                                if ($coordinatorResponse) { $coordinatorResponse.Dispose() }
                            }
                            break
                        }
                        $items = New-Object 'System.Collections.Generic.List[object]'
                        foreach ($chunk in $chunks) {
                            if ($chunk.state -ne 'D') { continue }
                            $owners = foreach ($ownerId in $chunk.owners.Keys) {
                                $owner = $peers[$ownerId]
                                if ($owner) {
                                    [pscustomobject]@{
                                        nodeId = $ownerId; ip = $owner.ip; port = $owner.port
                                        sha256 = $chunk.owners[$ownerId]
                                    }
                                }
                            }
                            $items.Add([pscustomobject]@{
                                file = [int]$chunk.fileIndex
                                chunk = [int]$chunk.chunk
                                state = 'D'
                                owners = @($owners)
                            })
                        }
                        $nodes = @($peers.Values | ForEach-Object {
                            [pscustomobject]@{
                                nodeId = $_.nodeId; ip = $_.ip; port = $_.port
                                phase = $_.phase
                                phaseName = switch ([int]$_.phase) {
                                    2 { 'Complete' }
                                    3 { 'Failed' }
                                    1 { 'Downloading' }
                                    default { 'Starting' }
                                }
                                percent = $_.percent
                                speedBytesPerSecond = [long]$_.speedBytesPerSecond
                                eta = [string]$_.eta
                                lastSeenUtc = $_.lastSeen.ToString('o')
                            }
                        })
                        $fileStates = New-Object 'System.Collections.Generic.List[object]'
                        $totalBytes = [long]0
                        $completedBytes = [long]0
                        $completeCount = 0
                        $leasedCount = 0
                        $pendingCount = 0
                        foreach ($fileIndex in 0..($Config.Files.Count - 1)) {
                            $fileChunks = @($chunks | Where-Object {
                                $_.fileIndex -eq $fileIndex
                            })
                            $fileComplete = 0
                            $fileLeased = 0
                            $filePending = 0
                            $fileCompletedBytes = [long]0
                            foreach ($fileChunk in $fileChunks) {
                                $chunkLength = [long]$Config.Files[$fileIndex].Chunks[
                                    [int]$fileChunk.chunk].Length
                                switch ([string]$fileChunk.state) {
                                    'D' { $fileComplete++; $fileCompletedBytes += $chunkLength }
                                    'L' { $fileLeased++ }
                                    default { $filePending++ }
                                }
                            }
                            $fileChunkCount = $fileChunks.Count
                            $fileTotalBytes = [long]$Config.Files[$fileIndex].Length
                            $filePercent = 100
                            if ($fileTotalBytes -gt 0) {
                                $filePercent = [int][Math]::Floor(
                                    100.0 * $fileCompletedBytes / $fileTotalBytes
                                )
                            }
                            $fileStates.Add([pscustomobject]@{
                                name = [string]$Config.Files[$fileIndex].name
                                bytesComplete = $fileCompletedBytes
                                totalBytes = $fileTotalBytes
                                chunksComplete = $fileComplete
                                chunksLeased = $fileLeased
                                chunksPending = $filePending
                                chunksTotal = $fileChunkCount
                                percent = $filePercent
                            })
                            $totalBytes += $fileTotalBytes
                            $completedBytes += $fileCompletedBytes
                            $completeCount += $fileComplete
                            $leasedCount += $fileLeased
                            $pendingCount += $filePending
                        }
                        $clusterPhase = if (@($nodes | Where-Object { $_.phase -eq 3 }).Count -gt 0) {
                            'Failed'
                        } elseif (@($nodes | Where-Object { $_.phase -ne 2 }).Count -eq 0) {
                            'Complete'
                        } else { 'Running' }
                        $clusterPercent = 100
                        if ($totalBytes -gt 0) {
                            $clusterPercent = [int][Math]::Floor(
                                100.0 * $completedBytes / $totalBytes
                            )
                        }
                        $clusterSpeed = [long](@($nodes | ForEach-Object {
                            [Math]::Max(0, [long]$_.speedBytesPerSecond)
                        } | Measure-Object -Sum).Sum)
                        $clusterEta = '--:--:--'
                        if ($clusterSpeed -gt 0) {
                            $remaining = [Math]::Max(0, [double]$totalBytes - [double]$completedBytes)
                            if ($remaining -gt 0) {
                                $clusterEta = [TimeSpan]::FromSeconds(
                                    $remaining / $clusterSpeed
                                ).ToString('hh\:mm\:ss')
                            }
                        }
                        $localDiagnostics = @{}
                        $localDiagnosticsError = ''
                        if ($Config.StatusPath -and
                            [System.IO.File]::Exists([string]$Config.StatusPath)) {
                            try {
                                $localSnapshot = Read-ClusterJsonFile $Config.StatusPath
                                $localDiagnostics = $localSnapshot.discovery
                            }
                            catch { $localDiagnosticsError = $_.Exception.Message }
                        }
                        $coordinatorIp = ''
                        $coordinatorPort = 0
                        $coordinatorStatusUrl = ''
                        if ($coordinator) {
                            $coordinatorIp = [string]$coordinator.ip
                            $coordinatorPort = [int]$coordinator.port
                            $coordinatorStatusUrl = "http://${coordinatorIp}:$coordinatorPort/status"
                        }
                        Send-ClusterHttpJson $context @{
                            updatedUtc = [DateTime]::UtcNow.ToString('o')
                            phase = $clusterPhase
                            sessionId = [string]$Config.SessionId
                            sessionHash = [string]$Config.SessionHash
                            discovery = $localDiagnostics
                            localDiagnosticsError = $localDiagnosticsError
                            coordinatorId = $coordinatorId
                            coordinatorIp = $coordinatorIp
                            coordinatorPort = $coordinatorPort
                            statusUrl = $coordinatorStatusUrl
                            logsUrl = "http://${Config.LocalIp}:$($Config.Port)/logs?tail=100"
                            nodeCount = $peers.Count
                            speedBytesPerSecond = $clusterSpeed
                            speed = $clusterSpeed
                            eta = $clusterEta
                            totalBytes = $totalBytes
                            completedBytes = $completedBytes
                            totalChunks = $chunks.Count
                            completedChunks = $completeCount
                            leasedChunks = $leasedCount
                            pendingChunks = $pendingCount
                            percent = $clusterPercent
                            files = $fileStates.ToArray()
                            nodes = $nodes
                            chunks = $items.ToArray()
                        }
                    }
                    'logs' {
                        $tail = 100
                        if (-not [int]::TryParse([string]$query['tail'], [ref]$tail)) { $tail = 100 }
                        $tail = [Math]::Max(1, [Math]::Min(500, $tail))
                        $entries = New-Object 'System.Collections.Generic.List[object]'
                        foreach ($logFile in (Get-ChildItem -LiteralPath $Config.RuntimePath `
                            -Filter 'events-*.jsonl' -File -ErrorAction SilentlyContinue)) {
                            foreach ($line in (Get-Content -LiteralPath $logFile.FullName `
                                -Tail $tail -Encoding UTF8 -ErrorAction Stop)) {
                                try {
                                    $entries.Add((ConvertFrom-Json -InputObject $line -ErrorAction Stop))
                                }
                                catch {
                                    $entries.Add([pscustomobject]@{
                                        timestamp = ''
                                        process = $logFile.BaseName
                                        level = 'warning'
                                        event = 'unparsed_log_line'
                                        message = $line
                                    })
                                }
                            }
                        }
                        $orderedEntries = @($entries | Sort-Object timestamp | Select-Object -Last $tail)
                        Send-ClusterHttpJson $context @{
                            nodeId = $Config.NodeId
                            entries = $orderedEntries
                            count = $orderedEntries.Count
                            logFiles = @(Get-ChildItem -LiteralPath $Config.RuntimePath `
                                -Filter 'events-*.jsonl' -File -ErrorAction SilentlyContinue |
                                ForEach-Object { $_.Name })
                        }
                    }
                    'lease' {
                        if ($coordinatorId -ne $Config.NodeId -or
                            ([DateTime]::UtcNow - $Config.StartedUtc).TotalSeconds -lt 5) {
                            Send-ClusterHttpJson $context @{ state = 'WAIT' }
                            break
                        }
                        foreach ($chunk in $chunks) {
                            if ($chunk.state -eq 'L' -and
                                [DateTime]::UtcNow -gt $chunk.leaseUntil) {
                                $chunk.state = 'P'
                                $chunk.owner = ''
                            }
                        }
                        $leased = $null
                        foreach ($chunk in $chunks) {
                            if ($chunk.state -eq 'P') { $leased = $chunk; break }
                        }
                        if (-not $leased) {
                            Send-ClusterHttpJson $context @{ state = 'WAIT' }
                            break
                        }
                        $leased.state = 'L'
                        $leased.owner = [string]$query['node']
                        $leased.leaseUntil = [DateTime]::UtcNow.AddMinutes(3)
                        $fileOffset = 0
                        $fileIndex = 0
                        while ($fileIndex -lt $Config.Files.Count -and
                            $leased.globalIndex -ge ($fileOffset + $Config.Files[$fileIndex].Chunks.Count)) {
                            $fileOffset += $Config.Files[$fileIndex].Chunks.Count
                            $fileIndex++
                        }
                        Send-ClusterHttpJson $context @{
                            state = 'LEASE'; file = $fileIndex
                            chunk = $leased.chunk
                            start = $Config.Files[$fileIndex].Chunks[$leased.chunk].Start
                            length = $Config.Files[$fileIndex].Chunks[$leased.chunk].Length
                        }
                    }
                    { $_ -in @('complete', 'have') } {
                        $fileIndex = 0
                        $chunkIndex = 0
                        $node = [string]$query['node']
                        if ($coordinatorId -ne $Config.NodeId -or
                            -not [int]::TryParse([string]$query['f'], [ref]$fileIndex) -or
                            -not [int]::TryParse([string]$query['c'], [ref]$chunkIndex) -or
                            $fileIndex -lt 0 -or $fileIndex -ge $Config.Files.Count -or
                            $chunkIndex -lt 0 -or $chunkIndex -ge $Config.Files[$fileIndex].Chunks.Count -or
                            [string]$query['hash'] -notmatch '^[0-9a-fA-F]{64}$') {
                            Send-ClusterHttpJson $context @{ error = 'invalid chunk completion' } 400
                            break
                        }
                        $globalIndex = $chunkIndex
                        for ($i = 0; $i -lt $fileIndex; $i++) {
                            $globalIndex += $Config.Files[$i].Chunks.Count
                        }
                        $chunk = $chunks[$globalIndex]
                        if ($route -eq 'complete' -and
                            ($chunk.state -ne 'L' -or $chunk.owner -ne $node)) {
                            Send-ClusterHttpJson $context @{ error = 'lease mismatch' } 409
                            break
                        }
                        if (-not $peers.ContainsKey($node) -and $node -ne $Config.NodeId) {
                            Send-ClusterHttpJson $context @{ error = 'unknown node' } 403
                            break
                        }
                        $chunk.state = 'D'
                        $chunk.owner = ''
                        $chunk.leaseUntil = [DateTime]::MinValue
                        if (-not $chunk.owners) { $chunk.owners = @{} }
                        $chunk.owners[$node] = [string]$query['hash']
                        Send-ClusterHttpJson $context @{ ok = $true }
                    }
                    'fail' {
                        $fileIndex = [int]$query['f']
                        $chunkIndex = [int]$query['c']
                        if ($coordinatorId -eq $Config.NodeId -and
                            $fileIndex -ge 0 -and $fileIndex -lt $Config.Files.Count -and
                            $chunkIndex -ge 0 -and $chunkIndex -lt $Config.Files[$fileIndex].Chunks.Count) {
                            $globalIndex = $chunkIndex
                            for ($i = 0; $i -lt $fileIndex; $i++) {
                                $globalIndex += $Config.Files[$i].Chunks.Count
                            }
                            $chunks[$globalIndex].state = 'P'
                            $chunks[$globalIndex].owner = ''
                        }
                        Send-ClusterHttpJson $context @{ ok = $true }
                    }
                    'lost' {
                        $fileIndex = 0
                        $chunkIndex = 0
                        if ($coordinatorId -eq $Config.NodeId -and
                            [int]::TryParse([string]$query['f'], [ref]$fileIndex) -and
                            [int]::TryParse([string]$query['c'], [ref]$chunkIndex) -and
                            $fileIndex -ge 0 -and $fileIndex -lt $Config.Files.Count -and
                            $chunkIndex -ge 0 -and $chunkIndex -lt $Config.Files[$fileIndex].Chunks.Count) {
                            $globalIndex = $chunkIndex
                            for ($i = 0; $i -lt $fileIndex; $i++) {
                                $globalIndex += $Config.Files[$i].Chunks.Count
                            }
                            $chunk = $chunks[$globalIndex]
                            $chunk.owners.Remove([string]$query['owner'])
                            if ($chunk.owners.Count -eq 0) { $chunk.state = 'P' }
                        }
                        Send-ClusterHttpJson $context @{ ok = $true }
                    }
                    'inventory' {
                        Send-ClusterHttpJson $context @{ items = @(Get-ClusterCacheInventory $Config) }
                    }
                    'chunk' {
                        $fileIndex = 0
                        $chunkIndex = 0
                        if (-not [int]::TryParse([string]$query['f'], [ref]$fileIndex) -or
                            -not [int]::TryParse([string]$query['c'], [ref]$chunkIndex) -or
                            -not (Test-ClusterLocalChunk $Config $fileIndex $chunkIndex)) {
                            Send-ClusterHttpJson $context @{ error = 'chunk not found' } 404
                            break
                        }
                        $path = Get-ClusterChunkPath $Config $fileIndex $chunkIndex
                        $meta = Read-ClusterJsonFile (Get-ClusterChunkMetaPath $path)
                        $context.Response.StatusCode = 200
                        $context.Response.ContentType = 'application/octet-stream'
                        $context.Response.Headers['X-Chunk-Sha256'] = [string]$meta.sha256
                        $context.Response.ContentLength64 = (Get-Item $path).Length
                        $input = [System.IO.File]::OpenRead($path)
                        try { $input.CopyTo($context.Response.OutputStream, 262144) }
                        finally { $input.Dispose(); $context.Response.Close() }
                    }
                    default {
                        Send-ClusterHttpJson $context @{ error = 'not found' } 404
                    }
                }
            }
            catch {
                try {
                    if ($context.Response.OutputStream.CanWrite) {
                        Send-ClusterHttpJson $context @{ error = $_.Exception.Message } 500
                    }
                }
                catch { }
                Add-Content -LiteralPath $Config.ServiceLogPath `
                    -Value ("{0:o} {1}`n{2}" -f [DateTime]::UtcNow,
                        $_.Exception.ToString(), $_.ScriptStackTrace)
                Write-ClusterLog -Path (Join-Path $Config.RuntimePath 'events-service.jsonl') `
                    -NodeId $Config.NodeId -Process 'service' -Level 'error' `
                    -Event 'request_failed' -Message $_.Exception.Message `
                    -Data @{ route = $route }
            }
        }
    }
    finally {
        $listener.Stop()
        $listener.Close()
    }
}

function Merge-File {
    param(
        [Parameter(Mandatory = $true)][String[]]$Source,
        [Parameter(Mandatory = $true)][String]$Destination
    )
    $resolvedDestination = $ExecutionContext.SessionState.Path.
        GetUnresolvedProviderPathFromPSPath($Destination)
    $resolvedSources = foreach ($sourcePath in $Source) {
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
            [string]$sourcePath
        )
    }
    $destinationDirectory = [IO.Path]::GetDirectoryName($resolvedDestination)
    if (-not [string]::IsNullOrWhiteSpace($destinationDirectory)) {
        [IO.Directory]::CreateDirectory($destinationDirectory) | Out-Null
    }
    $destinationStream = $null
    try {
        $destinationStream = [IO.File]::Open(
            $resolvedDestination,
            [IO.FileMode]::Create,
            [IO.FileAccess]::Write,
            [IO.FileShare]::None
        )
        foreach ($resolvedSource in $resolvedSources) {
            if (-not [IO.File]::Exists([string]$resolvedSource)) {
                throw "Merge source not found: $resolvedSource"
            }
            $sourceStream = [IO.File]::Open(
                [string]$resolvedSource,
                [IO.FileMode]::Open,
                [IO.FileAccess]::Read,
                [IO.FileShare]::Read
            )
            try {
                $sourceStream.CopyTo($destinationStream)
            }
            finally {
                $sourceStream.Dispose()
            }
        }
        $destinationStream.Flush($true)
    }
    finally {
        if ($destinationStream) {
            $destinationStream.Dispose()
        }
    }
}

function Invoke-ClusterMerge {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][int]$FileIndex
    )
    $file = $Config.Files[$FileIndex]
    $sources = New-Object 'System.Collections.Generic.List[string]'
    for ($i = 0; $i -lt $file.Chunks.Count; $i++) {
        $path = Get-ClusterChunkPath $Config $FileIndex $i
        if (-not (Test-ClusterLocalChunk $Config $FileIndex $i)) {
            throw "Cannot merge '$($file.name)': missing chunk $i."
        }
        $sources.Add($path)
    }
    $destination = Join-Path $Config.OutputPath $file.name
    $temporary = $destination + '.' + $Config.NodeId + '.merging'
    $intermediates = New-Object 'System.Collections.Generic.List[string]'
    try {
        $current = $sources.ToArray()
        $round = 0
        while ($current.Count -gt 40) {
            $next = New-Object 'System.Collections.Generic.List[string]'
            for ($offset = 0; $offset -lt $current.Count; $offset += 40) {
                $count = [Math]::Min(40, $current.Count - $offset)
                $intermediate = Join-Path $Config.CachePath (
                    "merge-{0}-{1}-{2}.tmp" -f $FileIndex, $round, $next.Count
                )
                Merge-File -Source $current[$offset..($offset + $count - 1)] `
                    -Destination $intermediate
                $intermediates.Add($intermediate)
                $next.Add($intermediate)
            }
            $current = $next.ToArray()
            $round++
        }
        Merge-File -Source $current -Destination $temporary
        if ((Get-Item -LiteralPath $temporary).Length -ne [long]$file.Length) {
            throw "Merged file length does not match the source for '$($file.name)'."
        }
        if ([System.IO.File]::Exists($destination)) {
            try {
                [System.IO.File]::Replace($temporary, $destination, $null)
            }
            catch {
                [System.IO.File]::Delete($destination)
                [System.IO.File]::Move($temporary, $destination)
            }
        }
        else {
            [System.IO.File]::Move($temporary, $destination)
        }
        [System.IO.File]::WriteAllText(
            (Join-Path $Config.RuntimePath ("merged-{0}.done" -f $FileIndex)),
            'done', [Text.Encoding]::ASCII
        )
    }
    finally {
        if ([System.IO.File]::Exists($temporary)) {
            [System.IO.File]::Delete($temporary)
        }
        foreach ($intermediate in $intermediates) {
            if ([System.IO.File]::Exists($intermediate)) {
                [System.IO.File]::Delete($intermediate)
            }
        }
    }
}

function Format-ClusterBytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KiB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Start-ClusterChild {
    param(
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [int]$Index = 0,
        [int]$FileIndex = -1,
        [string]$StdoutPath,
        [string]$StderrPath
    )
    $scriptLiteral = ConvertTo-ClusterLiteral $script:ClusterScriptPath
    $configLiteral = ConvertTo-ClusterLiteral $ConfigPath
    if ($Mode -eq 'Worker') {
        $command = "& $scriptLiteral -InternalMode Worker -ConfigPath $configLiteral -WorkerIndex $Index"
    }
    elseif ($Mode -eq 'Merge') {
        $command = "& $scriptLiteral -InternalMode Merge -ConfigPath $configLiteral -MergeFileIndex $FileIndex"
    }
    else {
        $command = "& $scriptLiteral -InternalMode Service -ConfigPath $configLiteral"
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = Join-Path $PSHOME 'powershell.exe'
    $startInfo.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $startInfo.WorkingDirectory = $PSScriptRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    $outputStream = [System.IO.File]::Create($StdoutPath)
    $errorStream = [System.IO.File]::Create($StderrPath)
    $process = New-Object System.Diagnostics.Process
    $started = $false
    try {
        $process.StartInfo = $startInfo
        if (-not $process.Start()) { throw 'Could not start the PowerShell worker process.' }
        $started = $true
        $script:ChildOutputTasks[$process.Id] = @{
            output = $process.StandardOutput.BaseStream.CopyToAsync($outputStream)
            error = $process.StandardError.BaseStream.CopyToAsync($errorStream)
            streams = @($outputStream, $errorStream)
        }
        return $process
    }
    catch {
        if ($started -and -not $process.HasExited) {
            $process.Kill()
            $process.WaitForExit()
        }
        $outputStream.Dispose()
        $errorStream.Dispose()
        $process.Dispose()
        throw
    }
}

function Complete-ClusterChildOutput {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Process]$Process)
    if (-not $script:ChildOutputTasks.ContainsKey($Process.Id)) { return }
    $tasks = $script:ChildOutputTasks[$Process.Id]
    try {
        [void]$tasks.output.GetAwaiter().GetResult()
        [void]$tasks.error.GetAwaiter().GetResult()
    }
    finally {
        foreach ($stream in $tasks.streams) { $stream.Dispose() }
        $script:ChildOutputTasks.Remove($Process.Id)
    }
}

function Start-ClusterDownload {
    $scriptPath = $script:ClusterScriptPath
    if ([string]::IsNullOrWhiteSpace($scriptPath)) {
        throw 'Run this command from ClusterDownload.ps1.'
    }
    $manifestFullPath = $ExecutionContext.SessionState.Path.
        GetUnresolvedProviderPathFromPSPath($ManifestPath)
    if (-not [System.IO.File]::Exists($manifestFullPath)) {
        throw "Manifest not found: $manifestFullPath"
    }
    $outputFullPath = [System.IO.Path]::GetFullPath($OutputPath)
    [System.IO.Directory]::CreateDirectory($outputFullPath) | Out-Null
    $manifest = Read-ClusterJsonFile $manifestFullPath
    if ([string]$manifest.sessionId -notmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw 'Manifest sessionId must contain 1-64 letters, digits, dot, underscore, or hyphen.'
    }
    if (-not $manifest.files -or @($manifest.files).Count -lt 1) {
        throw 'Manifest files must contain at least one { name, url } entry.'
    }
    $blockSizeMiB = 8
    if ($null -ne $manifest.blockSizeMiB) { $blockSizeMiB = [int]$manifest.blockSizeMiB }
    if ($blockSizeMiB -lt 1 -or $blockSizeMiB -gt 256) {
        throw 'Manifest blockSizeMiB must be between 1 and 256.'
    }
    $blockSize = [long]$blockSizeMiB * 1MB
    $files = New-Object 'System.Collections.Generic.List[object]'
    $seenNames = New-Object 'System.Collections.Generic.HashSet[string]' `
        ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($manifest.files)) {
        $name = [string]$entry.name
        $url = [string]$entry.url
        $uri = $null
        if ([string]::IsNullOrWhiteSpace($name) -or $name -in @('.', '..') -or
            [System.IO.Path]::GetFileName($name) -cne $name -or
            $name.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
            -not $seenNames.Add($name)) {
            throw "Invalid or duplicate destination file name: $name"
        }
        if (-not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -notin @('http', 'https')) {
            throw "Invalid HTTP(S) URL for '$name': $url"
        }
        Write-Output "Checking Range support: $name"
        $sourceInfo = Get-ClusterSourceInfo $url
        $sourceId = [string]$entry.sourceId
        if ([string]::IsNullOrWhiteSpace($sourceId)) {
            $stableUri = [System.UriBuilder]::new($uri)
            $stableUri.Query = ''
            $stableUri.Fragment = ''
            $sourceId = $stableUri.Uri.AbsoluteUri
        }
        $chunks = New-Object 'System.Collections.Generic.List[object]'
        $count = [int][Math]::Ceiling([double]$sourceInfo.Length / $blockSize)
        for ($i = 0; $i -lt $count; $i++) {
            $start = [long]$i * $blockSize
            $length = [Math]::Min($blockSize, [long]$sourceInfo.Length - $start)
            $chunks.Add([pscustomobject]@{ Start = $start; Length = $length })
        }
        $files.Add([pscustomobject]@{
            name = $name; sourceId = $sourceId
            url = $sourceInfo.Url; Length = [long]$sourceInfo.Length
            ETag = [string]$sourceInfo.ETag; Chunks = $chunks.ToArray()
        })
    }
    $sessionHash = Get-ClusterSessionHash -SessionId ([string]$manifest.sessionId) `
        -BlockSizeMiB $blockSizeMiB -Files $files.ToArray()

    if (-not (Test-ClusterAdministrator)) {
        $scriptLiteral = ConvertTo-ClusterLiteral $scriptPath
        $manifestLiteral = ConvertTo-ClusterLiteral $manifestFullPath
        $outputLiteral = ConvertTo-ClusterLiteral $outputFullPath
        $command = "& $scriptLiteral -ManifestPath $manifestLiteral -OutputPath $outputLiteral -DiscoveryPort $DiscoveryPort"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) `
            -Verb RunAs -ErrorAction Stop | Out-Null
        Write-Output 'UAC prompt accepted; the elevated downloader is starting.'
        return
    }

    $nodeId = [Guid]::NewGuid().ToString('N')
    $runtimePath = Join-Path $env:TEMP (Join-Path 'ClusterDownload' (Join-Path $sessionHash $nodeId))
    [System.IO.Directory]::CreateDirectory($runtimePath) | Out-Null
    $cachePath = Join-Path $outputFullPath (Join-Path '.cluster-cache' (Join-Path $sessionHash $nodeId))
    [System.IO.Directory]::CreateDirectory($cachePath) | Out-Null
    $port = Get-ClusterPort
    $localIp = Get-ClusterLocalIp
    $started = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $config = [pscustomobject]@{
        SessionHash = $sessionHash; SessionId = [string]$manifest.sessionId
        NodeId = $nodeId; Started = $started
        StartedUtc = [DateTime]::UtcNow; LocalIp = $localIp; Port = $port
        DiscoveryPort = $DiscoveryPort; ListenPrefix = "http://+:$port/"
        RuntimePath = $runtimePath; CachePath = $cachePath; OutputPath = $outputFullPath
        ReadyPath = (Join-Path $runtimePath 'ready.txt')
        ServiceLogPath = (Join-Path $runtimePath 'service.log')
        StatusPath = (Join-Path $runtimePath 'status.json')
        FailureReportPath = (Join-Path $runtimePath 'failure.json')
        Files = $files.ToArray()
    }
    $configPath = Join-Path $runtimePath 'config.json'
    Write-ClusterJsonFile $configPath $config

    $firewallNames = New-Object 'System.Collections.Generic.List[string]'
    $processes = New-Object 'System.Collections.Generic.List[object]'
    $mergeProcesses = @{}
    $mergeErrors = @{}
    $udp = $null
    $stopRequested = $false
    $nodePhase = 1
    $localComplete = $false
    $lastWaitLog = [DateTime]::MinValue
    $completionQuietSince = [DateTime]::MinValue
    $clusterStatus = $null
    $lastStatusSuccess = [DateTime]::MinValue
    $lastStatusPoll = [DateTime]::MinValue
    $lastLocalInventory = [DateTime]::MinValue
    $cachedLocalBytes = 0.0
    try {
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'info' -Event 'starting' `
            -Message 'Cluster node is starting.' `
            -Data @{ sessionHash = $sessionHash; outputPath = $outputFullPath }
        $udpRule = "ClusterDownload-$nodeId-UDP"
        New-NetFirewallRule -Name $udpRule -DisplayName "Cluster Download UDP $DiscoveryPort" `
            -Direction Inbound -Action Allow -Protocol UDP -LocalPort $DiscoveryPort `
            -Profile Any -RemoteAddress LocalSubnet -ErrorAction Stop | Out-Null
        $firewallNames.Add($udpRule)
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'info' -Event 'firewall_rule_added' `
            -Message 'Added temporary LAN-scoped UDP discovery rule.' `
            -Data @{ rule = $udpRule; port = $DiscoveryPort; remoteAddress = 'LocalSubnet' }
        $tcpRule = "ClusterDownload-$nodeId-TCP"
        New-NetFirewallRule -Name $tcpRule -DisplayName "Cluster Download HTTP TCP $port" `
            -Direction Inbound -Action Allow -Protocol TCP -LocalPort $port `
            -Profile Any -RemoteAddress LocalSubnet -ErrorAction Stop | Out-Null
        $firewallNames.Add($tcpRule)
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'info' -Event 'firewall_rule_added' `
            -Message 'Added temporary LAN-scoped HTTP transfer rule.' `
            -Data @{ rule = $tcpRule; port = $port; remoteAddress = 'LocalSubnet' }

        $service = Start-ClusterChild -Mode Service -ConfigPath $configPath `
            -StdoutPath (Join-Path $runtimePath 'service.stdout.log') `
            -StderrPath (Join-Path $runtimePath 'service.stderr.log')
        $processes.Add($service)
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not [System.IO.File]::Exists($config.ReadyPath) -and
            [DateTime]::UtcNow -lt $deadline) {
            $service.Refresh()
            if ($service.HasExited) {
                $service.WaitForExit()
                Complete-ClusterChildOutput $service
                $errorLog = Get-Content (Join-Path $runtimePath 'service.stderr.log') -Raw
                throw "HTTP service failed to start (exit $($service.ExitCode)): $errorLog"
            }
            Start-Sleep -Milliseconds 100
        }
        if (-not [System.IO.File]::Exists($config.ReadyPath)) {
            throw "HTTP service did not start. Diagnostics: $runtimePath"
        }
        $statusUrl = "http://${localIp}:$port/status"
        $logsUrl = "http://${localIp}:$port/logs?tail=100"
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'info' -Event 'service_ready' `
            -Message 'Status and log endpoints are available.' `
            -Data @{ statusUrl = $statusUrl; logsUrl = $logsUrl; runtimePath = $runtimePath }
        Write-Output "Status API: $statusUrl"
        Write-Output "Logs API: $logsUrl"
        Write-Output "Diagnostics: $runtimePath"

        foreach ($workerIndex in 0, 1) {
            $worker = Start-ClusterChild -Mode Worker -ConfigPath $configPath `
                -Index $workerIndex `
                -StdoutPath (Join-Path $runtimePath ("worker-{0}.stdout.log" -f $workerIndex)) `
                -StderrPath (Join-Path $runtimePath ("worker-{0}.stderr.log" -f $workerIndex))
            $processes.Add($worker)
        }

        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ExclusiveAddressUse = $false
        $udp.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::Socket,
            [Net.Sockets.SocketOptionName]::ReuseAddress, $true)
        $udp.Client.Bind([Net.IPEndPoint]::new([Net.IPAddress]::Any, $DiscoveryPort))
        $udp.Client.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP,
            [Net.Sockets.SocketOptionName]::MulticastTimeToLive, 1)
        $udp.Client.ReceiveTimeout = 100
        $udp.EnableBroadcast = $true
        try { $udp.JoinMulticastGroup([Net.IPAddress]::Parse('239.255.77.77')) }
        catch { Write-Verbose "Could not join discovery multicast group: $_" }
        $broadcastEndpoints = @(Get-ClusterBroadcastEndpoints -Port $DiscoveryPort)
        $broadcastTargets = @($broadcastEndpoints | ForEach-Object {
            $_.Address.ToString()
        })
        $multicast = [Net.IPEndPoint]::new([Net.IPAddress]::Parse('239.255.77.77'), $DiscoveryPort)
        $discoveryStats = [ordered]@{
            broadcastTargets = $broadcastTargets
            udpPacketsReceived = 0
            matchingAnnouncements = 0
            sessionMismatches = 0
            peerHttpUpdates = 0
            lastPeerUtc = ''
        }
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'info' `
            -Event 'discovery_ready' -Message 'UDP peer discovery is ready.' `
            -Data @{
                sessionHash = $sessionHash
                udpPort = $DiscoveryPort
                broadcastTargets = $broadcastTargets
                multicastAddress = $multicast.Address.ToString()
            }
        $lastAnnouncement = [DateTime]::MinValue
        $rateWindowAt = [DateTime]::UtcNow
        $rateWindowBytes = [long]0
        $totalRate = 0.0
        $lastLoggedProgressBucket = -1
        $lastHeartbeatWarning = [DateTime]::MinValue
        $lastProgressPercent = 0
        $lastProgressDisplay = [DateTime]::MinValue
        $progressLineVisible = $false
        $knownPeers = @{}

        while ($true) {
            for ($processIndex = 0; $processIndex -lt $processes.Count; $processIndex++) {
                $process = $processes[$processIndex]
                $process.Refresh()
                if ($process.HasExited) {
                    $process.WaitForExit()
                    Complete-ClusterChildOutput $process
                }
                if ($process.HasExited -and
                    ($processIndex -eq 0 -or $process.ExitCode -ne 0)) {
                    $logName = if ($processIndex -eq 0) {
                        'service.stderr.log'
                    } else {
                        "worker-$($processIndex - 1).stderr.log"
                    }
                    $log = Join-Path $runtimePath $logName
                    $logText = if ([System.IO.File]::Exists($log)) {
                        Get-Content -LiteralPath $log -Raw
                    } else { '' }
                    throw "A downloader child exited with code $($process.ExitCode). Diagnostics: $runtimePath ($log). $logText"
                }
            }
            if (([DateTime]::UtcNow - $lastAnnouncement).TotalSeconds -ge 1) {
                $packet = "CD2|$sessionHash|$nodeId|$port|$started|$nodePhase|$lastProgressPercent|$([long]$totalRate)"
                $bytes = [Text.Encoding]::UTF8.GetBytes($packet)
                foreach ($broadcastEndpoint in $broadcastEndpoints) {
                    $broadcastKey = "broadcast:$($broadcastEndpoint.Address)"
                    try {
                        [void]$udp.Send($bytes, $bytes.Length, $broadcastEndpoint)
                        if ($knownPeers.ContainsKey($broadcastKey)) {
                            $knownPeers.Remove($broadcastKey)
                            Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                                -NodeId $nodeId -Process 'main' -Level 'info' `
                                -Event 'broadcast_recovered' `
                                -Message 'UDP broadcast is working again.' `
                                -Data @{ address = $broadcastEndpoint.Address.ToString() }
                        }
                    }
                    catch {
                        if (-not $knownPeers.ContainsKey($broadcastKey)) {
                            $knownPeers[$broadcastKey] = $true
                            Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                                -NodeId $nodeId -Process 'main' -Level 'warning' `
                                -Event 'broadcast_failed' -Message $_.Exception.Message `
                                -Data @{ address = $broadcastEndpoint.Address.ToString() }
                        }
                    }
                }
                try { [void]$udp.Send($bytes, $bytes.Length, $multicast) }
                catch {
                    if (-not $knownPeers.ContainsKey('multicast-failed')) {
                        $knownPeers['multicast-failed'] = $true
                        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                            -NodeId $nodeId -Process 'main' -Level 'warning' `
                            -Event 'multicast_failed' -Message $_.Exception.Message `
                            -Data @{ address = $multicast.Address.ToString() }
                    }
                }
                $selfUri = Get-ClusterUri -Address '127.0.0.1' -Port $port `
                    -Route 'peer' -Query @{
                        node = $nodeId; ip = $localIp; port = $port; started = $started
                        phase = $nodePhase; percent = $lastProgressPercent
                        speed = [long]$totalRate
                        eta = $eta
                    }
                $selfResponse = $null
                try { $selfResponse = Get-ClusterHttpResponse $selfUri; $selfResponse.Dispose() }
                catch {
                    if (([DateTime]::UtcNow - $lastHeartbeatWarning).TotalSeconds -ge 10) {
                        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                            -NodeId $nodeId -Process 'main' -Level 'warning' `
                            -Event 'heartbeat_update_failed' -Message $_.Exception.Message
                        $lastHeartbeatWarning = [DateTime]::UtcNow
                    }
                }
                $lastAnnouncement = [DateTime]::UtcNow
            }
            try {
                $remote = [Net.IPEndPoint]::new([Net.IPAddress]::Any, 0)
                $packetBytes = $udp.Receive([ref]$remote)
                $fields = [Text.Encoding]::UTF8.GetString($packetBytes).Split('|')
                $discoveryStats.udpPacketsReceived++
                if (@(7, 8) -contains $fields.Count -and $fields[0] -eq 'CD2' -and
                    $fields[2] -ne $nodeId -and $fields[1] -ne $sessionHash) {
                    $discoveryStats.sessionMismatches++
                    $mismatchKey = "session-mismatch:$($fields[2])"
                    if (-not $knownPeers.ContainsKey($mismatchKey)) {
                        $knownPeers[$mismatchKey] = $true
                        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                            -NodeId $nodeId -Process 'main' -Level 'warning' `
                            -Event 'peer_session_mismatch' `
                            -Message 'Received a peer announcement for a different download session.' `
                            -Data @{
                                peerNodeId = $fields[2]
                                localSessionHash = $sessionHash.Substring(0, 12)
                                peerSessionHash = ([string]$fields[1]).Substring(
                                    0, [Math]::Min(12, ([string]$fields[1]).Length)
                                )
                                peerAddress = $remote.Address.ToString()
                            }
                    }
                }
                elseif (@(7, 8) -contains $fields.Count -and $fields[0] -eq 'CD2' -and
                    $fields[1] -eq $sessionHash -and $fields[2] -ne $nodeId) {
                    $discoveryStats.matchingAnnouncements++
                    $discoveryStats.lastPeerUtc = [DateTime]::UtcNow.ToString('o')
                    $peerUri = Get-ClusterUri -Address '127.0.0.1' -Port $port `
                        -Route 'peer' -Query @{
                            node = $fields[2]; ip = $remote.Address.ToString()
                            port = $fields[3]; started = $fields[4]
                            phase = $fields[5]; percent = $fields[6]
                            speed = if ($fields.Count -ge 8) { $fields[7] } else { 0 }
                            eta = '--:--:--'
                        }
                    $peerResponse = $null
                    try {
                        $peerResponse = Get-ClusterHttpResponse $peerUri
                        $peerResponse.Dispose()
                        $discoveryStats.peerHttpUpdates++
                        if (-not $knownPeers.ContainsKey([string]$fields[2])) {
                            $knownPeers[[string]$fields[2]] = $true
                            Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                                -NodeId $nodeId -Process 'main' -Level 'info' `
                                -Event 'peer_discovered' -Message 'Peer joined the session.' `
                                -Data @{ peerNodeId = [string]$fields[2]; address = $remote.Address.ToString() }
                        }
                    }
                    catch {
                        if (-not $knownPeers.ContainsKey("failed:$($fields[2])")) {
                            $knownPeers["failed:$($fields[2])"] = $true
                            Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                                -NodeId $nodeId -Process 'main' -Level 'warning' `
                                -Event 'peer_announcement_failed' -Message $_.Exception.Message `
                                -Data @{ peerNodeId = [string]$fields[2] }
                        }
                    }
                }
            }
            catch [System.Net.Sockets.SocketException] {
                if ($_.Exception.SocketErrorCode -ne [Net.Sockets.SocketError]::TimedOut) { throw }
            }

            $totalLength = [double](($files | ForEach-Object { $_.Length } | Measure-Object -Sum).Sum)
            if (([DateTime]::UtcNow - $lastLocalInventory).TotalSeconds -ge 1) {
                $cachedLocalBytes = 0.0
                foreach ($fileIndex in 0..($files.Count - 1)) {
                    for ($chunkIndex = 0; $chunkIndex -lt $files[$fileIndex].Chunks.Count; $chunkIndex++) {
                        if (Test-ClusterLocalChunk $config $fileIndex $chunkIndex) {
                            $cachedLocalBytes += [double]$files[$fileIndex].Chunks[$chunkIndex].Length
                        }
                    }
                }
                $lastLocalInventory = [DateTime]::UtcNow
            }
            $localBytes = $cachedLocalBytes
            $activeBytes = [long]0
            $aggregateTransferred = [long]0
            foreach ($workerStatus in @(Get-ChildItem -LiteralPath $runtimePath -Filter 'worker-*.json' `
                -ErrorAction SilentlyContinue)) {
                try {
                    $snapshot = Read-ClusterJsonFile $workerStatus.FullName
                    $activeBytes += [long]$snapshot.currentBytes
                    $aggregateTransferred += [long]$snapshot.bytesTransferred
                    if ($snapshot.error) { throw [InvalidOperationException]$snapshot.error }
                }
                catch {
                    if ($_.Exception -is [InvalidOperationException]) { throw }
                }
            }
            $now = [DateTime]::UtcNow
            $elapsed = ($now - $rateWindowAt).TotalSeconds
            if ($elapsed -ge 1) {
                $delta = [Math]::Max(0, $aggregateTransferred - $rateWindowBytes)
                $totalRate = $delta / $elapsed
                $rateWindowBytes = $aggregateTransferred
                $rateWindowAt = $now
            }
            $displayBytes = [Math]::Min($totalLength, $localBytes + $activeBytes)
            $percent = if ($totalLength -gt 0) {
                [int][Math]::Floor(100 * $displayBytes / $totalLength)
            } else { 100 }
            $etaRemaining = [Math]::Max(0, $totalLength - $localBytes - $activeBytes)
            $eta = if ($totalRate -gt 0 -and $etaRemaining -gt 0) {
                [TimeSpan]::FromSeconds($etaRemaining / $totalRate).ToString('hh\:mm\:ss')
            } else { '--:--:--' }
            $displayRate = $totalRate
            $displayEtaRemaining = $etaRemaining
            $displayNodeCount = 1
            $clusterStatusFreshForDisplay = $null -ne $clusterStatus -and
                ([DateTime]::UtcNow - $lastStatusSuccess).TotalSeconds -le 3
            if ($clusterStatusFreshForDisplay) {
                $displayNodeCount = [Math]::Max(1, [int]$clusterStatus.nodeCount)
                if ([long]$clusterStatus.speedBytesPerSecond -gt 0) {
                    $displayRate = [double]$clusterStatus.speedBytesPerSecond
                }
                if ([long]$clusterStatus.completedBytes -ge 0 -and
                    [long]$clusterStatus.totalBytes -gt 0) {
                    $displayEtaRemaining = [Math]::Max(
                        0,
                        [double]$clusterStatus.totalBytes - [double]$clusterStatus.completedBytes
                    )
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$clusterStatus.eta) -and
                    [string]$clusterStatus.eta -ne '--:--:--') {
                    $eta = [string]$clusterStatus.eta
                }
            }
            if ($eta -eq '--:--:--' -and $displayRate -gt 0 -and $displayEtaRemaining -gt 0) {
                $eta = [TimeSpan]::FromSeconds(
                    $displayEtaRemaining / $displayRate
                ).ToString('hh\:mm\:ss')
            }
            $lastProgressPercent = $percent
            $progressBucket = [int][Math]::Floor($percent / 10)
            if ($progressBucket -gt $lastLoggedProgressBucket) {
                Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                    -NodeId $nodeId -Process 'main' -Level 'info' -Event 'progress' `
                    -Message 'Local download progress changed.' `
                    -Data @{
                        percent = $percent
                        completedBytes = [long]$localBytes
                        activeBytes = $activeBytes
                        totalBytes = [long]$totalLength
                        speedBytesPerSecond = [long]$totalRate
                        eta = $eta
                    }
                $lastLoggedProgressBucket = $progressBucket
            }
            if (($now - $lastProgressDisplay).TotalMilliseconds -ge 250) {
                $barWidth = 28
                $filledWidth = [int][Math]::Floor($barWidth * $percent / 100)
                $bar = ('#' * $filledWidth) + ('-' * ($barWidth - $filledWidth))
                $escape = [string][char]27
                $prefix = if ($progressLineVisible) { "$escape[1A$escape[2K" } else { '' }
                $progressLine = '{0}{1}[96m{2,3}%{1}[0m [{3}] {4}/{5} | {6}/s | ETA {7} | Nodes: {8}' -f `
                    $prefix, $escape, $percent, $bar,
                    (Format-ClusterBytes $displayBytes),
                    (Format-ClusterBytes $totalLength),
                    (Format-ClusterBytes $displayRate), $eta, $displayNodeCount
                Write-Output $progressLine
                $progressLineVisible = $true
                $lastProgressDisplay = $now
            }

            for ($fileIndex = 0; $fileIndex -lt $files.Count; $fileIndex++) {
                $mergedMarker = Join-Path $runtimePath ("merged-{0}.done" -f $fileIndex)
                if ([System.IO.File]::Exists($mergedMarker) -or $mergeProcesses.ContainsKey($fileIndex)) {
                    if ($mergeProcesses.ContainsKey($fileIndex)) {
                        $mergeProcesses[$fileIndex].Refresh()
                        if ($mergeProcesses[$fileIndex].HasExited) {
                            $mergeProcesses[$fileIndex].WaitForExit()
                            Complete-ClusterChildOutput $mergeProcesses[$fileIndex]
                            if ($mergeProcesses[$fileIndex].ExitCode -ne 0) {
                                $mergeErrors[$fileIndex] = Get-Content `
                                    (Join-Path $runtimePath ("merge-{0}.stderr.log" -f $fileIndex)) -Raw
                                Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                                    -NodeId $nodeId -Process 'main' -Level 'error' `
                                    -Event 'merge_failed' -Message $mergeErrors[$fileIndex] `
                                    -Data @{ fileName = $files[$fileIndex].name }
                                throw "Merge failed for '$($files[$fileIndex].name)': $($mergeErrors[$fileIndex])"
                            }
                            Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                                -NodeId $nodeId -Process 'main' -Level 'info' `
                                -Event 'merge_completed' -Message 'File merge completed.' `
                                -Data @{ fileName = $files[$fileIndex].name }
                            $mergeProcesses.Remove($fileIndex)
                        }
                    }
                    continue
                }
                $fileReady = $true
                for ($chunkIndex = 0; $chunkIndex -lt $files[$fileIndex].Chunks.Count; $chunkIndex++) {
                    if (-not (Test-ClusterLocalChunk $config $fileIndex $chunkIndex)) {
                        $fileReady = $false
                        break
                    }
                }
                if ($fileReady) {
                    $merge = Start-ClusterChild -Mode Merge -ConfigPath $configPath `
                        -FileIndex $fileIndex `
                        -StdoutPath (Join-Path $runtimePath ("merge-{0}.stdout.log" -f $fileIndex)) `
                        -StderrPath (Join-Path $runtimePath ("merge-{0}.stderr.log" -f $fileIndex))
                    $mergeProcesses[$fileIndex] = $merge
                    Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                        -NodeId $nodeId -Process 'main' -Level 'info' `
                        -Event 'merge_started' -Message 'File merge started.' `
                        -Data @{ fileName = $files[$fileIndex].name }
                }
            }
            $workersComplete = $true
            foreach ($process in @($processes | Select-Object -Skip 1)) {
                $process.Refresh()
                if (-not $process.HasExited) { $workersComplete = $false }
            }
            $allFilesMerged = $true
            for ($fileIndex = 0; $fileIndex -lt $files.Count; $fileIndex++) {
                if (-not [System.IO.File]::Exists(
                    (Join-Path $runtimePath ("merged-{0}.done" -f $fileIndex))
                )) {
                    $allFilesMerged = $false
                    break
                }
            }
            $localComplete = $workersComplete -and $allFilesMerged -and
                $mergeProcesses.Count -eq 0
            $nodePhase = if ($localComplete) { 2 } else { 1 }

            if (([DateTime]::UtcNow - $lastStatusPoll).TotalSeconds -ge 1) {
                $statusResponse = $null
                try {
                    $statusResponse = Get-ClusterHttpResponse `
                        -Uri "http://127.0.0.1:$port/status" -TimeoutMilliseconds 3000
                    $clusterStatus = Read-ClusterResponseJson $statusResponse
                    $lastStatusSuccess = [DateTime]::UtcNow
                }
                catch {
                    if (([DateTime]::UtcNow - $lastWaitLog).TotalSeconds -ge 10) {
                        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                            -NodeId $nodeId -Process 'main' -Level 'warning' `
                            -Event 'status_query_failed' -Message $_.Exception.Message
                        $lastWaitLog = [DateTime]::UtcNow
                    }
                }
                finally {
                    if ($statusResponse) { $statusResponse.Dispose() }
                }
                $lastStatusPoll = [DateTime]::UtcNow
            }
            $clusterStatusFresh = $null -ne $clusterStatus -and
                ([DateTime]::UtcNow - $lastStatusSuccess).TotalSeconds -le 3
            $otherNodes = @()
            $allOtherNodesComplete = $false
            if ($clusterStatusFresh -and $clusterStatus.coordinatorId) {
                $otherNodes = @($clusterStatus.nodes | Where-Object {
                    $_.nodeId -ne $nodeId
                })
                $allOtherNodesComplete = @($otherNodes | Where-Object {
                    $_.phase -ne 2
                }).Count -eq 0
            }
            $completionGraceElapsed = $false
            if ($localComplete -and $clusterStatusFresh -and $allOtherNodesComplete) {
                if ($completionQuietSince -eq [DateTime]::MinValue) {
                    $completionQuietSince = [DateTime]::UtcNow
                    Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                        -NodeId $nodeId -Process 'main' -Level 'info' `
                        -Event 'completion_grace_started' `
                        -Message 'All connected nodes are complete; keeping the service online briefly for joining peers.'
                }
                $completionGraceElapsed = (
                    [DateTime]::UtcNow - $completionQuietSince
                ).TotalSeconds -ge 10
            } else {
                $completionQuietSince = [DateTime]::MinValue
            }
            $localPhaseName = 'Downloading'
            if ($localComplete) {
                $localPhaseName = 'WaitingForPeers'
                if ($allOtherNodesComplete -and $clusterStatusFresh -and
                    $completionGraceElapsed) {
                    $localPhaseName = 'Complete'
                }
            }
            $currentNodeCount = 1
            $currentNodes = @()
            if ($clusterStatus) {
                $currentNodeCount = [int]$clusterStatus.nodeCount
                $currentNodes = @($clusterStatus.nodes)
            }
            $clusterStatusSpeed = [long]$totalRate
            $clusterStatusEta = $eta
            if ($clusterStatusFresh -and [long]$clusterStatus.speedBytesPerSecond -gt 0) {
                $clusterStatusSpeed = [long]$clusterStatus.speedBytesPerSecond
            }
            if ($clusterStatusFresh -and -not [string]::IsNullOrWhiteSpace([string]$clusterStatus.eta)) {
                $clusterStatusEta = [string]$clusterStatus.eta
            }
            $currentStatus = [ordered]@{
                updatedUtc = [DateTime]::UtcNow.ToString('o')
                sessionHash = $sessionHash
                sessionId = [string]$manifest.sessionId
                nodeId = $nodeId
                phase = $localPhaseName
                localComplete = $localComplete
                percent = $percent
                completedBytes = [long]$localBytes
                activeBytes = $activeBytes
                totalBytes = [long]$totalLength
                speedBytesPerSecond = $clusterStatusSpeed
                speed = $clusterStatusSpeed
                eta = $clusterStatusEta
                nodeCount = $currentNodeCount
                nodes = $currentNodes
                discovery = $discoveryStats
                statusUrl = $statusUrl
                logsUrl = $logsUrl
                runtimePath = $runtimePath
                failureReportPath = $config.FailureReportPath
            }
            Write-ClusterJsonFile -Path $config.StatusPath -Value $currentStatus

            if ($localComplete -and $clusterStatusFresh -and $allOtherNodesComplete -and
                $completionGraceElapsed) {
                Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                    -NodeId $nodeId -Process 'main' -Level 'info' `
                    -Event 'cluster_complete' `
                    -Message 'Local files are merged and all currently connected peers completed.' `
                    -Data @{ peerCount = $otherNodes.Count }
                $currentStatus.phase = 'Complete'
                Write-ClusterJsonFile -Path $config.StatusPath -Value $currentStatus
                break
            }
            if ($localComplete -and
                ([DateTime]::UtcNow - $lastWaitLog).TotalSeconds -ge 10) {
                Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                    -NodeId $nodeId -Process 'main' -Level 'info' `
                    -Event 'waiting_for_peers' `
                    -Message 'Local download is complete; keeping the HTTP service online for peers.' `
                    -Data @{ peers = @($otherNodes | Where-Object { $_.phase -ne 2 } |
                        ForEach-Object { $_.nodeId }) }
                $lastWaitLog = [DateTime]::UtcNow
            }
            $mainLoopDelayMs = if ($localComplete) { 1000 } else { 250 }
            Start-Sleep -Milliseconds $mainLoopDelayMs
        }
        $escape = [string][char]27
        $progressPrefix = if ($progressLineVisible) { "$escape[1A$escape[2K" } else { '' }
        Write-Output "${progressPrefix}Download complete. Files are in $outputFullPath"
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'info' -Event 'completed' `
            -Message 'Cluster download and peer completion barrier succeeded.'
        $stopRequested = $true
    }
    catch {
        $nodePhase = 3
        $errorMessage = $_.Exception.ToString()
        Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
            -NodeId $nodeId -Process 'main' -Level 'error' -Event 'failed' `
            -Message $_.Exception.Message
        $reportPath = Write-ClusterFailureReport -Config $config `
            -Process 'main' -Message $errorMessage
        [void](Write-ClusterJsonFile -Path $config.StatusPath -Value ([ordered]@{
            updatedUtc = [DateTime]::UtcNow.ToString('o')
            sessionHash = $sessionHash
            nodeId = $nodeId
            phase = 'Failed'
            localComplete = $localComplete
            error = [regex]::Replace($_.Exception.Message, '(?i)https?://[^\s''"<>]+', '[url]')
            statusUrl = $statusUrl
            logsUrl = $logsUrl
            runtimePath = $runtimePath
            failureReportPath = $reportPath
        }))
        Write-Output "Cluster download failed. Failure report: $reportPath"
        throw
    }
    finally {
        if ($udp) { $udp.Dispose() }
        foreach ($process in $processes) {
            $process.Refresh()
            if (-not $process.HasExited) {
                Stop-Process -Id $process.Id -ErrorAction SilentlyContinue
                $process.WaitForExit()
            }
            Complete-ClusterChildOutput $process
        }
        foreach ($process in @($mergeProcesses.Values)) {
            $process.Refresh()
            if (-not $process.HasExited) {
                Stop-Process -Id $process.Id -ErrorAction SilentlyContinue
                $process.WaitForExit()
            }
            Complete-ClusterChildOutput $process
        }
        foreach ($rule in $firewallNames) {
            try {
                Remove-NetFirewallRule -Name $rule -ErrorAction Stop
                Write-ClusterLog -Path (Join-Path $runtimePath 'events-main.jsonl') `
                    -NodeId $nodeId -Process 'main' -Level 'info' `
                    -Event 'firewall_rule_removed' -Message 'Removed temporary firewall rule.' `
                    -Data @{ rule = $rule }
            }
            catch { Write-Warning "Could not remove temporary firewall rule '$rule': $($_.Exception.Message)" }
        }
        if (-not $stopRequested) {
            if ($progressLineVisible) { Write-Output '' }
            Write-Output "This node stopped. Runtime diagnostics: $runtimePath"
        }
    }
}

if ($InternalMode) {
    if (-not [System.IO.File]::Exists($ConfigPath)) { throw "Runtime config not found: $ConfigPath" }
    $config = Read-ClusterJsonFile $ConfigPath
    switch ($InternalMode) {
        'Service' { Invoke-ClusterService -Config $config; exit 0 }
        'Worker' { Invoke-ClusterWorker -Config $config -Index $WorkerIndex; exit 0 }
        'Merge' { Invoke-ClusterMerge -Config $config -FileIndex $MergeFileIndex; exit 0 }
    }
    exit 0
}

Start-ClusterDownload
