<#
.SYNOPSIS
    Astroneer - Spherical Flatten 可选辅助安装脚本（纯本地明文，无联网行为）。
.DESCRIPTION
    自动定位 Steam 版 Astroneer 的 Win64 目录、可选解压同目录下的 RE-UE4SS 压缩包、
    仅精准修改 ue4ss\UE4SS-settings.ini 中的 MajorVersion / MinorVersion（保留其余配置），
    并复制 SphericalFlatten 插件本体。
#>
param(
    [string]$GameBinDir = '',
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'

function Resolve-Win64Path {
    param([string]$InputPath)
    if ([string]::IsNullOrWhiteSpace($InputPath)) { return '' }
    $p = $InputPath.Trim().Trim('"').Trim("'")
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    $p = $p.TrimEnd('\', '/')
    $candidates = @(
        $p,
        (Join-Path $p 'Astro\Binaries\Win64'),
        (Join-Path $p 'Binaries\Win64'),
        (Join-Path $p 'Win64')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath (Join-Path $c 'Astro-Win64-Shipping.exe')) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    return ''
}

function Find-AstroneerWin64Dir {
    $steamRoots = New-Object System.Collections.Generic.List[string]
    $regChecks = @(
        @{ Path = 'HKCU:\Software\Valve\Steam'; Name = 'SteamPath' },
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'; Name = 'InstallPath' },
        @{ Path = 'HKLM:\SOFTWARE\Valve\Steam'; Name = 'InstallPath' }
    )
    foreach ($rc in $regChecks) {
        try {
            $val = (Get-ItemProperty -LiteralPath $rc.Path -Name $rc.Name -ErrorAction SilentlyContinue).($rc.Name)
            if (-not [string]::IsNullOrWhiteSpace($val)) {
                $norm = ($val -replace '/', '\').TrimEnd('\')
                if ((Test-Path -LiteralPath $norm) -and (-not $steamRoots.Contains($norm))) {
                    $steamRoots.Add($norm)
                }
            }
        } catch {}
    }

    $libraries = New-Object System.Collections.Generic.List[string]
    foreach ($root in $steamRoots) {
        if (-not $libraries.Contains($root)) {
            $libraries.Add($root)
        }
        $vdfPath = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $vdfPath) {
            try {
                $vdfText = [System.IO.File]::ReadAllText($vdfPath, [System.Text.Encoding]::UTF8)
                $vdfMatches = [regex]::Matches($vdfText, '"path"\s+"([^"]+)"')
                foreach ($m in $vdfMatches) {
                    $lib = ($m.Groups[1].Value -replace '\\\\', '\' -replace '/', '\').TrimEnd('\')
                    if (-not [string]::IsNullOrWhiteSpace($lib) -and (Test-Path -LiteralPath $lib)) {
                        $exists = $false
                        foreach ($item in $libraries) {
                            if ($item.Equals($lib, [System.StringComparison]::OrdinalIgnoreCase)) {
                                $exists = $true
                                break
                            }
                        }
                        if (-not $exists) {
                            $libraries.Add($lib)
                        }
                    }
                }
            } catch {}
        }
    }

    foreach ($lib in $libraries) {
        $candidate = Join-Path $lib 'steamapps\common\ASTRONEER\Astro\Binaries\Win64'
        if (Test-Path -LiteralPath (Join-Path $candidate 'Astro-Win64-Shipping.exe')) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }
    return ''
}

function Expand-Ue4ssZipSafe {
    param(
        [string]$ZipPath,
        [string]$DestDir
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $destFull = [System.IO.Path]::GetFullPath($DestDir)
    if (-not $destFull.EndsWith([System.IO.Path]::DirectorySeparatorChar)) {
        $destFull += [System.IO.Path]::DirectorySeparatorChar
    }
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    $skippedIni = $false
    try {
        foreach ($entry in $archive.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name)) {
                # 目录项
                $dirTarget = [System.IO.Path]::GetFullPath((Join-Path $DestDir $entry.FullName))
                if (-not $dirTarget.StartsWith($destFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "检测到不安全的压缩包路径：$($entry.FullName)"
                }
                if (-not (Test-Path -LiteralPath $dirTarget)) {
                    New-Item -ItemType Directory -Path $dirTarget -Force | Out-Null
                }
                continue
            }
            $fileTarget = [System.IO.Path]::GetFullPath((Join-Path $DestDir $entry.FullName))
            if (-not $fileTarget.StartsWith($destFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "检测到不安全的压缩包路径：$($entry.FullName)"
            }
            $parentDir = [System.IO.Path]::GetDirectoryName($fileTarget)
            if (-not (Test-Path -LiteralPath $parentDir)) {
                New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
            }
            $normEntry = ($entry.FullName -replace '\\', '/').ToLowerInvariant()
            if ($normEntry.EndsWith('/ue4ss-settings.ini') -and (Test-Path -LiteralPath $fileTarget)) {
                $skippedIni = $true
                continue
            }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $fileTarget, $true)
        }
    } finally {
        $archive.Dispose()
    }
    return $skippedIni
}

function Update-Ue4ssEngineVersion {
    param([string]$IniPath)
    $raw = [System.IO.File]::ReadAllText($IniPath, [System.Text.Encoding]::UTF8)
    $hasBom = $false
    $bytes = [System.IO.File]::ReadAllBytes($IniPath)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $hasBom = $true
        $raw = $raw.TrimStart([char]0xFEFF)
    }

    $newline = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($ln in ($raw -split "`r?`n", -1)) {
        $lines.Add($ln)
    }

    $sectionStart = -1
    $sectionEnd = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $trim = $lines[$i].Trim()
        if ($trim -match '^\[([^\]]+)\]$') {
            $secName = $Matches[1].Trim()
            if ($sectionStart -ge 0) {
                $sectionEnd = $i
                break
            }
            if ($secName.Equals('EngineVersionOverride', [System.StringComparison]::OrdinalIgnoreCase)) {
                $sectionStart = $i
            }
        }
    }

    $changed = $false
    if ($sectionStart -lt 0) {
        # 文件中没有 [EngineVersionOverride] 节，在开头补入
        $insertBlock = @(
            '[EngineVersionOverride]',
            'MajorVersion = 4',
            'MinorVersion = 27',
            ''
        )
        for ($k = $insertBlock.Count - 1; $k -ge 0; $k--) {
            $lines.Insert(0, $insertBlock[$k])
        }
        $changed = $true
    } else {
        $majorIdx = -1
        $minorIdx = -1
        $insertAt = $sectionStart + 1
        for ($i = $sectionStart + 1; $i -lt $sectionEnd; $i++) {
            $trim = $lines[$i].Trim()
            if ($trim -match '^MajorVersion\s*=') {
                $majorIdx = $i
            } elseif ($trim -match '^MinorVersion\s*=') {
                $minorIdx = $i
            }
            if (-not [string]::IsNullOrWhiteSpace($trim)) {
                $insertAt = $i + 1
            }
        }

        if ($majorIdx -ge 0) {
            if ($lines[$majorIdx] -ne 'MajorVersion = 4') {
                $lines[$majorIdx] = 'MajorVersion = 4'
                $changed = $true
            }
        } else {
            $lines.Insert($insertAt, 'MajorVersion = 4')
            if ($minorIdx -ge $insertAt) { $minorIdx++ }
            $insertAt++
            $changed = $true
        }

        if ($minorIdx -ge 0) {
            if ($lines[$minorIdx] -ne 'MinorVersion = 27') {
                $lines[$minorIdx] = 'MinorVersion = 27'
                $changed = $true
            }
        } else {
            $lines.Insert($insertAt, 'MinorVersion = 27')
            $changed = $true
        }
    }

    if (-not $changed) {
        return @{ Changed = $false; BackupCreated = $false }
    }

    $bakPath = "$IniPath.bak"
    $backupCreated = $false
    if (-not (Test-Path -LiteralPath $bakPath)) {
        Copy-Item -LiteralPath $IniPath -Destination $bakPath -Force
        $backupCreated = $true
    }

    $outText = [string]::Join($newline, $lines)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($IniPath, $outText, $utf8NoBom)
    return @{ Changed = $true; BackupCreated = $backupCreated }
}

Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '  Astroneer - Spherical Flatten 辅助安装脚本 (纯本地明文)' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host ''

# 1. 游戏进程安全守卫
$running = Get-Process -Name 'Astro', 'Astro-Win64-Shipping' -ErrorAction SilentlyContinue
if ($running) {
    $names = ($running | ForEach-Object { "$($_.Name) (PID $($_.Id))" }) -join ', '
    Write-Host "[错误] 检测到 Astroneer 正在运行：$names" -ForegroundColor Red
    Write-Host '请先正常退出游戏，再重新运行本脚本。' -ForegroundColor Yellow
    exit 1
}

# 2. 插件源码完整性检查
$srcModDir = Join-Path $PSScriptRoot 'ue4ss\Mods\SphericalFlatten'
$srcMainLua = Join-Path $srcModDir 'Scripts\main.lua'
$srcEnabled = Join-Path $srcModDir 'enabled.txt'
$srcConfig = Join-Path $srcModDir 'config.lua'

if (-not (Test-Path -LiteralPath $srcMainLua)) {
    Write-Host "[错误] 未找到插件主文件：$srcMainLua" -ForegroundColor Red
    Write-Host '请确认已将完整压缩包解压到同一文件夹后再运行 Install.bat。' -ForegroundColor Yellow
    exit 1
}

# 3. 定位 Astroneer Win64 目录
$targetBinDir = ''
if (-not [string]::IsNullOrWhiteSpace($GameBinDir)) {
    $targetBinDir = Resolve-Win64Path -InputPath $GameBinDir
    if ([string]::IsNullOrEmpty($targetBinDir)) {
        Write-Host "[错误] 指定的目录中未找到 Astro-Win64-Shipping.exe：$GameBinDir" -ForegroundColor Red
        exit 1
    }
} else {
    $detected = Find-AstroneerWin64Dir
    if ($NonInteractive) {
        if ([string]::IsNullOrEmpty($detected)) {
            Write-Host '[错误] 未能自动找到 Astroneer 安装目录，请通过 -GameBinDir 指定。' -ForegroundColor Red
            exit 1
        }
        $targetBinDir = $detected
    } else {
        if (-not [string]::IsNullOrEmpty($detected)) {
            Write-Host "自动检测到游戏目录：$detected" -ForegroundColor Green
            $ans = Read-Host '直接按回车确认使用该目录，或粘贴/拖入其他游戏目录路径'
            if ([string]::IsNullOrWhiteSpace($ans)) {
                $targetBinDir = $detected
            } else {
                $targetBinDir = Resolve-Win64Path -InputPath $ans
            }
        } else {
            Write-Host '[提示] 未能在常见 Steam 库中自动找到 Astroneer。' -ForegroundColor Yellow
            Write-Host '可在 Steam 库右键 ASTRONEER -> 管理 -> 浏览本地文件，然后拖入该文件夹。' -ForegroundColor Gray
            $ans = Read-Host '请粘贴或拖入游戏目录路径'
            $targetBinDir = Resolve-Win64Path -InputPath $ans
        }
    }
}

if ([string]::IsNullOrEmpty($targetBinDir) -or -not (Test-Path -LiteralPath (Join-Path $targetBinDir 'Astro-Win64-Shipping.exe'))) {
    Write-Host '[错误] 无效的游戏目录（未找到 Astro-Win64-Shipping.exe）。' -ForegroundColor Red
    exit 1
}
Write-Host "[1/4] 目标游戏目录：$targetBinDir" -ForegroundColor Green

# 4. 检测 UE4SS 就位，必要时解压脚本同目录下的本地 UE4SS 压缩包
$dwmapiPath = Join-Path $targetBinDir 'dwmapi.dll'
$ue4ssDirPath = Join-Path $targetBinDir 'ue4ss'
$iniPath = Join-Path $targetBinDir 'ue4ss\UE4SS-settings.ini'
$ue4ssStatus = '已存在，跳过解压'

if (-not (Test-Path -LiteralPath $dwmapiPath) -or -not (Test-Path -LiteralPath $iniPath)) {
    # 防止静默覆盖其他注入工具（如 ReShade / 代理加载器）自带的 dwmapi.dll
    $hasExistingForeignDll = (Test-Path -LiteralPath $dwmapiPath) -and (-not (Test-Path -LiteralPath $ue4ssDirPath))
    if ($hasExistingForeignDll) {
        if ($NonInteractive) {
            Write-Host "[错误] 检测到目录中已存在非 UE4SS 的 dwmapi.dll（可能为 ReShade 等其他注入工具），为避免破坏原有工具已拒绝覆盖。" -ForegroundColor Red
            exit 1
        }
        Write-Host ''
        Write-Host '[警告] 检测到目录中已存在 dwmapi.dll，但不存在 ue4ss\ 文件夹！' -ForegroundColor Yellow
        Write-Host '该文件可能属于 ReShade 或其他注入工具，直接覆盖会导致原有工具失效。' -ForegroundColor Yellow
        $owAns = Read-Host '是否将其备份为 dwmapi.dll.bak 并继续安装 RE-UE4SS？[y/N]'
        if ($owAns.Trim() -notmatch '^(y|yes)$') {
            Write-Host '已取消操作，未改动原有 dwmapi.dll。' -ForegroundColor Gray
            exit 1
        }
        Copy-Item -LiteralPath $dwmapiPath -Destination "$dwmapiPath.bak" -Force
        Write-Host '已备份原文件为 dwmapi.dll.bak。' -ForegroundColor Green
    }

    $zipCandidates = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'UE4SS_v*.zip' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike 'zDEV-*' } |
        Sort-Object @{ Expression = { if ($_.Name -ieq 'UE4SS_v4.0.0.zip') { 0 } else { 1 } } }, Name)

    if ($zipCandidates.Count -gt 0) {
        $chosenZip = $zipCandidates[0].FullName
        Write-Host "发现本地前置框架压缩包：$($zipCandidates[0].Name)，正在解压..." -ForegroundColor Cyan
        $skippedIni = Expand-Ue4ssZipSafe -ZipPath $chosenZip -DestDir $targetBinDir
        if ($skippedIni) {
            $ue4ssStatus = "已从 $($zipCandidates[0].Name) 解压（保留原有 UE4SS-settings.ini）"
        } else {
            $ue4ssStatus = "已从 $($zipCandidates[0].Name) 解压"
        }
    } else {
        Write-Host ''
        Write-Host '[缺少前置框架] 游戏目录中未检测到 RE-UE4SS (dwmapi.dll / ue4ss\UE4SS-settings.ini)。' -ForegroundColor Yellow
        Write-Host '请前往以下地址下载 UE4SS_v4.0.0.zip（不要选 zDEV- 开发版）：' -ForegroundColor White
        Write-Host '  https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0' -ForegroundColor Cyan
        Write-Host "将下载好的 UE4SS_v4.0.0.zip 直接放到本脚本所在文件夹（$PSScriptRoot），再重新双击 Install.bat 即可自动解压。" -ForegroundColor White
        Write-Host '或者手动解压到上述游戏目录后再运行本脚本。' -ForegroundColor White
        exit 1
    }
}

if (-not (Test-Path -LiteralPath $iniPath)) {
    Write-Host "[错误] 未找到 $iniPath，请检查 UE4SS 压缩包是否完整。" -ForegroundColor Red
    exit 1
}
Write-Host "[2/4] RE-UE4SS 状态：$ue4ssStatus" -ForegroundColor Green

# 5. 精准无损修改 UE4SS-settings.ini 中的 MajorVersion / MinorVersion
$iniResult = Update-Ue4ssEngineVersion -IniPath $iniPath
if ($iniResult.Changed) {
    $bakNote = if ($iniResult.BackupCreated) { '（已备份为 UE4SS-settings.ini.bak）' } else { '' }
    $iniStatus = "已精准写入 MajorVersion = 4 / MinorVersion = 27，其余配置原样保留$bakNote"
} else {
    $iniStatus = '已为 MajorVersion = 4 / MinorVersion = 27，无需修改'
}
Write-Host "[3/4] 配置文件状态：$iniStatus" -ForegroundColor Green

# 6. 复制插件本体
$dstModDir = Join-Path $targetBinDir 'ue4ss\Mods\SphericalFlatten'
$dstScriptsDir = Join-Path $dstModDir 'Scripts'
New-Item -ItemType Directory -Path $dstScriptsDir -Force | Out-Null

Copy-Item -LiteralPath $srcMainLua -Destination (Join-Path $dstScriptsDir 'main.lua') -Force
if (Test-Path -LiteralPath $srcEnabled) {
    Copy-Item -LiteralPath $srcEnabled -Destination (Join-Path $dstModDir 'enabled.txt') -Force
}

$dstConfig = Join-Path $dstModDir 'config.lua'
$configStatus = ''
if (Test-Path -LiteralPath $srcConfig) {
    if (Test-Path -LiteralPath $dstConfig) {
        $configStatus = '已保留你原有的 config.lua 配置'
    } else {
        Copy-Item -LiteralPath $srcConfig -Destination $dstConfig -Force
        $configStatus = '已写入默认 config.lua'
    }
}

# 自动清理旧版（v0.6.x 及更早）遗留的外部状态浮窗文件
$legacyFiles = @(
    @{ Path = (Join-Path $targetBinDir 'StartOverlay.vbs'); Label = 'StartOverlay.vbs' },
    @{ Path = (Join-Path $dstModDir 'overlay.ps1');         Label = 'overlay.ps1' },
    @{ Path = (Join-Path $dstModDir 'status.txt');          Label = 'status.txt' }
)
$cleanedLegacy = New-Object System.Collections.Generic.List[string]
foreach ($lf in $legacyFiles) {
    if (Test-Path -LiteralPath $lf.Path) {
        try {
            Remove-Item -LiteralPath $lf.Path -Force -ErrorAction Stop
            $cleanedLegacy.Add($lf.Label)
        } catch {
            Write-Host "[提示] 旧版文件正在被占用，未能自动删除：$($lf.Path)（请先退出旧版状态浮窗后再手动删除）" -ForegroundColor Yellow
        }
    }
}

Write-Host '[4/4] 插件部署：已部署 SphericalFlatten（游戏内自带原生气泡与音效提示）' -ForegroundColor Green
if (-not [string]::IsNullOrEmpty($configStatus)) {
    Write-Host "      配置文件：$configStatus" -ForegroundColor Cyan
}
if ($cleanedLegacy.Count -gt 0) {
    Write-Host "      已自动清理旧版残留的外部浮窗文件：$($cleanedLegacy -join ', ')" -ForegroundColor Cyan
}

# 7. 完成汇总
Write-Host ''
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '  安装完成！游戏内基本操作：' -ForegroundColor Cyan
Write-Host '    1. 掏出地形工具，按住 Ctrl 进入整平模式' -ForegroundColor White
Write-Host '    2. 按 Insert 开启 / 关闭球面整平' -ForegroundColor White
Write-Host '    3. 对准基准地面按 Home 锁定 / 解锁统一海拔半径' -ForegroundColor White
Write-Host '    如需改键或手动切换中/英文提示，可编辑 ue4ss\Mods\SphericalFlatten\config.lua' -ForegroundColor Gray
Write-Host '============================================================' -ForegroundColor Cyan
exit 0
