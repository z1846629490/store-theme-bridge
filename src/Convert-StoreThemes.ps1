<#
.SYNOPSIS
    Convert Microsoft Store theme packages (appx) into local themes so they appear
    in Settings > Personalization > Themes.

.DESCRIPTION
    Windows 11 26H2 stops short of extracting the theme bundle: the appx installs,
    but Theme\*.deskthemepack is never unpacked into
    %LOCALAPPDATA%\Microsoft\Windows\Themes\<name>\. As a result the Settings theme
    list stays empty and the Store's "Apply theme" button only writes an
    "unsaved theme" that points at a path which does not exist.

    This script scans every installed appx that declares the
    com.microsoft.windows.deskthemepack extension, unpacks its theme bundle into
    that folder, and rewrites the relative Wallpaper / ImagesRootPath entries to
    absolute paths (without that, only the light/dark mode switches and the
    wallpaper stays put). Already converted packages are skipped.

    .theme files are read and written with their original encoding. Some vendors
    ship a UTF-16LE BOM in front of single-byte ANSI text; treating that as UTF-16
    corrupts the file, so the encoding is probed per file.

    Packages that were inspected and turned out not to carry a theme are cached in
    scanned.json, so a steady-state run only enumerates installed packages.

    It touches no system files and needs no administrator rights. Delete this
    folder and unregister the scheduled task to roll back completely.

.PARAMETER Apply
    Apply the first newly converted theme immediately.

.PARAMETER Force
    Reconvert even when a previous conversion is recorded.
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$Root        = Join-Path $env:LOCALAPPDATA 'StoreThemeBridge'
$LogPath     = Join-Path $Root 'bridge.log'
$StatePath   = Join-Path $Root 'state.json'
$CachePath   = Join-Path $Root 'scanned.json'
$StagingRoot = Join-Path $Root 'staging'
$ThemesRoot  = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Themes'
$Extension   = 'com.microsoft.windows.deskthemepack'

foreach ($dir in @($Root, $StagingRoot)) {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if ((Test-Path $LogPath) -and ((Get-Item $LogPath).Length -gt 524288)) {
            Move-Item $LogPath "$LogPath.1" -Force -ErrorAction SilentlyContinue
        }
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    } catch { }
}

# ------------------------------------------------------------------ theme file codec

function Read-ThemeDocument {
    # .theme 的编码不可信：正常的是 UTF-16LE，但有的第三方包写成
    # "UTF-16LE 的 BOM + 单字节正文"。按 BOM 判断后还要用 0x00 占比复核。
    param([string]$Path)

    $bytes  = [System.IO.File]::ReadAllBytes($Path)
    $enc    = [System.Text.Encoding]::Default
    $bom    = New-Object byte[] 0
    $offset = 0

    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $enc = [System.Text.Encoding]::UTF8
        $bom = [byte[]](0xEF, 0xBB, 0xBF)
        $offset = 3
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $bom = [byte[]](0xFF, 0xFE)
        $offset = 2
        $zeros = 0
        for ($i = 2; $i -lt $bytes.Length; $i++) { if ($bytes[$i] -eq 0) { $zeros++ } }
        $bodyLength = $bytes.Length - 2
        if ($bodyLength -gt 0 -and ($zeros / $bodyLength) -ge 0.05) {
            $enc = [System.Text.Encoding]::Unicode
        }
        # 否则维持 Default(ANSI)：BOM 是假的，正文其实是单字节
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $enc = [System.Text.Encoding]::BigEndianUnicode
        $bom = [byte[]](0xFE, 0xFF)
        $offset = 2
    } else {
        $zeros = 0
        foreach ($value in $bytes) { if ($value -eq 0) { $zeros++ } }
        if ($bytes.Length -gt 0 -and ($zeros / $bytes.Length) -ge 0.05) {
            $enc = [System.Text.Encoding]::Unicode
        }
    }

    $text = $enc.GetString($bytes, $offset, $bytes.Length - $offset)
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }

    [pscustomobject]@{
        Encoding   = $enc
        Bom        = $bom
        Newline    = $newline
        Text       = $text
        Lines      = @($text -split "`r?`n")
        TrailingEol = $text.EndsWith($newline)
    }
}

function Save-ThemeDocument {
    # Windows 只认 UTF-16LE + BOM 的 .theme：纯 ANSI 的写法（某些第三方主题包）
    # 会被静默忽略——CurrentTheme 能设置成功，但壁纸/颜色不会变。
    # 所以读取时按真实编码识别，写回时一律规范化为 UTF-16LE + BOM。
    param([string]$Path, $Document)

    $text = ($Document.Lines -join $Document.Newline)
    if ($Document.TrailingEol -and -not $text.EndsWith($Document.Newline)) {
        $text += $Document.Newline
    }

    $body = [System.Text.Encoding]::Unicode.GetBytes($text)
    $all = New-Object byte[] (2 + $body.Length)
    $all[0] = 0xFF
    $all[1] = 0xFE
    [Array]::Copy($body, 0, $all, 2, $body.Length)
    [System.IO.File]::WriteAllBytes($Path, $all)
}

# ------------------------------------------------------------------ package helpers

function Get-ThemeExtensionFolder {
    param([string]$InstallLocation)

    $manifest = Join-Path $InstallLocation 'AppxManifest.xml'
    if (-not (Test-Path $manifest)) { return $null }

    try {
        $raw = [System.IO.File]::ReadAllText($manifest)
        if ($raw.IndexOf($Extension, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return $null }

        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($raw)
        foreach ($node in $doc.SelectNodes("//*[local-name()='AppExtension']")) {
            if ($node.GetAttribute('Name') -ne $Extension) { continue }
            $publicFolder = $node.GetAttribute('PublicFolder')
            if ($publicFolder) { return (Join-Path $InstallLocation $publicFolder) }
        }
        return $null
    } catch { }

    $fallback = Join-Path $InstallLocation 'Theme'
    if (Test-Path $fallback) {
        $hit = Get-ChildItem $fallback -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -eq '.deskthemepack' -or $_.Extension -eq '.themepack' } |
            Select-Object -First 1
        if ($hit) { return $fallback }
    }
    return $null
}

function Expand-ThemePack {
    param([string]$PackPath, [string]$Destination)

    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $output = & expand.exe $PackPath -F:* $Destination 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Log "unpack failed ($LASTEXITCODE): $PackPath :: $output" 'WARN'
        return $false
    }
    return $true
}

function Resolve-ThemePath {
    param([string]$Value, [string]$ThemeDir)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $expanded = [Environment]::ExpandEnvironmentVariables($Value.Trim().Trim('"'))
    if ([System.IO.Path]::IsPathRooted($expanded)) { return $expanded }
    return (Join-Path $ThemeDir $expanded)
}

function Set-AbsoluteThemePaths {
    param([string]$ThemePath, [string]$ThemeDir)

    $document = Read-ThemeDocument -Path $ThemePath
    for ($i = 0; $i -lt $document.Lines.Count; $i++) {
        $line = $document.Lines[$i]
        # .theme 里存在 UTF-7 转义的路径写法（如 +AFw- 表示反斜杠）。
        # 这类值 Windows 自己能解析，改写反而会破坏它，遇到就原样保留。
        if ($line -match '\+[A-Za-z0-9+/]{1,8}-') { continue }

        if ($line -match '^(\s*)Wallpaper\s*=\s*(.*)$') {
            $absolute = Resolve-ThemePath -Value $Matches[2] -ThemeDir $ThemeDir
            if ($absolute) { $document.Lines[$i] = $Matches[1] + 'Wallpaper=' + $absolute }
        } elseif ($line -match '^(\s*)ImagesRootPath\s*=\s*(.*)$') {
            $absolute = Resolve-ThemePath -Value $Matches[2] -ThemeDir $ThemeDir
            if ($absolute) { $document.Lines[$i] = $Matches[1] + 'ImagesRootPath=' + $absolute }
        }
    }
    Save-ThemeDocument -Path $ThemePath -Document $document
}

function Get-ThemeDisplayName {
    param([string]$ThemePath, [string]$Fallback)

    $document = Read-ThemeDocument -Path $ThemePath
    foreach ($line in $document.Lines) {
        if ($line -match '^\s*DisplayName\s*=\s*(.+?)\s*$' -and $Matches[1].Trim()) {
            return $Matches[1].Trim()
        }
    }
    return $Fallback
}

function Test-AlreadyConverted {
    param([string]$ThemePath)

    if (-not (Test-Path $ThemePath)) { return $false }
    $document = Read-ThemeDocument -Path $ThemePath
    foreach ($line in $document.Lines) {
        if ($line -match '^\s*Wallpaper\s*=\s*(.+?)\s*$') {
            return [System.IO.Path]::IsPathRooted($Matches[1].Trim())
        }
    }
    return $false
}

function Find-PresentTheme {
    # 商店自己解出来的主题目录（名字常被截断成前 9 个字符）也可能已经存在。
    # 只要同名主题的壁纸还能找到，就不该再生成一份，否则设置里会出现两个同名卡片。
    param([string]$ThemesRootPath, [string]$DisplayName, [string]$ExcludePath)

    if ([string]::IsNullOrWhiteSpace($DisplayName)) { return $null }
    foreach ($candidate in (Get-ChildItem $ThemesRootPath -Filter *.theme -Recurse -File -ErrorAction SilentlyContinue)) {
        if ($candidate.FullName -eq $ExcludePath) { continue }

        $document = Read-ThemeDocument -Path $candidate.FullName
        $name = $null
        foreach ($line in $document.Lines) {
            if ($line -match '^\s*DisplayName\s*=\s*(.+?)\s*$') { $name = $Matches[1].Trim(); break }
        }
        if ($name -ne $DisplayName) { continue }

        foreach ($line in $document.Lines) {
            if ($line -notmatch '^\s*Wallpaper\s*=\s*(.+?)\s*$') { continue }
            $value = $Matches[1].Trim()
            if ($value -match '\+[A-Za-z0-9+/]{1,8}-') { return $candidate }
            $resolved = [Environment]::ExpandEnvironmentVariables($value)
            if ([System.IO.Path]::IsPathRooted($resolved)) {
                if (Test-Path $resolved) { return $candidate }
            } else {
                if (Test-Path (Join-Path (Split-Path -Parent $candidate.FullName) $resolved)) { return $candidate }
            }
        }
    }
    return $null
}

# ------------------------------------------------------------------ state

$state = @{}
if (Test-Path $StatePath) {
    try {
        $loaded = Get-Content $StatePath -Raw | ConvertFrom-Json
        foreach ($property in $loaded.PSObject.Properties) { $state[$property.Name] = $property.Value }
    } catch {
        Write-Log "state file unreadable, starting fresh: $($_.Exception.Message)" 'WARN'
        $state = @{}
    }
}

# 已确认"不含主题"的包，避免每次都去读 WindowsApps 里的清单
$inspected = @{}
if (Test-Path $CachePath) {
    try {
        foreach ($name in (Get-Content $CachePath -Raw | ConvertFrom-Json)) {
            if ($name) { $inspected[[string]$name] = $true }
        }
    } catch { $inspected = @{} }
}

# ------------------------------------------------------------------ main

Write-Log 'scan started'

$converted = @()
$scanned = 0
$installed = @{}

foreach ($package in Get-AppxPackage) {
    if (-not $package.InstallLocation) { continue }
    $fullName = $package.PackageFullName
    $installed[$fullName] = $true

    $themeFolder = $null
    if (-not $inspected.ContainsKey($fullName)) {
        if (-not (Test-Path $package.InstallLocation)) { continue }
        $themeFolder = Get-ThemeExtensionFolder -InstallLocation $package.InstallLocation
        if (-not $themeFolder) { $inspected[$fullName] = $true; continue }
    } else {
        continue
    }

    if (-not (Test-Path $themeFolder)) { continue }

    $packs = @(Get-ChildItem $themeFolder -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -eq '.deskthemepack' -or $_.Extension -eq '.themepack' })
    if ($packs.Count -eq 0) { $inspected[$fullName] = $true; continue }

    $scanned++

    foreach ($pack in $packs) {
        $key = '{0}|{1}' -f $fullName, $pack.Name
        $version = $package.Version.ToString()

        if (-not $Force -and $state.ContainsKey($key)) {
            $known = $state[$key]
            if ($known.version -eq $version -and $known.themePath -and (Test-Path $known.themePath)) { continue }
        }

        $work = Join-Path $StagingRoot ([guid]::NewGuid().ToString('n'))
        try {
            if (-not (Expand-ThemePack -PackPath $pack.FullName -Destination $work)) { continue }

            $themeFile = Get-ChildItem $work -Filter *.theme -Recurse -File -ErrorAction SilentlyContinue |
                Select-Object -First 1
            if (-not $themeFile) {
                Write-Log "no .theme inside: $($pack.FullName)" 'WARN'
                continue
            }

            $display = Get-ThemeDisplayName -ThemePath $themeFile.FullName -Fallback $package.Name
            $safe = ($display -replace '[\\/:*?"<>|]', '_').Trim()
            if (-not $safe) { $safe = $package.Name }

            $target = Join-Path $ThemesRoot $safe
            $targetTheme = Join-Path $target ('{0}.theme' -f $safe)

            if (-not $Force -and (Test-AlreadyConverted -ThemePath $targetTheme)) {
                $state[$key] = [pscustomobject]@{
                    version = $version; themePath = $targetTheme; convertedAt = (Get-Date).ToString('s')
                }
                continue
            }

            # 商店/系统已经把这个主题放好了（常见于名字被截断的目录）：不要再造一份
            $existingTheme = Find-PresentTheme -ThemesRootPath $ThemesRoot -DisplayName $display -ExcludePath $targetTheme
            if ($existingTheme -and -not $Force) {
                $state[$key] = [pscustomobject]@{
                    version = $version; themePath = $existingTheme.FullName; convertedAt = (Get-Date).ToString('s')
                }
                Write-Log "already present, skipped: $display ($($existingTheme.FullName))"
                continue
            }

            New-Item -ItemType Directory -Path $target -Force | Out-Null
            Get-ChildItem $work -Force | Copy-Item -Destination $target -Recurse -Force

            # 统一主题文件名：先改名，再清掉目录里多余的 .theme
            $stagedTheme = Join-Path $target $themeFile.Name
            if ($stagedTheme -ne $targetTheme -and (Test-Path $stagedTheme)) {
                Move-Item $stagedTheme $targetTheme -Force
            }
            Get-ChildItem $target -Filter *.theme -File |
                Where-Object { $_.FullName -ne $targetTheme } |
                Remove-Item -Force -ErrorAction SilentlyContinue

            if (-not (Test-Path $targetTheme)) {
                Write-Log "theme file missing after copy: $targetTheme" 'WARN'
                continue
            }

            Set-AbsoluteThemePaths -ThemePath $targetTheme -ThemeDir $target

            $state[$key] = [pscustomobject]@{
                version = $version; themePath = $targetTheme; convertedAt = (Get-Date).ToString('s')
            }
            $converted += [pscustomobject]@{ Name = $display; Path = $targetTheme; Package = $package.Name }
            Write-Log "converted: $display -> $targetTheme"
        } catch {
            Write-Log "failed on $($pack.FullName): $($_.Exception.Message)" 'ERROR'
        } finally {
            Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# 已卸载的包从缓存里剔除，避免文件无限增长
foreach ($name in @($inspected.Keys)) {
    if (-not $installed.ContainsKey($name)) { $inspected.Remove($name) }
}

try {
    $state | ConvertTo-Json -Depth 4 | Set-Content -Path $StatePath -Encoding UTF8
    @($inspected.Keys) | ConvertTo-Json | Set-Content -Path $CachePath -Encoding UTF8
} catch {
    Write-Log "state write failed: $($_.Exception.Message)" 'WARN'
}

if ($converted.Count -gt 0) {
    $names = ($converted | ForEach-Object { $_.Name }) -join ', '
    Write-Log ('converted {0} theme(s): {1}' -f $converted.Count, $names)

    if ($Apply) {
        $first = $converted[0]
        try {
            Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes' -Name CurrentTheme -Value $first.Path
            & rundll32.exe user32.dll,UpdatePerUserSystemParameters ,1 ,True
            Write-Log "applied: $($first.Name)"
        } catch {
            Write-Log "apply failed: $($_.Exception.Message)" 'WARN'
        }
    }
} else {
    Write-Log ('scan finished, nothing to convert ({0} theme package(s) checked)' -f $scanned)
}
