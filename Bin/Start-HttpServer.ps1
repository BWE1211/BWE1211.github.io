<#
.SYNOPSIS
Serve the current directory over HTTP.

.DESCRIPTION
By default, the server listens on localhost only. Use -ListenOnLan to make it
available to other devices on the network. The server supports GET and HEAD,
and shows a directory listing when no index file is present. The script
requests administrator privileges at startup. In LAN mode, it creates a
temporary inbound firewall rule for the private network and removes it on exit.

.EXAMPLE
.\Start-HttpServer.ps1

.EXAMPLE
.\Start-HttpServer.ps1 -Port 9000 -ListenOnLan
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 65535)]
    [int]$Port = 8000,

    [string]$RootPath = (Get-Location).Path,

    [switch]$ListenOnLan
)

$ErrorActionPreference = 'Stop'
$root = [System.IO.Path]::GetFullPath($RootPath)
if (-not [System.IO.Directory]::Exists($root)) {
    throw "The server directory does not exist: $root"
}

$rootPrefix = $root
if (-not $rootPrefix.EndsWith([System.IO.Path]::DirectorySeparatorChar)) {
    $rootPrefix += [System.IO.Path]::DirectorySeparatorChar
}

$hostName = if ($ListenOnLan) { '+' } else { 'localhost' }
$prefix = "http://${hostName}:$Port/"
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)

$contentTypes = @{
    '.7z'   = 'application/x-7z-compressed'
    '.css'  = 'text/css; charset=utf-8'
    '.csv'  = 'text/csv; charset=utf-8'
    '.gif'  = 'image/gif'
    '.htm'  = 'text/html; charset=utf-8'
    '.html' = 'text/html; charset=utf-8'
    '.ico'  = 'image/x-icon'
    '.jpeg' = 'image/jpeg'
    '.jpg'  = 'image/jpeg'
    '.js'   = 'application/javascript; charset=utf-8'
    '.json' = 'application/json; charset=utf-8'
    '.md'   = 'text/markdown; charset=utf-8'
    '.pdf'  = 'application/pdf'
    '.png'  = 'image/png'
    '.svg'  = 'image/svg+xml'
    '.txt'  = 'text/plain; charset=utf-8'
    '.wasm' = 'application/wasm'
    '.webp' = 'image/webp'
    '.zip'  = 'application/zip'
}

function Write-HttpTextResponse {
    param(
        [Parameter(Mandatory = $true)]
        [System.Net.HttpListenerResponse]$Response,
        [Parameter(Mandatory = $true)]
        [int]$StatusCode,
        [Parameter(Mandatory = $true)]
        [string]$Text,
        [string]$ContentType = 'text/plain; charset=utf-8',
        [switch]$HeadOnly
    )

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.ContentLength64 = $bytes.Length
    if (-not $HeadOnly -and $bytes.Length -gt 0) {
        $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    }
}

function ConvertTo-HttpUrlPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    return (($Path -split '[\\/]+' | Where-Object { $_ } |
        ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/')
}

function ConvertTo-PowerShellLiteral {
    param([Parameter(Mandatory = $true)][string]$Value)

    return "'" + $Value.Replace("'", "''") + "'"
}

$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [System.Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        throw 'Run this script from a .ps1 file so it can relaunch with administrator privileges.'
    }

    if ($PSVersionTable.PSEdition -eq 'Core') {
        $powerShellPath = Join-Path $PSHOME 'pwsh.exe'
    }
    else {
        $powerShellPath = Join-Path $PSHOME 'powershell.exe'
    }

    $scriptLiteral = ConvertTo-PowerShellLiteral -Value $PSCommandPath
    $rootLiteral = ConvertTo-PowerShellLiteral -Value $root
    $command = "& $scriptLiteral -Port $Port -RootPath $rootLiteral"
    if ($ListenOnLan) {
        $command += ' -ListenOnLan'
    }
    $encodedCommand = [Convert]::ToBase64String(
        [System.Text.Encoding]::Unicode.GetBytes($command)
    )

    try {
        $process = Start-Process -FilePath $powerShellPath `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedCommand) `
            -Verb RunAs -PassThru -ErrorAction Stop
        Write-Host "Started elevated HTTP server process $($process.Id)."
        return
    }
    catch {
        throw "Could not start the elevated HTTP server. The UAC prompt may have been canceled. $($_.Exception.Message)"
    }
}

if (-not $ListenOnLan) {
    Write-Host "Serving: $root"
    Write-Host "URL: http://localhost:$Port/"
}

$firewallRuleName = $null
try {
    if ($ListenOnLan) {
        $firewallRuleName = "Start-HttpServer-$PID-$([Guid]::NewGuid().ToString('N'))"
        New-NetFirewallRule -Name $firewallRuleName `
            -DisplayName "Temporary HTTP server TCP $Port (Private LAN)" `
            -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port `
            -Profile Private -RemoteAddress LocalSubnet -ErrorAction Stop | Out-Null
        Write-Host "Temporary firewall rule enabled for TCP port $Port on Private networks."
    }

    $listener.Start()
    if ($ListenOnLan) {
        Write-Host "Serving: $root"
        Write-Host "Listening on: http://*:$Port/"
        $addresses = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
            Where-Object {
                $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
                -not $_.IsIPv6LinkLocal
            } |
            Select-Object -ExpandProperty IPAddressToString -Unique
        foreach ($address in $addresses) {
            Write-Host "LAN URL: http://${address}:$Port/"
        }
    }
    Write-Host 'Press Ctrl+C to stop the server.'

    while ($listener.IsListening) {
        $context = $null
        try {
            $context = $listener.GetContext()
            $request = $context.Request
            $response = $context.Response
            $headOnly = $request.HttpMethod -eq 'HEAD'

            if ($request.HttpMethod -ne 'GET' -and -not $headOnly) {
                $response.Headers['Allow'] = 'GET, HEAD'
                Write-HttpTextResponse -Response $response -StatusCode 405 `
                    -Text 'Method Not Allowed' -HeadOnly:$headOnly
                continue
            }

            $relativePath = [Uri]::UnescapeDataString($request.Url.AbsolutePath.TrimStart('/'))
            $relativePath = $relativePath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
            $targetPath = [System.IO.Path]::GetFullPath((Join-Path $root $relativePath))
            if (-not $targetPath.Equals($root, [StringComparison]::OrdinalIgnoreCase) -and
                -not $targetPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                Write-HttpTextResponse -Response $response -StatusCode 403 `
                    -Text 'Forbidden' -HeadOnly:$headOnly
                continue
            }

            if ([System.IO.Directory]::Exists($targetPath)) {
                $entries = @(
                    Get-ChildItem -LiteralPath $targetPath -Force |
                        Where-Object { $_.Name -ne '.' -and $_.Name -ne '..' } |
                        Sort-Object @{ Expression = { -not $_.PSIsContainer } }, Name
                )
                $html = New-Object System.Text.StringBuilder
                [void]$html.AppendLine('<!doctype html><html><head><meta charset="utf-8">')
                [void]$html.AppendLine('<meta name="viewport" content="width=device-width, initial-scale=1">')
                [void]$html.AppendLine('<title>Directory listing</title></head><body><h1>Directory listing</h1><ul>')
                if (-not $targetPath.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
                    [void]$html.AppendLine('<li><a href="../">../</a></li>')
                }
                foreach ($entry in $entries) {
                    $name = $entry.Name
                    $urlName = ConvertTo-HttpUrlPath -Path $name
                    if ($entry.PSIsContainer) {
                        $name += '/'
                        $urlName += '/'
                    }
                    $escapedName = [System.Net.WebUtility]::HtmlEncode($name)
                    [void]$html.AppendLine(('<li><a href="{0}">{1}</a></li>' -f $urlName, $escapedName))
                }
                [void]$html.AppendLine('</ul></body></html>')
                Write-HttpTextResponse -Response $response -StatusCode 200 `
                    -Text $html.ToString() -ContentType 'text/html; charset=utf-8' -HeadOnly:$headOnly
                continue
            }

            if (-not [System.IO.File]::Exists($targetPath)) {
                Write-HttpTextResponse -Response $response -StatusCode 404 `
                    -Text 'Not Found' -HeadOnly:$headOnly
                continue
            }

            $extension = [System.IO.Path]::GetExtension($targetPath).ToLowerInvariant()
            if ($contentTypes.ContainsKey($extension)) {
                $response.ContentType = $contentTypes[$extension]
            }
            else {
                $response.ContentType = 'application/octet-stream'
            }
            $response.StatusCode = 200
            $fileInfo = Get-Item -LiteralPath $targetPath
            $response.ContentLength64 = $fileInfo.Length
            if (-not $headOnly) {
                $fileStream = [System.IO.File]::OpenRead($targetPath)
                try {
                    $fileStream.CopyTo($response.OutputStream)
                }
                finally {
                    $fileStream.Dispose()
                }
            }
        }
        catch [System.Net.HttpListenerException] {
            if ($listener.IsListening) {
                Write-Warning $_.Exception.Message
            }
            break
        }
        catch {
            Write-Error ("Request failed: {0}" -f $_.Exception.Message)
            if ($context -and $context.Response.OutputStream.CanWrite) {
                try {
                    Write-HttpTextResponse -Response $context.Response -StatusCode 500 `
                        -Text 'Internal Server Error'
                }
                catch {
                    Write-Warning ("Could not send error response: {0}" -f $_.Exception.Message)
                }
            }
        }
        finally {
            if ($context) {
                $context.Response.Close()
            }
        }
    }
}
catch {
    throw "Could not start the HTTP server ($prefix): $($_.Exception.Message)"
}
finally {
    if ($listener.IsListening) {
        $listener.Stop()
    }
    $listener.Close()
    if ($firewallRuleName) {
        try {
            Remove-NetFirewallRule -Name $firewallRuleName -ErrorAction Stop
            Write-Host 'Temporary firewall rule removed.'
        }
        catch {
            Write-Warning "Could not remove temporary firewall rule '$firewallRuleName'. Remove it manually if it remains. $($_.Exception.Message)"
        }
    }
}
