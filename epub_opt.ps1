<#
.SYNOPSIS
    Оптимизатор EPUB файлов с дедупликацией изображений.
    Многопоточная версия. Поддержка 7-Zip для ускорения.

.PARAMETER InputPath
    Путь к папке с исходными EPUB файлами.
.PARAMETER OutputPath
    Путь к папке для сохранения оптимизированных EPUB файлов.
.PARAMETER j
    0 - Использовать все ядра (параллельная обработка файлов).
    1 - Последовательно.
    >1 - Заданное число потоков.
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

if (-not (Test-Path $InputPath)) {
    Write-Error "Входной путь не найден: $InputPath"
    exit 1
}
if (-not (Test-Path $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}

$ScriptDir    = $PSScriptRoot
$PngOptScript = Join-Path $ScriptDir "ect_png_strict.ps1"
$JpgOptScript = Join-Path $ScriptDir "jpg_opt_losless.ps1"
$GifOptScript = Join-Path $ScriptDir "gif_opt_losless.ps1"

if (-not $Dedup) {
    foreach ($s in @($PngOptScript, $JpgOptScript, $GifOptScript)) {
        if (-not (Test-Path $s)) {
            Write-Error "Не найден скрипт: $s"
            exit 1
        }
    }
}

$Has7z = [bool](Get-Command 7z -ErrorAction SilentlyContinue)

if ($j -eq 0) {
    $Threads = (Get-CimInstance Win32_Processor).NumberOfCores
} else {
    $Threads = $j
}
$SubScriptJ = if ($Threads -gt 1) { 1 } else { 0 }

Write-Host "Поиск EPUB..." -ForegroundColor Cyan
Write-Host "Использование 7-Zip: $Has7z | Режим только дедупликации (-Dedup): $Dedup" -ForegroundColor Cyan
$EpubFiles = Get-ChildItem -LiteralPath $InputPath -Filter "*.epub" -Recurse -File
Write-Host "Найдено: $($EpubFiles.Count). Потоков: $Threads" -ForegroundColor Cyan

$EpubFiles = $EpubFiles | Sort-Object -Property Length -Descending

$EpubFiles | ForEach-Object -Parallel {
    $EpubFile = $_

    $InputPath    = $using:InputPath
    $OutputPath   = $using:OutputPath
    $PngOptScript = $using:PngOptScript
    $JpgOptScript = $using:JpgOptScript
    $GifOptScript = $using:GifOptScript
    $SubScriptJ   = $using:SubScriptJ
    $GlobalAscii  = $using:AsciiTempMode
    $Use7z        = $using:Has7z
    $DedupOnly    = $using:Dedup

    $LogBuffer = [System.Text.StringBuilder]::new()
    function Log-Message { param($Msg) [void]$LogBuffer.AppendLine($Msg) }

    function Get-EncodedRelativeUrl {
        param([string]$FromDir, [string]$ToFullPath)
        $rel = [System.IO.Path]::GetRelativePath($FromDir, $ToFullPath)
        $parts = $rel -split '[\\/]' | ForEach-Object {
            if ($_ -eq '..' -or $_ -eq '.') { $_ }
            else { [System.Uri]::EscapeDataString($_) }
        }
        return ($parts -join '/')
    }

    function Deduplicate-EpubImages {
        param([string]$RootDir)

        $ImageExts = @('.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp')
        $ImageFiles = Get-ChildItem -LiteralPath $RootDir -Recurse -File |
            Where-Object { $ImageExts -contains $_.Extension.ToLowerInvariant() }

        if ($ImageFiles.Count -lt 2) {
            return [PSCustomObject]@{ Removed = 0; UpdatedFiles = 0 }
        }

        # Собираем пути к обложкам из OPF, чтобы предпочесть их как эталоны
        $CoverPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $OpfFiles = Get-ChildItem -LiteralPath $RootDir -Filter "*.opf" -Recurse -File

        foreach ($Opf in $OpfFiles) {
            try {
                [xml]$xml = [System.IO.File]::ReadAllText($Opf.FullName, [System.Text.Encoding]::UTF8)
                $coverMetaIds = [System.Collections.Generic.HashSet[string]]::new()
                foreach ($meta in $xml.SelectNodes("//*[local-name()='meta' and @name='cover']")) {
                    if ($meta.content) { [void]$coverMetaIds.Add($meta.content) }
                }
                foreach ($item in $xml.SelectNodes("//*[local-name()='manifest']/*[local-name()='item']")) {
                    $isCover = ($item.properties -and ($item.properties -split '\s+') -contains 'cover-image') -or
                               ($item.id -and $coverMetaIds.Contains($item.id))
                    if ($isCover -and $item.href) {
                        $dec = try { [System.Uri]::UnescapeDataString($item.href) } catch { $item.href }
                        $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Opf.DirectoryName, $dec))
                        [void]$CoverPaths.Add($full)
                    }
                }
            } catch {}
        }

        # Хешируем изображения
        $Groups = $ImageFiles | ForEach-Object {
            $fullPath = [System.IO.Path]::GetFullPath($_.FullName)
            [PSCustomObject]@{
                File    = $_
                Full    = $fullPath
                Hash    = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                IsCover = $CoverPaths.Contains($fullPath)
            }
        } | Group-Object -Property Hash | Where-Object { $_.Count -gt 1 }

        if (-not $Groups) {
            return [PSCustomObject]@{ Removed = 0; UpdatedFiles = 0 }
        }

        $DupMap = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($g in $Groups) {
            $sorted = $g.Group | Sort-Object -Property @{Expression = { $_.IsCover }; Descending = $true}, Full
            $keep = $sorted[0].Full
            for ($i = 1; $i -lt $sorted.Count; $i++) {
                $DupMap[$sorted[$i].Full] = $keep
            }
        }

        if ($DupMap.Count -eq 0) {
            return [PSCustomObject]@{ Removed = 0; UpdatedFiles = 0 }
        }

        # 1. Обновляем ссылки во всех текстовых ресурсах
        $TextExts = @('.xhtml', '.html', '.htm', '.css', '.svg', '.ncx', '.xml')
        $TextFiles = Get-ChildItem -LiteralPath $RootDir -Recurse -File |
            Where-Object { $TextExts -contains $_.Extension.ToLowerInvariant() }

        $AttrRegex = [regex]'(?i)(\b(?:src|poster|(?:[a-z0-9_-]+:)?href)\s*=\s*)(["''])([^"'']+)\2'
        $CssRegex  = [regex]'(?i)(url\(\s*)(["'']?)([^)"'']+)\2(\s*\))'
        $Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $UpdatedFilesCount = 0

        foreach ($tf in $TextFiles) {
            $dir  = $tf.DirectoryName
            $text = [System.IO.File]::ReadAllText($tf.FullName, $Utf8NoBom)

            $resolveAndReplace = {
                param([string]$rawRef)
                if ([string]::IsNullOrWhiteSpace($rawRef) -or $rawRef -match '^(?i)(https?:|data:|mailto:|javascript:|#)') {
                    return $null
                }
                $suffix   = ""
                $pathPart = $rawRef
                $qIdx     = $rawRef.IndexOfAny([char[]]@('#', '?'))
                if ($qIdx -ge 0) {
                    $pathPart = $rawRef.Substring(0, $qIdx)
                    $suffix   = $rawRef.Substring($qIdx)
                }
                if ([string]::IsNullOrWhiteSpace($pathPart)) { return $null }

                try {
                    $htmlDecoded = [System.Net.WebUtility]::HtmlDecode($pathPart)
                    $decoded = try { [System.Uri]::UnescapeDataString($htmlDecoded) } catch { $htmlDecoded }

                    if ($decoded.StartsWith('/') -or $decoded.StartsWith('\')) {
                        $trimmed = $decoded.TrimStart('/', '\')
                        $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($RootDir, $trimmed))
                    } else {
                        $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($dir, $decoded))
                    }

                    if ($DupMap.ContainsKey($full)) {
                        $newRel = Get-EncodedRelativeUrl -FromDir $dir -ToFullPath $DupMap[$full]
                        return ($newRel + $suffix)
                    }
                } catch {}
                return $null
            }

            $newText = $AttrRegex.Replace($text, {
                param($m)
                $rep = & $resolveAndReplace $m.Groups[3].Value
                if ($null -ne $rep) {
                    return $m.Groups[1].Value + $m.Groups[2].Value + $rep + $m.Groups[2].Value
                }
                return $m.Value
            })

            $newText = $CssRegex.Replace($newText, {
                param($m)
                $rep = & $resolveAndReplace $m.Groups[3].Value
                if ($null -ne $rep) {
                    return $m.Groups[1].Value + $m.Groups[2].Value + $rep + $m.Groups[2].Value + $m.Groups[4].Value
                }
                return $m.Value
            })

            if ([string]::CompareOrdinal($newText, $text) -ne 0) {
                [System.IO.File]::WriteAllText($tf.FullName, $newText, $Utf8NoBom)
                $UpdatedFilesCount++
            }
        }

        # 2. Чистим <manifest> в .opf файлах
        foreach ($Opf in $OpfFiles) {
            try {
                $xml = [System.Xml.XmlDocument]::new()
                $xml.PreserveWhitespace = $true
                $xml.Load($Opf.FullName)
                $opfChanged = $false

                $items = @($xml.SelectNodes("//*[local-name()='manifest']/*[local-name()='item']"))
                foreach ($item in $items) {
                    if (-not $item.href) { continue }
                    $dec  = try { [System.Uri]::UnescapeDataString($item.href) } catch { $item.href }
                    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Opf.DirectoryName, $dec))
                    if ($DupMap.ContainsKey($full)) {
                        [void]$item.ParentNode.RemoveChild($item)
                        $opfChanged = $true
                    }
                }

                if ($opfChanged) {
                    $writerSettings = [System.Xml.XmlWriterSettings]::new()
                    $writerSettings.Encoding = $Utf8NoBom
                    $writer = [System.Xml.XmlWriter]::Create($Opf.FullName, $writerSettings)
                    try { $xml.Save($writer) } finally { $writer.Close() }
                }
            } catch {
                Log-Message "  Warning: OPF update failed ($($Opf.Name)): $_"
            }
        }

        # 3. Удаляем дубликаты с диска
        foreach ($dupPath in $DupMap.Keys) {
            if (Test-Path -LiteralPath $dupPath) {
                Remove-Item -LiteralPath $dupPath -Force -ErrorAction SilentlyContinue
            }
        }

        return [PSCustomObject]@{ Removed = $DupMap.Count; UpdatedFiles = $UpdatedFilesCount }
    }

    # Пути
    $RelPath = $EpubFile.DirectoryName.Substring($InputPath.Length).TrimStart('\', '/')
    $TargetDir = Join-Path $OutputPath $RelPath
    if (-not (Test-Path $TargetDir)) {
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    }
    $FinalEpubPath = Join-Path $TargetDir $EpubFile.Name

    $TempDirName = "epub_opt_" + [System.Guid]::NewGuid().ToString()
    $TempDir = Join-Path $env:TEMP $TempDirName
    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

    try {
        Log-Message "Processing: $($EpubFile.Name)"

        # --- Распаковка ---
        if ($Use7z) {
            & 7z x "-o$TempDir" $EpubFile.FullName -y *>$null
        } else {
            Expand-Archive -LiteralPath $EpubFile.FullName -DestinationPath $TempDir -Force
        }

        # --- Оптимизация (если не задан -Dedup) ---
        if (-not $DedupOnly) {
            $IsPathAscii = ($TempDir -match "^[\x00-\x7F]*$")
            $UseAsciiMode = $GlobalAscii -or (-not $IsPathAscii)

            function Run-Opt {
                param($Script, $ArgsDict)
                $res = & $Script @ArgsDict *>&1 | Out-String
                if (-not [string]::IsNullOrWhiteSpace($res)) { Log-Message $res.Trim() }
            }

            if ([bool](Get-ChildItem -Path $TempDir -Include "*.png" -File -Recurse -ErrorAction SilentlyContinue)) {
                Run-Opt -Script $PngOptScript -ArgsDict @{InputPath=$TempDir; OutputPath=$TempDir; j=$SubScriptJ; AsciiTempMode=$UseAsciiMode}
            }
            if ([bool](Get-ChildItem -Path $TempDir -Include "*.jpg", "*.jpeg" -File -Recurse -ErrorAction SilentlyContinue)) {
                Run-Opt -Script $JpgOptScript -ArgsDict @{InputPath=$TempDir; OutputPath=$TempDir; j=$SubScriptJ; AsciiTempMode=$UseAsciiMode}
            }
            if ([bool](Get-ChildItem -Path $TempDir -Include "*.gif" -File -Recurse -ErrorAction SilentlyContinue)) {
                Run-Opt -Script $GifOptScript -ArgsDict @{InputPath=$TempDir; OutputPath=$TempDir; j=$SubScriptJ; AsciiTempMode=$UseAsciiMode}
            }
        }

        # --- Дедупликация ---
        $DedupRes = Deduplicate-EpubImages -RootDir $TempDir
        if ($DedupRes.Removed -gt 0) {
            Log-Message "  Dedup: removed $($DedupRes.Removed) duplicate image(s), updated $($DedupRes.UpdatedFiles) file(s)"
        } elseif ($DedupOnly) {
            Copy-Item -LiteralPath $EpubFile.FullName -Destination $FinalEpubPath -Force
            Log-Message "  No duplicates: $($EpubFile.Name) (kept original)"
            Write-Host $LogBuffer.ToString() -ForegroundColor Cyan
            return
        }

        # --- Сборка во временный файл для проверки размера ---
        $TempEpubBuild = Join-Path $env:TEMP ("build_" + [System.Guid]::NewGuid().ToString() + ".epub")

        $CurrentDir = Get-Location
        Set-Location $TempDir
        try {
            if ($Use7z) {
                if (Test-Path "mimetype") {
                    & 7z a -tzip -mx0 $TempEpubBuild "mimetype" *>$null
                }
                & 7z a -tzip -mx9 $TempEpubBuild "*" "-x!mimetype" *>$null
            } else {
                if (Test-Path "mimetype") {
                    Compress-Archive -Path ".\mimetype" -DestinationPath $TempEpubBuild -CompressionLevel NoCompression -Force
                }
                $Content = Get-ChildItem -LiteralPath $TempDir | Where-Object { $_.Name -ne 'mimetype' }
                if ($Content) {
                    Compress-Archive -Path $Content -DestinationPath $TempEpubBuild -Update -CompressionLevel Optimal
                }
            }
        } finally {
            Set-Location $CurrentDir
        }

        # --- Проверка размера ---
        $OrigSize = $EpubFile.Length
        $NewSize  = (Get-Item $TempEpubBuild).Length

        if ($NewSize -lt $OrigSize) {
            Move-Item -LiteralPath $TempEpubBuild -Destination $FinalEpubPath -Force
            Log-Message "  Success: $($EpubFile.Name) ($([math]::Round(($OrigSize-$NewSize)/1KB)) KB saved)"
        } else {
            Copy-Item -LiteralPath $EpubFile.FullName -Destination $FinalEpubPath -Force
            Remove-Item -LiteralPath $TempEpubBuild -Force
            Log-Message "  No gain: $($EpubFile.Name) (kept original)"
        }

    } catch {
        Log-Message "Error $($EpubFile.Name): $_"
    } finally {
        if (Test-Path $TempDir) {
            Remove-Item $TempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host $LogBuffer.ToString() -ForegroundColor Cyan
} -ThrottleLimit $Threads

Write-Host "Все операции завершены." -ForegroundColor Cyan
