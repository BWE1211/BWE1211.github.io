function Test-Administrator {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-Literal {
    param([Parameter(Mandatory = $true)][string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

$rootpath = $PSScriptRoot
Set-Location -LiteralPath $rootpath
$link = "https://bwe1211.netlify.app/Bin/ClusterDownload.ps1"

# 获取管理员权限
if (-not (Test-Administrator)) {
    echo "正在请求管理员权限..."
    $scriptLiteral = ConvertTo-Literal $PSCommandPath
    $command = "& $scriptLiteral "
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) `
        -Verb RunAs -ErrorAction Stop | Out-Null
    Write-Output '管理员权限请求成功'
    exit
}


# 输入依赖函数
echo "获取函数..."

$Functionslink = "https://bwe1211.netlify.app/Bin/Functions.ps1"
$FunctionsPath = Join-Path $rootpath "Functions.ps1"
while (-not (Test-Path -LiteralPath $FunctionsPath -PathType Leaf)) {
    Invoke-WebRequest -Uri $Functionslink -UseBasicParsing `
            -OutFile $FunctionsPath -ErrorAction Stop
}

if (-not (Test-Path -LiteralPath $FunctionsPath -PathType Leaf)) {
    echo "Required Functions dependency was not found: $FunctionsPath"
    Pause
    exit
}
. $FunctionsPath


# 下载依赖文件
echo "正在下载依赖1..."
$clusterScriptPath = Join-Path $rootpath 'ClusterDownload.ps1'
$clusterScriptDownload = $clusterScriptPath + '.download'
$clusterRevisionPattern = '(?m)^\$script:ClusterDiscoveryRevision\s*=\s*4\s*$'
$clusterScriptIsCurrent = $false
if (Test-Path -LiteralPath $clusterScriptPath -PathType Leaf) {
    $currentClusterScript = [System.IO.File]::ReadAllText($clusterScriptPath)
    $clusterScriptIsCurrent = $currentClusterScript -match $clusterRevisionPattern
}
while (-not $clusterScriptIsCurrent) {
    Invoke-WebRequest -Uri $link -UseBasicParsing `
        -OutFile $clusterScriptDownload -ErrorAction Stop
    
    $downloadedClusterScript = [System.IO.File]::ReadAllText($clusterScriptDownload)
    if ($downloadedClusterScript -notmatch $clusterRevisionPattern) {
        echo 'The hosted ClusterDownload.ps1 has not been updated to discovery revision 4. Publish the updated script and try again.'
        pause
        exit
    }
    Move-Item -LiteralPath $clusterScriptDownload -Destination $clusterScriptPath -Force
    if (Test-Path -LiteralPath $clusterScriptPath -PathType Leaf) {
        break
    }
}
Clear-Host


# 初始化，获取直链
echo "正在初始化..."
$env:EASYNOTE_CACHE_PASSWORD = "SEIVOUHudhtgin9SBu6cmdDk7SNKH3E_LjMRb_LPl_4"
$env:NOTE_API_TOKEN = "ijoD0cHXmQw5WgrMFK1DecJNpLPG1oSlfqQWz3t1d_Y"

$link1 = Get-LanzouDirectLink -Url "https://bwe.lanzouc.com/iZ7IC4g3689c" -Password "0000"
$link2 = Get-LanzouDirectLink -Url "https://bwe.lanzouc.com/i2wZw4g3661c" -Password "0000"
echo "链接获取成功"

# 添加下载配置
echo "正在准备下载文件..."
@"
{
  "sessionId": "MinecraftMultiDownload",
  "blockSizeMiB": 8,
  "files": [
    {
      "name": "Part1.exe",
      "url": "$link1",
      "sourceId": "https://bwe.lanzouc.com/iZ7IC4g3689c"
    },
    {
      "name": "Part2.exe",
      "url": "$link2",
      "sourceId": "https://bwe.lanzouc.com/i2wZw4g3661c"
    }
  ]
}

"@ | Out-File .\downloads.json -Encoding utf8
Start-Sleep -Seconds 1


# 启动下载线程
$manifestPath = Join-Path $rootpath "downloads.json"
$downloadPath = Join-Path $rootpath "Downloaded"
$clusterScriptPath = Join-Path $rootpath "ClusterDownload.ps1"
$command = "& '" + $clusterScriptPath.Replace("'", "''") +
    "' -ManifestPath '" + $manifestPath.Replace("'", "''") +
    "' -OutputPath '" + $downloadPath.Replace("'", "''") + "'"
$encodedCommand = [Convert]::ToBase64String(
    [System.Text.Encoding]::Unicode.GetBytes($command)
)
$clusterProcess = $null
$clusterStartedAt = [DateTime]::UtcNow
try {
    echo "启动下载线程"
    $clusterProcess = Start-Process -FilePath (Join-Path $PSHOME "powershell.exe") `
        -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", $encodedCommand) `
        -Verb RunAs -PassThru -ErrorAction Stop
}
catch {
   Write-Host "发生错误：" $_.Exception.Message
   Pause
   exit
}
Clear-Host

# 获取附加包列表
$apiUrl = "https://bwe1211.netlify.app/Bin/Packs.json"
$data = Get-Utf8Json -Uri $apiUrl
if (-not $data.files -or @($data.files).Count -lt 1) {
    echo "The package list at '$apiUrl' contains no files."
}
$Name = @($null) + @($data.files | ForEach-Object { $_.name })
$Url  = @($null) + @($data.files | ForEach-Object { $_.url })
$Mode = @($null) + @($data.files | ForEach-Object { $_.mode })

# 获取额外附加包列表
echo "请输入额外附加包服务器, 留空使用默认: "
$apiUrl2 = Read-Host
if (-not ($apiUrl2 -eq "")) {
    $data2 = Get-Utf8Json -Uri $apiUrl2
    if (-not $data2.files -or @($data2.files).Count -lt 1) {
        echo "The package list at '$apiUrl2' contains no files."
    }
    $Name2 = @($null) + @($data2.files | ForEach-Object { $_.name })
    $Url2  = @($null) + @($data2.files | ForEach-Object { $_.url })
    $Mode2 = @($null) + @($data2.files | ForEach-Object { $_.mode })
    $Name = $Name + $Name2
    $Url  = $Url  + $Url2
    $Mode = $Mode + $Mode2
}

# 用户选择附加包
$Choicing = 1
$choice = 0
while ($Choicing -eq 1) {
    cls
    echo "请选择需要的附加包(1-$($Name.Count-1)): "
    for ($i = 1; $i -le $Name.Count-1; $i++) {
        echo $i": "$($Name[$i])
    }
    echo "请选择: "
    $choice = Read-Host
    while (-not ($choice -in 1..$($Name.Count-1))) {
        echo "无效的输入，请重新选择: "
        $choice = Read-Host
    }
    echo $choice" "$($Name[$choice])" 请确认(Y/N): "
    $confirmation = Read-Host
    if ($confirmation -eq "Y" -or $confirmation -eq "y") {
        echo "已确认: "$($Name[$choice])
        $Choicing = 0
    }
}

# 下载并解压附加包
if ($Mode[$choice] -eq "Lanzou") {
    $Url[$choice] = Get-LanzouDirectLink -Url $Url[$choice] `
        -Password "0000" -CacheContext $Name[$choice]
}

echo "正在下载附加包: "$($Name[$choice])
$personalPath = Join-Path $rootpath "Personal.exe"
$minecraftPath = Join-Path $rootpath "Minecraft"
[System.IO.Directory]::CreateDirectory($minecraftPath) | Out-Null
Receive-FileWithProgress -Url $($Url[$choice]) -Destination $personalPath
if (-not (Test-Path -LiteralPath $personalPath -PathType Leaf) -or
    (Get-Item -LiteralPath $personalPath).Length -eq 0) {
    echo "The selected package download is empty."
    Pause
    exit 1
}
echo "开始解压..."
$personalProcess = Start-Process -FilePath $personalPath `
    -ArgumentList @("-o`"$minecraftPath`"", "-y") `
    -WorkingDirectory $rootpath -Wait -PassThru
if ($personalProcess.ExitCode -ne 0) {
    echo "Extracting the selected package failed with exit code $($personalProcess.ExitCode)."
    Pause
    exit 1
}

# 绛夊緟闆嗙兢涓嬭浇鍦ㄥ悗鍙板畬鎴愶紱绛夊緟鏈熼棿涓昏剼鏈凡缁х画澶勭悊涓汉闄勫姞鍖呫€?
echo "正在校验文件..."
$clusterFilesReady = $false
while (-not $clusterFilesReady) {
    $clusterProcess.Refresh()
    $clusterFilesReady =
        (Test-Path -LiteralPath (Join-Path $downloadPath "Part1.exe") -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $downloadPath "Part2.exe") -PathType Leaf)
    if ($clusterFilesReady) { break }
    if ($clusterProcess.HasExited) {
        $clusterProcess.WaitForExit()
        if ($clusterProcess.ExitCode -ne 0) {
            $reportPath = Write-AutoMQSLFailureReport -Stage 'cluster-download' `
                -Message "Cluster downloader exited with code $($clusterProcess.ExitCode)." `
                -ExitCode $clusterProcess.ExitCode -SinceUtc $clusterStartedAt
            Write-Error "Cluster download failed with exit code $($clusterProcess.ExitCode). AutoMQSL failure report: $reportPath"
            Pause
            exit 1
        }
        throw 'The cluster downloader exited successfully without both expected files.'
    }
    Start-Sleep -Seconds 1
}

eecho "正在解压文件..."
[System.IO.Directory]::CreateDirectory($minecraftPath) | Out-Null
foreach ($fileName in @("Part1.exe", "Part2.exe")) {
    $archivePath = Join-Path $downloadPath $fileName
    $extractProcess = Start-Process -FilePath $archivePath `
        -ArgumentList @("-o`"$minecraftPath`"", "-y") `
        -WorkingDirectory $rootpath -Wait -PassThru
    if ($extractProcess.ExitCode -ne 0) {
        echo "Extracting '$fileName' failed with exit code $($extractProcess.ExitCode)."
        Pause
        exit 1
    }
}

# 启动Minecraft
Clear-Host
echo "解压成功, 开始启动"
cd $rootpath
Remove-Item C:\Minecraft
Move-Item .\Minecraft\ C:\ -Force

cd C:\Minecraft\
$minecraftPath = Join-Path "C:\Minecraft" ""
$launchers = @(Get-ChildItem -LiteralPath $minecraftPath -Filter "*.bat" |
    Where-Object { $_.Name -like "*1.21.11-Fabric 0.18.4*" }) 
if ($launchers.Count -eq 0) {
    echo "The Minecraft launcher batch file was not found in '$minecraftPath'."
    Pause
    exit 1
}
Start-Process -FilePath $env:ComSpec `
    -ArgumentList @("/c", "`"$($launchers[0].FullName)`"") `
    -WorkingDirectory $minecraftPath `
    -Verb RunAs

Clear-Host
echo "Minecraft启动成功!"

cd $rootpath
Remove-Item -Path ".\Downloaded\Part1.exe" -Force
Remove-Item -Path ".\Downloaded\Part2.exe" -Force
Remove-Item -Path ".\Personal.exe" -Force

Clear-Host
echo "Finished!"
pause