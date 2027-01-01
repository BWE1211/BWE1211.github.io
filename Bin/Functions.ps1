# Lanzou direct-link resolution and EasyNote cache helpers.
# Receive-FileWithProgress and Get-Utf8Json.

function Get-Utf8Json {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Uri
    )

    $response = Invoke-WebRequest -Uri $Uri -Method Get -UseBasicParsing -ErrorAction Stop
    $jsonText = [System.Text.Encoding]::UTF8.GetString(
        $response.RawContentStream.ToArray()
    )
    return ConvertFrom-Json -InputObject $jsonText -ErrorAction Stop
}

function Receive-FileWithProgress {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url,
        [Parameter(Mandatory = $true)]
        [string]$Destination
    )

    $request = [System.Net.HttpWebRequest]::Create([Uri]$Url)
    $request.Method = "GET"
    $request.AllowAutoRedirect = $true
    $request.Timeout = 60000
    $request.ReadWriteTimeout = 30000
    $response = $null
    $source = $null
    $target = $null
    $temporaryPath = $Destination + ".download"
    try {
        $response = $request.GetResponse()
        $source = $response.GetResponseStream()
        $target = [System.IO.File]::Open(
            $temporaryPath,
            [System.IO.FileMode]::Create,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None
        )
        $totalBytes = [long]$response.ContentLength
        $receivedBytes = [long]0
        $lastReport = [DateTime]::UtcNow
        $lastBytes = [long]0
        $speed = 0.0
        $buffer = New-Object byte[] 262144
        while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $target.Write($buffer, 0, $read)
            $receivedBytes += $read
            $now = [DateTime]::UtcNow
            $elapsed = ($now - $lastReport).TotalSeconds
            if ($elapsed -ge 1) {
                $speed = ($receivedBytes - $lastBytes) / $elapsed
                $lastBytes = $receivedBytes
                $lastReport = $now
                $percent = if ($totalBytes -gt 0) {
                    [int][Math]::Min(100, [Math]::Floor(100.0 * $receivedBytes / $totalBytes))
                } else { 0 }
                $eta = if ($speed -gt 0 -and $totalBytes -gt $receivedBytes) {
                    [TimeSpan]::FromSeconds(($totalBytes - $receivedBytes) / $speed).
                        ToString("hh\:mm\:ss")
                } else { "--:--:--" }
                Write-Progress -Activity "Downloading selected package" `
                    -Status ("{0}% | {1:N2} MiB/s | ETA {2}" -f
                        $percent, ($speed / 1MB), $eta) `
                    -PercentComplete $percent
            }
        }
        $target.Flush()
        if ($totalBytes -ge 0 -and $receivedBytes -ne $totalBytes) {
            throw "Download ended early ($receivedBytes/$totalBytes bytes)."
        }
        $target.Dispose()
        $target = $null
        if ([System.IO.File]::Exists($Destination)) {
            [System.IO.File]::Delete($Destination)
        }
        [System.IO.File]::Move($temporaryPath, $Destination)
    }
    finally {
        if ($target) { $target.Dispose() }
        if ($source) { $source.Dispose() }
        if ($response) { $response.Dispose() }
        if ([System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
        Write-Progress -Activity "Downloading selected package" -Completed
    }
}

function ConvertTo-Literal {
    param([Parameter(Mandatory = $true)][string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function Write-AutoMQSLFailureReport {
    param(
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][string]$Message,
        [Nullable[int]]$ExitCode,
        [DateTime]$SinceUtc = [DateTime]::MinValue
    )
    $reportDirectory = Join-Path $env:TEMP 'AutoMQSL'
    [System.IO.Directory]::CreateDirectory($reportDirectory) | Out-Null
    $reportPath = Join-Path $reportDirectory (
        'failure-{0}.json' -f [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
    )
    $clusterReport = $null
    $clusterReportRoot = Join-Path $env:TEMP 'ClusterDownload'
    if ([System.IO.Directory]::Exists($clusterReportRoot)) {
        $latestReport = Get-ChildItem -LiteralPath $clusterReportRoot -Filter 'failure.json' `
            -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -ge $SinceUtc.ToUniversalTime().AddSeconds(-1) } |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if ($latestReport) { $clusterReport = $latestReport.FullName }
    }
    $report = [ordered]@{
        timestamp = [DateTime]::UtcNow.ToString('o')
        stage = $Stage
        message = [regex]::Replace($Message, '(?i)https?://[^\s''"<>]+', '[url]')
        exitCode = $ExitCode
        clusterFailureReport = $clusterReport
    }
    [System.IO.File]::WriteAllText(
        $reportPath,
        (ConvertTo-Json -InputObject $report -Depth 4),
        (New-Object System.Text.UTF8Encoding($false))
    )
    return $reportPath
}

function Get-LanzouCacheName {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [AllowEmptyString()]
        [Parameter(Mandatory = $true)][string]$Password,
        [string]$Context = ''
    )

    $identity = $Url + "`n" + $Password
    if (-not [string]::IsNullOrWhiteSpace($Context)) {
        $identity = "package:$Context`n" + $identity
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $key = ([BitConverter]::ToString(
            $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identity))
        )).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
    return 'lanzou_cache_' + $key
}

function Get-EasyNoteCacheContent {
    param(
        [Parameter(Mandatory = $true)][string]$Password
    )

    $body = @{
        action = 'decrypt'
        password = $Password
    } | ConvertTo-Json -Compress
    $response = Invoke-RestMethod `
        -Method Post `
        -Uri 'https://note.qninq.cn/bweworkspace' `
        -ContentType 'application/json; charset=utf-8' `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
        -ErrorAction Stop

    if ($response.error) {
        throw 'EasyNote could not decrypt the shared cache note. Check EASYNOTE_CACHE_PASSWORD.'
    }
    if (-not $response.PSObject.Properties['content']) {
        throw 'EasyNote decrypt response did not contain note content.'
    }
    return [string]$response.content
}

function Set-EasyNoteCacheContent {
    param(
        [Parameter(Mandatory = $true)][string]$Content,
        [Parameter(Mandatory = $true)][string]$Password
    )

    $body = @{
        action = 'save'
        content = $Content
        password = $Password
    } | ConvertTo-Json -Compress
    $response = Invoke-RestMethod `
        -Method Post `
        -Uri 'https://note.qninq.cn/bweworkspace' `
        -ContentType 'application/json; charset=utf-8' `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
        -ErrorAction Stop

    if ($response.status -ne 'ok') {
        throw 'EasyNote did not confirm saving the shared cache note.'
    }
}

function Get-EasyNotePagesCacheContent {
    param(
        [string]$Token = $env:NOTE_API_TOKEN,
        [string]$Name = 'bweworkspace'
    )

    if ([string]::IsNullOrWhiteSpace($Token)) {
        return $null
    }

    try {
        $response = Invoke-RestMethod `
            -Method Get `
            -Uri ('https://easynote-pages.pages.dev/api/{0}' -f [uri]::EscapeDataString($Name)) `
            -Headers @{ Authorization = "Bearer $Token" } `
            -ErrorAction Stop
    }
    catch {
        $statusCode = 0
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($statusCode -eq 404) {
            return ''
        }
        throw
    }

    if ($response.PSObject.Properties['status'] -and $response.status -ne 'ok') {
        throw 'EasyNote Pages backup returned an unsuccessful read response.'
    }
    if (-not $response.PSObject.Properties['content']) {
        throw 'EasyNote Pages backup response did not contain note content.'
    }
    return [string]$response.content
}

function Set-EasyNotePagesCacheContent {
    param(
        [Parameter(Mandatory = $true)][string]$Content,
        [string]$Token = $env:NOTE_API_TOKEN,
        [string]$Name = 'bweworkspace'
    )

    if ([string]::IsNullOrWhiteSpace($Token)) {
        throw 'NOTE_API_TOKEN is required to write the EasyNote Pages backup.'
    }

    $body = @{ action = 'save'; content = $Content } | ConvertTo-Json -Compress
    $response = Invoke-RestMethod `
        -Method Post `
        -Uri ('https://easynote-pages.pages.dev/{0}' -f [uri]::EscapeDataString($Name)) `
        -Headers @{ Authorization = "Bearer $Token" } `
        -ContentType 'application/json; charset=utf-8' `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
        -ErrorAction Stop

    if ($response.status -ne 'ok') {
        throw 'EasyNote Pages backup did not confirm saving the note.'
    }
}

function Get-LanzouCacheCreatedAt {
    param(
        $Entry,
        [DateTimeOffset]$Now,
        [TimeSpan]$Lifetime
    )

    $createdAt = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse(
        [string]$Entry.createdUtc,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$createdAt
    )) {
        return $null
    }

    $age = $Now - $createdAt
    if ($age -lt [TimeSpan]::Zero -or $age -ge $Lifetime) {
        return $null
    }

    $expiresAt = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse(
        [string]$Entry.expiresUtc,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$expiresAt
    ) -and $expiresAt -le $Now) {
        return $null
    }
    return $createdAt
}

function Get-LanzouCachedUrl {
    param(
        [Parameter(Mandatory = $true)][string]$CacheKey,
        [AllowEmptyString()][string]$Password,
        [string]$BackupToken = $env:NOTE_API_TOKEN,
        [timespan]$Lifetime = ([timespan]::FromHours(2))
    )

    $beginMarker = '<!-- AutoMQSL Lanzou cache v1:begin -->'
    $endMarker = '<!-- AutoMQSL Lanzou cache v1:end -->'
    $sources = @()
    $readErrors = @()
    if (-not [string]::IsNullOrWhiteSpace($Password)) {
        try {
            $sources += [pscustomobject]@{
                Name = 'bweworkspace'
                Content = Get-EasyNoteCacheContent -Password $Password
            }
        }
        catch {
            $readErrors += $_.Exception.Message
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($BackupToken)) {
        try {
            $backupContent = Get-EasyNotePagesCacheContent -Token $BackupToken
            if ($null -ne $backupContent) {
                $sources += [pscustomobject]@{
                    Name = 'EasyNote Pages backup'
                    Content = $backupContent
                }
            }
        }
        catch {
            $readErrors += $_.Exception.Message
        }
    }

    $now = [DateTimeOffset]::UtcNow
    $newestEntry = $null
    foreach ($source in $sources) {
        $noteText = [string]$source.Content
        $begin = $noteText.IndexOf($beginMarker, [StringComparison]::Ordinal)
        $end = $noteText.IndexOf($endMarker, [StringComparison]::Ordinal)
        if ($begin -lt 0 -or $end -le $begin) {
            continue
        }

        $jsonStart = $begin + $beginMarker.Length
        $jsonText = $noteText.Substring($jsonStart, $end - $jsonStart).Trim()
        try {
            $cache = ConvertFrom-Json -InputObject $jsonText -ErrorAction Stop
        }
        catch {
            Write-Verbose "Lanzou cache block in $($source.Name) is invalid JSON."
            continue
        }
        if (-not $cache.entries -or -not $cache.entries.PSObject.Properties[$CacheKey]) {
            continue
        }

        $entry = $cache.entries.PSObject.Properties[$CacheKey].Value
        $cachedUri = $null
        if (-not [Uri]::TryCreate([string]$entry.url, [UriKind]::Absolute, [ref]$cachedUri) -or
            $cachedUri.Scheme -notin @('http', 'https')) {
            continue
        }
        $createdAt = Get-LanzouCacheCreatedAt -Entry $entry -Now $now -Lifetime $Lifetime
        if ($null -ne $createdAt -and
            ($null -eq $newestEntry -or $createdAt -gt $newestEntry.CreatedAt)) {
            $newestEntry = [pscustomobject]@{
                Url = $cachedUri.AbsoluteUri
                CreatedAt = $createdAt
            }
        }
    }

    if ($sources.Count -eq 0 -and $readErrors.Count -gt 0) {
        throw ($readErrors -join ' | ')
    }
    if ($newestEntry) {
        return $newestEntry.Url
    }
    return $null
}

function Test-LanzouDirectUrl {
    param([Parameter(Mandatory = $true)][string]$Url)

    $request = [System.Net.HttpWebRequest]::Create([Uri]$Url)
    $request.Method = 'GET'
    $request.AllowAutoRedirect = $true
    $request.KeepAlive = $false
    $request.Timeout = 10000
    $request.ReadWriteTimeout = 10000
    $request.AddRange(0, 1)
    $response = $null
    try {
        $response = $request.GetResponse()
        $statusCode = [int]$response.StatusCode
        if ($statusCode -in @(200, 206)) {
            return $true
        }
        Write-Verbose "Cached Lanzou URL returned HTTP $statusCode for the byte-range probe."
        return $false
    }
    catch [System.Net.WebException] {
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($statusCode) {
            Write-Verbose "Cached Lanzou URL returned HTTP $statusCode for the byte-range probe."
        }
        else {
            Write-Verbose "Cached Lanzou URL failed the byte-range probe: $($_.Exception.Message)"
        }
        return $false
    }
    finally {
        if ($response) {
            $response.Dispose()
        }
    }
}

function Update-LanzouCacheText {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$NoteText,
        [Parameter(Mandatory = $true)][string]$CacheKey,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][DateTimeOffset]$Now,
        [Parameter(Mandatory = $true)][timespan]$Lifetime
    )

    $beginMarker = '<!-- AutoMQSL Lanzou cache v1:begin -->'
    $endMarker = '<!-- AutoMQSL Lanzou cache v1:end -->'
    $begin = $noteText.IndexOf($beginMarker, [StringComparison]::Ordinal)
    $end = $noteText.IndexOf($endMarker, [StringComparison]::Ordinal)
    $entries = @{}

    if ($begin -ge 0 -and $end -gt $begin) {
        $jsonStart = $begin + $beginMarker.Length
        $jsonText = $noteText.Substring($jsonStart, $end - $jsonStart).Trim()
        try {
            $cache = ConvertFrom-Json -InputObject $jsonText -ErrorAction Stop
            if ($cache.entries) {
                foreach ($property in $cache.entries.PSObject.Properties) {
                    if ($null -ne (Get-LanzouCacheCreatedAt -Entry $property.Value `
                        -Now $Now -Lifetime $Lifetime)) {
                        $entries[$property.Name] = @{
                            url = [string]$property.Value.url
                            createdUtc = [string]$property.Value.createdUtc
                            expiresUtc = [string]$property.Value.expiresUtc
                        }
                    }
                }
            }
        }
        catch {
            throw 'Cannot update bweworkspace because its existing Lanzou cache block is malformed.'
        }
    }

    $entries[$CacheKey] = @{
        url = $Url
        createdUtc = $Now.ToString('o')
        expiresUtc = $Now.Add($Lifetime).ToString('o')
    }
    $cacheJson = ConvertTo-Json -InputObject @{
        version = 1
        entries = $entries
    } -Depth 8 -Compress
    $cacheBlock = $beginMarker + "`r`n" + $cacheJson + "`r`n" + $endMarker

    if ($begin -ge 0 -and $end -gt $begin) {
        $prefix = $noteText.Substring(0, $begin)
        $suffixStart = $end + $endMarker.Length
        $suffix = $noteText.Substring($suffixStart)
        $updatedText = $prefix + $cacheBlock + $suffix
    }
    else {
        $separator = if ([string]::IsNullOrEmpty($noteText) -or $noteText.EndsWith("`n")) { '' } else { "`r`n" }
        $updatedText = $noteText + $separator + $cacheBlock
    }

    return $updatedText
}

function Set-LanzouCachedUrl {
    param(
        [AllowEmptyString()][string]$Password,
        [Parameter(Mandatory = $true)][string]$CacheKey,
        [Parameter(Mandatory = $true)][string]$Url,
        [timespan]$Lifetime = ([timespan]::FromHours(2)),
        [string]$BackupToken = $env:NOTE_API_TOKEN
    )

    $now = [DateTimeOffset]::UtcNow
    $successCount = 0
    $failures = @()
    if (-not [string]::IsNullOrWhiteSpace($Password)) {
        try {
            $primaryText = Get-EasyNoteCacheContent -Password $Password
            $updatedPrimary = Update-LanzouCacheText -NoteText $primaryText `
                -CacheKey $CacheKey -Url $Url -Now $now -Lifetime $Lifetime
            Set-EasyNoteCacheContent -Content $updatedPrimary -Password $Password
            $successCount++
        }
        catch {
            $failures += 'Primary encrypted note write failed.'
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($BackupToken)) {
        try {
            $backupText = Get-EasyNotePagesCacheContent -Token $BackupToken
            if ($null -eq $backupText) {
                $backupText = ''
            }
            $updatedBackup = Update-LanzouCacheText -NoteText $backupText `
                -CacheKey $CacheKey -Url $Url -Now $now -Lifetime $Lifetime
            Set-EasyNotePagesCacheContent -Content $updatedBackup -Token $BackupToken
            $successCount++
        }
        catch {
            $failures += 'EasyNote Pages backup write failed.'
        }
    }

    if ($successCount -eq 0) {
        throw "Could not save Lanzou cache: $($failures -join ' ') Configure EASYNOTE_CACHE_PASSWORD and/or NOTE_API_TOKEN."
    }
    if ($failures.Count -gt 0) {
        Write-Warning 'Lanzou cache was saved to one note service, but the other configured service could not be updated.'
    }
}

function Get-LanzouField {
    param($Object, [string[]]$Names)

    foreach ($name in $Names) {
        if ($Object -is [System.Collections.IDictionary]) {
            foreach ($key in $Object.Keys) {
                if ([string]::Equals([string]$key, $name, [StringComparison]::OrdinalIgnoreCase)) {
                    return $Object[$key]
                }
            }
        }
        elseif ($Object -and $Object.PSObject) {
            $property = $Object.PSObject.Properties |
                Where-Object { [string]::Equals($_.Name, $name, [StringComparison]::OrdinalIgnoreCase) } |
                Select-Object -First 1
            if ($property) { return $property.Value }
        }
    }
    return $null
}

function Get-LanzouResponseUrl {
    param($Response, [string]$ShareUrl)

    if ($Response -is [string]) {
        try { $Response = ConvertFrom-Json -InputObject $Response -ErrorAction Stop }
        catch { return $null }
    }
    foreach ($container in @($Response, (Get-LanzouField $Response @('data', 'result', 'payload')))) {
        foreach ($field in @('downUrl', 'downurl', 'downloadUrl', 'directUrl', 'download_url', 'url', 'link')) {
            $candidate = [string](Get-LanzouField $container @($field))
            $uri = $null
            if ([Uri]::TryCreate($candidate, [UriKind]::Absolute, [ref]$uri) -and
                $uri.Scheme -in @('http', 'https') -and
                -not [string]::Equals($uri.AbsoluteUri.TrimEnd('/'), $ShareUrl.TrimEnd('/'),
                    [StringComparison]::OrdinalIgnoreCase)) {
                return $uri.AbsoluteUri
            }
        }
    }
    return $null
}

function Invoke-LanzouResolverApi {
    param([string]$Name, [string]$RequestUri, [string]$ShareUrl)

    $lastError = ''
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $response = Invoke-RestMethod -Uri $RequestUri -Method Get `
                -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop
            $directUrl = Get-LanzouResponseUrl -Response $response -ShareUrl $ShareUrl
            if ($directUrl) {
                return [pscustomobject]@{ Url = $directUrl; Error = $null }
            }
            $lastError = [string](Get-LanzouField $response @('msg', 'message', 'error'))
            if (-not $lastError) { $lastError = 'Response did not contain a direct URL.' }
        }
        catch {
            $lastError = $_.Exception.Message
        }
        if ($attempt -lt 2) { Start-Sleep -Milliseconds 500 }
    }
    return [pscustomobject]@{ Url = $null; Error = "$Name failed after 2 attempts: $lastError" }
}

function Protect-LanzouError {
    param([string]$Message, [string[]]$Secrets)

    foreach ($secret in $Secrets) {
        if ($secret) {
            $Message = $Message.Replace($secret, '[redacted]')
            $Message = $Message.Replace([Uri]::EscapeDataString($secret), '[redacted]')
        }
    }
    return $Message
}

function Get-LanzouDirectLink {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [AllowEmptyString()][string]$Password = "",
        [AllowEmptyString()][string]$ApiKey = $env:RUSEO_API_KEY,
        [string]$CachePassword = $env:EASYNOTE_CACHE_PASSWORD,
        [string]$CacheContext = ''
    )

    $cacheKey = Get-LanzouCacheName -Url $Url -Password $Password -Context $CacheContext
    $backupToken = $env:NOTE_API_TOKEN
    $cacheEnabled = $CachePassword -or $backupToken
    if ($cacheEnabled) {
        try {
            $cachedUrl = Get-LanzouCachedUrl -Password $CachePassword `
                -CacheKey $cacheKey -BackupToken $backupToken
            if ($cachedUrl) {
                if (Test-LanzouDirectUrl -Url $cachedUrl) {
                    return $cachedUrl
                }
                Write-Verbose 'Cached Lanzou URL failed the byte-range probe; resolving a fresh link.'
            }
        }
        catch {
            $cacheError = Protect-LanzouError -Message $_.Exception.Message `
                -Secrets @($CachePassword, $backupToken)
            Write-Warning "Lanzou cache read failed; requesting a fresh link. $cacheError"
        }
    }

    $query = 'url={0}&pwd={1}' -f [Uri]::EscapeDataString($Url), [Uri]::EscapeDataString($Password)
    $primaryUri = 'https://openapi.dwo.cc/api/zhi?' + $query
    $primary = Invoke-LanzouResolverApi -Name 'Dwo API' -RequestUri $primaryUri -ShareUrl $Url
    $directUrl = $primary.Url

    if (-not $directUrl) {
        Write-Verbose 'Dwo API failed; trying the Ruseo fallback.'
        $fallbackQuery = $query
        if ($ApiKey) { $fallbackQuery += '&key=' + [Uri]::EscapeDataString($ApiKey) }
        $fallback = Invoke-LanzouResolverApi -Name 'Ruseo API' `
            -RequestUri ('https://api.ruseo.cn/api/lanzou_parse?' + $fallbackQuery) `
            -ShareUrl $Url
        $directUrl = $fallback.Url
        if (-not $directUrl) {
            $details = Protect-LanzouError -Message ($primary.Error + ' ' + $fallback.Error) `
                -Secrets @($Password, $ApiKey, $backupToken, $CachePassword, $Url)
            throw "Lanzou resolution failed. $details"
        }
    }

    if ($cacheEnabled) {
        try {
            Set-LanzouCachedUrl -Password $CachePassword -CacheKey $cacheKey `
                -Url $directUrl -BackupToken $backupToken
        }
        catch {
            $cacheError = Protect-LanzouError -Message $_.Exception.Message `
                -Secrets @($Password, $CachePassword, $backupToken, $ApiKey, $directUrl)
            Write-Warning "Could not save Lanzou link to the configured note cache. $cacheError"
        }
    }
    return $directUrl
}
