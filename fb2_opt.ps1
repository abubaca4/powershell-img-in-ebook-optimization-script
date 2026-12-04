<#
.SYNOPSIS
    Оптимизатор FB2 и FB2.ZIP файлов с дедупликацией изображений.
    Извлекает изображения, оптимизирует их, убирает дубликаты и упаковывает обратно с проверкой размера.
    Поддерживает многопоточность и ускорение упаковки/распаковки через 7-Zip.

.PARAMETER InputPath
    Путь к исходной папке с книгами.
.PARAMETER OutputPath
    Путь к папке для сохранения оптимизированных книг.
.PARAMETER j
    0 - Использовать все ядра (параллельная обработка файлов, скрипты в 1 поток).
    1 - Последовательная обработка файлов (скрипты используют свои механизмы многопоточности).
    >1 - Заданное число потоков для файлов (скрипты в 1 поток).
.PARAMETER Dedup
    Пропустить оптимизацию картинок и выполнить только удаление дубликатов.
#>
param(
    [Parameter(Mandatory=$true, Position=0)][string]$InputPath,
    [Parameter(Mandatory=$true, Position=1)][string]$OutputPath,
    [int]$j = 0,
    [switch]$AsciiTempMode,
    [switch]$Dedup
)

$ScriptDir  = $PSScriptRoot
$ScriptJpeg = Join-Path $ScriptDir "jpg_opt_losless.ps1"
$ScriptPng  = Join-Path $ScriptDir "ect_png_strict.ps1"
$ScriptGif  = Join-Path $ScriptDir "gif_opt_losless.ps1"

if (-not $Dedup) {
    if (-not (Test-Path $ScriptJpeg) -or -not (Test-Path $ScriptPng) -or -not (Test-Path $ScriptGif)) {
        Write-Error "Не найдены скрипты оптимизации в папке $ScriptDir"
        exit 1
    }
}

$Has7z = [bool](Get-Command 7z -ErrorAction SilentlyContinue)

if ($j -eq 0) {
    $Threads = (Get-CimInstance Win32_Processor).NumberOfCores
} else {
    $Threads = $j
}
$SubScriptJ = if ($Threads -gt 1) { 1 } else { 0 }

if (-not (Test-Path -LiteralPath $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}

Write-Host "Сканирование папки: $InputPath" -ForegroundColor Green
Write-Host "Использование 7-Zip: $Has7z | Режим только дедупликации (-Dedup): $Dedup" -ForegroundColor Green
$Files = Get-ChildItem -LiteralPath $InputPath -Include "*.fb2", "*.zip" -Recurse -File
Write-Host "Найдено: $($Files.Count). Потоков: $Threads" -ForegroundColor Green

$Files = $Files | Sort-Object -Property Length -Descending

$Files | ForEach-Object -Parallel {
    # Регистрация кодовых страниц (windows-1251 и др.) для PowerShell 7
    [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)

    $File = $_

    $InputPath    = $using:InputPath
    $OutputPath   = $using:OutputPath
    $ScriptJpeg   = $using:ScriptJpeg
    $ScriptPng    = $using:ScriptPng
    $ScriptGif    = $using:ScriptGif
    $SubScriptJ   = $using:SubScriptJ
    $GlobalAscii  = $using:AsciiTempMode
    $Use7z        = $using:Has7z
    $DedupOnly    = $using:Dedup

    $LogBuffer = [System.Text.StringBuilder]::new()
    function Log-Message { param($Msg) [void]$LogBuffer.AppendLine($Msg) }

    function Get-FileEncoding {
        param([string]$FilePath)
        $bytes = [System.IO.File]::ReadAllBytes($FilePath) | Select-Object -First 4

        if ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { return [System.Text.Encoding]::UTF8 }
        if ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { return [System.Text.Encoding]::Unicode }
        if ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) { return [System.Text.Encoding]::BigEndianUnicode }

        try {
            $bytes = [System.IO.File]::ReadAllBytes($FilePath) | Select-Object -First 1024
            $text = [System.Text.Encoding]::ASCII.GetString($bytes)
            $match = [regex]::Match($text, 'encoding\s*=\s*["'']([^"'']+)["'']')
            if ($match.Success) {
                $encodingName = $match.Groups[1].Value
                try {
                    return [System.Text.Encoding]::GetEncoding($encodingName)
                } catch {
                    Log-Message "Не удалось получить кодировку '$encodingName'. Используется UTF-8."
                }
            }
        } catch {}

        return [System.Text.UTF8Encoding]::new($false)
    }

    function Run-ImageOptimizers {
        param($ImgDirIn, $ImgDirOut)

        if (-not (Test-Path -LiteralPath $ImgDirOut)) {
            New-Item -ItemType Directory -Path $ImgDirOut -Force | Out-Null
        }

        $IsPathAscii = ($ImgDirIn -match "^[\x00-\x7F]*$") -and ($ImgDirOut -match "^[\x00-\x7F]*$")
        $UseAsciiMode = $GlobalAscii -or (-not $IsPathAscii)

        if ($true -in (Test-Path (Join-Path $ImgDirIn "*.jpg"), (Join-Path $ImgDirIn "*.jpeg") -PathType Leaf)) {
            $res = & $ScriptJpeg -InputPath $ImgDirIn -OutputPath $ImgDirOut -j $SubScriptJ -AsciiTempMode:$UseAsciiMode *>&1 | Out-String
            if ($res) { Write-Output $res.Trim() }
        }
        if (Test-Path (Join-Path $ImgDirIn "*.png") -PathType Leaf) {
            $res = & $ScriptPng -InputPath $ImgDirIn -OutputPath $ImgDirOut -j $SubScriptJ -AsciiTempMode:$UseAsciiMode *>&1 | Out-String
            if ($res) { Write-Output $res.Trim() }
        }
        if (Test-Path (Join-Path $ImgDirIn "*.gif") -PathType Leaf) {
            $res = & $ScriptGif -InputPath $ImgDirIn -OutputPath $ImgDirOut -j $SubScriptJ -AsciiTempMode:$UseAsciiMode *>&1 | Out-String
            if ($res) { Write-Output $res.Trim() }
        }
    }

    function Process-Fb2Content {
        param($FilePath)

        $NoChangeResult = [PSCustomObject]@{
            Changed       = $false
            ImagesSmaller = $false
            SavedImgBytes = [long]0
        }

        $encoding = Get-FileEncoding -FilePath $FilePath
        $Content = [System.IO.File]::ReadAllText($FilePath, $encoding)
        $Regex = [regex]'(?si)<binary\s+(?=[^>]*\bid\s*=\s*["'']([^"'']+)["''])(?=[^>]*\bcontent-type\s*=\s*["'']([^"'']+)["''])[^>]*>\s*(.*?)\s*<\/binary>'
        $MatchesFound = $Regex.Matches($Content)

        if ($MatchesFound.Count -eq 0) { return $NoChangeResult }

        $TempSessionId = [System.IO.Path]::GetRandomFileName()
        $TempDirBase   = Join-Path $env:TEMP "fb2opt_$TempSessionId"
        $TempImgIn     = Join-Path $TempDirBase "in"
        $TempImgOut    = Join-Path $TempDirBase "out"

        New-Item -ItemType Directory -Path $TempImgIn -Force | Out-Null
        New-Item -ItemType Directory -Path $TempImgOut -Force | Out-Null

        $FilesMap   = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        $OrderedIds = [System.Collections.Generic.List[string]]::new()
        $HasImages  = $false
        $idx        = 0
        [long]$OrigImgBytes = 0
        [long]$NewImgBytes  = 0

        try {
            foreach ($Match in $MatchesFound) {
                $Id          = $Match.Groups[1].Value
                $ContentType = $Match.Groups[2].Value
                $Base64      = $Match.Groups[3].Value
                $SafeName    = $Id -replace '[\\/:*?"<>|]', '_'

                $Ext = ".bin"
                if ($ContentType -match "jpeg|jpg") { $Ext = ".jpg" }
                elseif ($ContentType -match "png")  { $Ext = ".png" }
                elseif ($ContentType -match "gif")  { $Ext = ".gif" }

                if ($Ext -match "\.(jpg|png|gif)") { $HasImages = $true }

                $idx++
                $FileName = "${idx}_${SafeName}${Ext}"
                $SavePath = Join-Path $TempImgIn $FileName

                try {
                    $Bytes = [System.Convert]::FromBase64String($Base64)
                    $OrigImgBytes += $Bytes.Length
                    [System.IO.File]::WriteAllBytes($SavePath, $Bytes)
                    if (-not $FilesMap.ContainsKey($Id)) {
                        $FilesMap[$Id] = $FileName
                        $OrderedIds.Add($Id)
                    }
                } catch {}
            }

            if ($FilesMap.Count -eq 0) { return $NoChangeResult }

            # --- Оптимизация (если не задан -Dedup) ---
            if (-not $DedupOnly -and $HasImages) {
                $OptLogs = Run-ImageOptimizers -ImgDirIn $TempImgIn -ImgDirOut $TempImgOut | Out-String
                if (-not [string]::IsNullOrWhiteSpace($OptLogs)) {
                    Log-Message $OptLogs.Trim()
                }
            }

            # --- Дедупликация по SHA-256 ---
            $HashToCanonicalId = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $DupIdMap          = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
            $FinalPathMap      = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)

            foreach ($Id in $OrderedIds) {
                $FileName   = $FilesMap[$Id]
                $OptPath    = Join-Path $TempImgOut $FileName
                $SrcPath    = Join-Path $TempImgIn $FileName
                $TargetFile = if ((-not $DedupOnly) -and (Test-Path -LiteralPath $OptPath)) { $OptPath } else { $SrcPath }

                if (Test-Path -LiteralPath $TargetFile) {
                    $FinalPathMap[$Id] = $TargetFile
                    $hash = (Get-FileHash -LiteralPath $TargetFile -Algorithm SHA256).Hash
                    if ($HashToCanonicalId.ContainsKey($hash)) {
                        $DupIdMap[$Id] = $HashToCanonicalId[$hash]
                    } else {
                        $HashToCanonicalId[$hash] = $Id
                        $NewImgBytes += (Get-Item -LiteralPath $TargetFile).Length
                    }
                }
            }

            if ($DupIdMap.Count -gt 0) {
                Log-Message "  Dedup: removed $($DupIdMap.Count) duplicate image(s)"
            }

            if (($DedupOnly -or (-not $HasImages)) -and $DupIdMap.Count -eq 0) {
                return $NoChangeResult
            }

            $SeenCanonical = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

            $Evaluator = {
                param($Match)
                $Id          = $Match.Groups[1].Value
                $ContentType = $Match.Groups[2].Value

                if ($DupIdMap.ContainsKey($Id)) {
                    return ""
                }

                if (-not $SeenCanonical.Add($Id)) {
                    return ""
                }

                if (-not $DedupOnly -and $FinalPathMap.ContainsKey($Id)) {
                    $NewBytes  = [System.IO.File]::ReadAllBytes($FinalPathMap[$Id])
                    $NewBase64 = [System.Convert]::ToBase64String($NewBytes)
                    return "<binary id=`"$Id`" content-type=`"$ContentType`">$NewBase64</binary>"
                }

                return $Match.Value
            }

            $NewContent = $Regex.Replace($Content, $Evaluator)

            # Перенаправляем ссылки на удалённые дубликаты
            if ($DupIdMap.Count -gt 0) {
                $RefRegex = [regex]'(?i)(\b(?:[a-z0-9_-]+:)?href\s*=\s*["'']#)([^"'']+)(["''])'
                $NewContent = $RefRegex.Replace($NewContent, {
                    param($m)
                    $targetId = $m.Groups[2].Value
                    if ($DupIdMap.ContainsKey($targetId)) {
                        return $m.Groups[1].Value + $DupIdMap[$targetId] + $m.Groups[3].Value
                    }
                    $unescaped = try { [System.Uri]::UnescapeDataString($targetId) } catch { $targetId }
                    if ($DupIdMap.ContainsKey($unescaped)) {
                        return $m.Groups[1].Value + $DupIdMap[$unescaped] + $m.Groups[3].Value
                    }
                    return $m.Value
                })
            }

            [System.IO.File]::WriteAllText($FilePath, $NewContent, $encoding)
            $SavedImgBytes = $OrigImgBytes - $NewImgBytes
            return [PSCustomObject]@{
                Changed       = $true
                ImagesSmaller = ($SavedImgBytes -gt 0)
                SavedImgBytes = $SavedImgBytes
            }
        } finally {
            if (Test-Path -LiteralPath $TempDirBase) {
                Remove-Item -LiteralPath $TempDirBase -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # --- Основное тело параллельного блока ---
    $RelPath = $File.DirectoryName.Substring($InputPath.Length).TrimStart('\', '/')
    $DestDir = Join-Path $OutputPath $RelPath
    if (-not (Test-Path -LiteralPath $DestDir)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $DestFile = Join-Path $DestDir $File.Name

    Log-Message "Start: $($File.Name)"

    if ($File.Extension -eq ".fb2") {
        $OriginalSize = (Get-Item -LiteralPath $File.FullName).Length

        Copy-Item -LiteralPath $File.FullName -Destination $DestFile -Force
        $Res = Process-Fb2Content -FilePath $DestFile

        if ($Res.Changed) {
            $NewSize = (Get-Item -LiteralPath $DestFile).Length
            if ($NewSize -ge $OriginalSize) {
                Copy-Item -LiteralPath $File.FullName -Destination $DestFile -Force
                Log-Message "  No gain: $($File.Name) (kept original)"
            } else {
                Log-Message "  Saved space: $($File.Name) ($([math]::Round(($OriginalSize-$NewSize)/1KB, 1)) KB)"
            }
        } else {
            Log-Message "  No changes: $($File.Name) (kept as is)"
        }
    } elseif ($File.Extension -eq ".zip") {
        $ZipTempDir = Join-Path $env:TEMP ("fb2opt_zip_" + [System.Guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $ZipTempDir -Force | Out-Null

        try {
            if ($Use7z) {
                & 7z x "-o$ZipTempDir" $File.FullName -y *>$null
            } else {
                Expand-Archive -LiteralPath $File.FullName -DestinationPath $ZipTempDir -Force
            }

            $AnyChanged = $false
            [long]$TotalSavedImgBytes = 0
            $InnerFb2 = Get-ChildItem -Path $ZipTempDir -Filter "*.fb2" -Recurse
            foreach ($Fb2 in $InnerFb2) {
                $Fb2Res = Process-Fb2Content -FilePath $Fb2.FullName
                if ($Fb2Res.Changed) {
                    $AnyChanged = $true
                    $TotalSavedImgBytes += $Fb2Res.SavedImgBytes
                }
            }
            $AnyImagesSmaller = ($TotalSavedImgBytes -gt 0)

            if ($DedupOnly -and (-not $AnyChanged)) {
                Copy-Item -LiteralPath $File.FullName -Destination $DestFile -Force
                Log-Message "  No duplicates: $($File.Name) (kept original)"
                Write-Host $LogBuffer.ToString() -ForegroundColor Yellow
                return
            }

            $TempZipFile = Join-Path $env:TEMP ([System.Guid]::NewGuid().ToString() + ".zip")

            $CurrentDir = Get-Location
            Set-Location $ZipTempDir
            try {
                if ($Use7z) {
                    & 7z a -tzip -mx9 $TempZipFile "*" *>$null
                } else {
                    $ItemsToZip = Get-ChildItem -Path $ZipTempDir
                    Compress-Archive -Path $ItemsToZip.FullName -DestinationPath $TempZipFile -Force
                }
            } finally {
                Set-Location $CurrentDir
            }

            $OriginalSize = (Get-Item -LiteralPath $File.FullName).Length
            $NewSize      = (Get-Item -LiteralPath $TempZipFile).Length

            if ($NewSize -lt $OriginalSize) {
                Move-Item -LiteralPath $TempZipFile -Destination $DestFile -Force
                Log-Message "  Saved space: $($File.Name) ($([math]::Round(($OriginalSize-$NewSize)/1KB, 1)) KB)"
            } elseif ($AnyImagesSmaller) {
                Move-Item -LiteralPath $TempZipFile -Destination $DestFile -Force
                Log-Message "  Updated (images -$([math]::Round($TotalSavedImgBytes/1KB, 1)) KB, zip +$([math]::Round(($NewSize-$OriginalSize)/1KB, 1)) KB): $($File.Name)"
            } else {
                Copy-Item -LiteralPath $File.FullName -Destination $DestFile -Force
                Remove-Item -LiteralPath $TempZipFile -Force
                Log-Message "  No gain: $($File.Name) (kept original)"
            }
        } catch {
            Log-Message "Error zip processing $($File.Name): $_"
        } finally {
            if (Test-Path -LiteralPath $ZipTempDir) {
                Remove-Item -LiteralPath $ZipTempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Write-Host $LogBuffer.ToString() -ForegroundColor Yellow
} -ThrottleLimit $Threads

Write-Host "Оптимизация завершена." -ForegroundColor Green
