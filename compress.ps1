# Near lossless video compression to HEVC for mp4 and mov (extension case does not matter).
# Results go to the Out folder, mirroring the Src structure. Outputs get a suffix " --" (later runs " --2", " --3").
# After a verified successful conversion the ORIGINAL is moved to Src\_success\<same relative path>.
# Originals are never modified or deleted by the script. Src\_success is never scanned.
#
# Examples:
#   .\compress.ps1                                             full run (GPU, quality 28)
#   .\compress.ps1 -SampleSeconds 60 -Quality                  test on the first 60 s of each file (goes to a temp folder)
#
# Params:
#   -Encoder nvenc | x265   nvenc = RTX GPU, fast. x265 = CPU, smaller files, slow
#   -Crf 28                 lower = better quality and bigger file (nvenc CQ, x265 CRF)
#   -Recompress             also process files that are already marked (by name suffix or metadata tag)
#   -DeepCheck              extra integrity check: decode the whole result before accepting it (slower)
#   -Quality                compute SSIM of result vs source (1.0 = identical, above 0.98 is visually clean)
#   -SampleSeconds N        encode only the first N seconds into a temp folder, nothing is moved
#
# Integrity: every result is first written to "<name>.part.<ext>". It becomes the final file only after ffmpeg
# exited with code 0 AND the file passes verification (readable, HEVC video, duration matches the source).
# Leftover .part files from an interrupted run are deleted at the next start.
# A result that is not smaller than the source is discarded and its name goes to _logs\<out>_larger_than_source.txt.

param(
    [string]$Src = (Join-Path $PSScriptRoot "src"),
    [string]$Out = (Join-Path $PSScriptRoot "out"),
    [ValidateSet("x265", "nvenc")][string]$Encoder = "nvenc",
    [int]$Crf = 28,
    [string]$Preset = "slow",
    [int]$SampleSeconds = 0,
    [switch]$Quality,
    [string]$Match = "*",
    [string]$LogDir = (Join-Path $PSScriptRoot "_logs"),
    [string]$Marker = " --",
    [switch]$Recompress,
    [switch]$DeepCheck
)

$ErrorActionPreference = "Stop"
$env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")

# Run number stored in the metadata comment: 0 = not tagged, 1 = tagged (no number or run 1), N = run N
function Get-TagRun([string]$path) {
    $t = "" + (ffprobe -v error -show_entries format_tags=comment -of csv=p=0 $path)
    if ($t -notmatch "compress\.ps1") { return 0 }
    if ($t -match "run (\d+)") { return [int]$Matches[1] }
    return 1
}

# Container duration in seconds, or $null if the file cannot be read (for example a cut off mp4 without its index)
function Get-Duration([string]$path) {
    try {
        $d = "" + (ffprobe -v error -show_entries format=duration -of csv=p=0 $path 2>$null)
        if ($LASTEXITCODE -ne 0 -or -not $d.Trim()) { return $null }
        return [double]$d.Trim()
    } catch { return $null }
}

# Verification of a finished result: readable, has an HEVC video stream, duration matches the expected one
function Test-OutputOk([string]$path, [double]$expectedDur) {
    $d = Get-Duration $path
    if ($null -eq $d) { return $false }
    $codec = ""
    try { $codec = "" + (ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 $path 2>$null) } catch { return $false }
    if ($codec -notmatch "hevc") { return $false }
    # The index is at the file start (faststart), so a cut off file still reports the full duration.
    # Therefore also check that video packets really exist near the end of the file.
    $start = [int][math]::Max(0, [math]::Floor($d) - 3)
    $pts = @()
    try {
        $pts = @(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 -read_intervals "$start%" $path 2>$null |
                Where-Object { $_ -match "^[0-9.]+$" } | ForEach-Object { [double]::Parse($_, [Globalization.CultureInfo]::InvariantCulture) })
    } catch { return $false }
    if ($pts.Count -eq 0) { return $false }
    if (($pts | Measure-Object -Maximum).Maximum -lt ($expectedDur - 1.5)) { return $false }
    if ([math]::Abs($d - $expectedDur) -gt [math]::Max(1.0, $expectedDur * 0.005)) { return $false }
    if ($DeepCheck) {
        & ffmpeg -hide_banner -nostdin -v error -xerror -i $path -f null NUL
        if ($LASTEXITCODE -ne 0) { return $false }
    }
    return $true
}

function Quote([string]$s) { '"' + $s.Replace('"', '\"') + '"' }

function Get-Ssim([string]$encoded, [string]$source, [int]$seconds) {
    $t = @()
    if ($seconds -gt 0) { $t = @("-t", "$seconds") }
    $filter = "[0:v]format=yuv420p[a];[1:v]format=yuv420p[b];[a][b]ssim"
    $all = @("-hide_banner", "-nostdin") + $t + @("-i", $encoded) + $t + @("-i", $source, "-lavfi", $filter, "-f", "null", "NUL")
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "ffmpeg"
    $psi.Arguments = ($all | ForEach-Object { Quote $_ }) -join " "
    $psi.UseShellExecute = $false
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($err -match "All:([0-9.]+)") { return [double]$Matches[1] }
    return $null
}

# Moves a finished original to Src\_success keeping its relative path (adds a timestamp if the name is taken)
function Move-ToSuccess([string]$fullPath, [string]$relPath) {
    $target = Join-Path $successDir $relPath
    New-Item -ItemType Directory -Force (Split-Path $target -Parent) | Out-Null
    if (Test-Path -LiteralPath $target) {
        $dir = Split-Path $target -Parent
        $n = [IO.Path]::GetFileNameWithoutExtension($target)
        $e = [IO.Path]::GetExtension($target)
        $target = Join-Path $dir ("{0}_{1}{2}" -f $n, (Get-Date -Format "yyyyMMddHHmmss"), $e)
    }
    Move-Item -LiteralPath $fullPath -Destination $target
}

# Always the same columns, so rows of different kinds line up in the CSV
function Write-LogRow($row) {
    $full = [ordered]@{ file = ""; status = ""; encoder = ""; crf = ""; sample_s = ""; src_mb = ""; out_mb = ""; saving_pct = ""; ssim = ""; seconds = "" }
    foreach ($p in $row.PSObject.Properties) { $full[$p.Name] = $p.Value }
    [pscustomobject]$full | Export-Csv -LiteralPath $log -Append -NoTypeInformation -Encoding UTF8
}

$markerRegex = [regex]::Escape($Marker) + "(\d+)?$"

if (-not (Test-Path -LiteralPath $Src)) { throw "Src folder not found: $Src" }
$logName = (Split-Path $Out -Leaf)
$realOut = $Out

# One run per Out folder at a time (a second window would delete the first one's .part files)
$mutex = $null
if ($SampleSeconds -le 0) {
    $md5 = [Security.Cryptography.MD5]::Create()
    $hash = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($realOut.ToLower()))).Replace("-", "")
    $mutex = New-Object System.Threading.Mutex($false, "compress_ps1_$hash")
    $got = $false
    try { $got = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { Write-Host "Another run is already using $realOut. Exit." -ForegroundColor Red; exit 1 }
}

# Sample tests never touch the real output folder: they go to a temp folder
if ($SampleSeconds -gt 0) { $Out = Join-Path $env:TEMP "compress_samples"; $logName = "samples" }
New-Item -ItemType Directory -Force $Out, $LogDir | Out-Null
$srcFull = (Resolve-Path -LiteralPath $Src).Path.TrimEnd("\")
$successDir = Join-Path $srcFull "_success"
$log = Join-Path $LogDir ($logName + ".csv")

try {
    # Leftovers of an interrupted run
    if ($SampleSeconds -le 0) {
        $stale = @(Get-ChildItem -LiteralPath $Out -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "\.part\.(mp4|mov)$" })
        foreach ($s in $stale) { Remove-Item -LiteralPath $s.FullName -Force; Write-Host "Removed unfinished file: $($s.Name)" -ForegroundColor Yellow }
    }

    $files = @(Get-ChildItem -LiteralPath $srcFull -Recurse -File | Where-Object {
            $_.Extension -match "^\.(mp4|mov)$" -and $_.Name -like $Match -and
            -not $_.FullName.StartsWith($successDir + "\", [StringComparison]::OrdinalIgnoreCase)
        })
    Write-Host ("Found {0} files. Encoder={1} CRF={2} Preset={3} Sample={4}s" -f $files.Count, $Encoder, $Crf, $Preset, $SampleSeconds)

    foreach ($f in $files) {
        $rel = $f.FullName.Substring($srcFull.Length).TrimStart("\")

        # Already made by this script: name ends with the marker (optionally plus run number), or (fallback) the metadata comment says so
        $nameNoExt = [IO.Path]::GetFileNameWithoutExtension($f.Name)
        $m = [regex]::Match($nameNoExt, $markerRegex)
        $prevRun = 0
        $how = ""
        if ($m.Success) {
            $prevRun = if ($m.Groups[1].Success) { [int]$m.Groups[1].Value } else { 1 }
            $how = "name marker"
        } else {
            $prevRun = Get-TagRun $f.FullName
            if ($prevRun -gt 0) { $how = "metadata tag" }
        }
        if ($prevRun -gt 0 -and -not $Recompress) {
            Write-Host "SKIP already compressed ($how, run $prevRun): $rel"
            continue
        }
        $run = $prevRun + 1

        $relDir = Split-Path $rel -Parent
        $destDir = if ($relDir) { Join-Path $Out $relDir } else { $Out }
        $ext = $f.Extension.ToLower()
        $base = if ($m.Success) { $nameNoExt.Substring(0, $m.Index) } else { $nameNoExt }
        $base = if ($run -le 1) { $base + $Marker } else { $base + $Marker + $run }
        if ($SampleSeconds -gt 0) { $base = "{0}_sample_{1}_crf{2}" -f $base, $Encoder, $Crf }
        $dest = Join-Path $destDir ($base + $ext)
        $tmp = Join-Path $destDir ($base + ".part" + $ext)

        $dur = Get-Duration $f.FullName
        if ($null -eq $dur) {
            Write-Host "FAILED (source unreadable): $rel" -ForegroundColor Red
            Write-LogRow ([pscustomobject]@{ file = $rel; status = "source_unreadable" })
            continue
        }
        $expectedDur = if ($SampleSeconds -gt 0) { [math]::Min($SampleSeconds, $dur) } else { $dur }

        if (Test-Path -LiteralPath $dest) {
            if ($SampleSeconds -gt 0) { Write-Host "SKIP exists: $rel"; continue }
            if (Test-OutputOk $dest $expectedDur) {
                # Output is complete and valid (for example the run stopped before the original was moved)
                Write-Host "ALREADY DONE (verified), moving original to _success: $rel"
                Move-ToSuccess $f.FullName $rel
                Write-LogRow ([pscustomobject]@{ file = $rel; status = "already_done" })
                continue
            }
            Write-Host "Existing output is broken or incomplete, deleting and redoing: $dest" -ForegroundColor Yellow
            Remove-Item -LiteralPath $dest -Force
        }

        New-Item -ItemType Directory -Force $destDir | Out-Null

        $pix = (ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of csv=p=0 $f.FullName).Trim()
        $ten = $pix -match "10"

        $a = @("-hide_banner", "-nostdin", "-y", "-loglevel", "error")
        if ($SampleSeconds -gt 0) { $a += @("-t", "$SampleSeconds") }
        $a += @("-i", $f.FullName, "-map", "0:v:0", "-map", "0:a?", "-map_metadata", "0", "-c:a", "copy")
        if ($Encoder -eq "x265") {
            $pf = if ($ten) { "yuv420p10le" } else { "yuv420p" }
            $a += @("-c:v", "libx265", "-preset", $Preset, "-crf", "$Crf", "-pix_fmt", $pf, "-x265-params", "log-level=error")
        } else {
            $pf = if ($ten) { "p010le" } else { "yuv420p" }
            $a += @("-c:v", "hevc_nvenc", "-preset", "p7", "-tune", "hq", "-rc", "vbr", "-cq", "$Crf", "-b:v", "0",
                "-spatial-aq", "1", "-rc-lookahead", "32", "-pix_fmt", $pf)
        }
        $tagText = "Compressed by compress.ps1 ($Encoder, quality $Crf, run $run)"
        $a += @("-metadata", "comment=$tagText", "-tag:v", "hvc1", "-movflags", "+faststart", $tmp)

        Write-Host ("ENCODE: {0}  ({1} MB, {2}, {3:N0} s)" -f $rel, [math]::Round($f.Length / 1MB, 1), $pix, $dur)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        & ffmpeg @a
        $code = $LASTEXITCODE
        $sw.Stop()

        # Verification before the result is accepted
        $okEnc = ($code -eq 0) -and (Test-Path -LiteralPath $tmp) -and (Test-OutputOk $tmp $expectedDur)
        if (-not $okEnc) {
            Write-Host "FAILED (exit $code or verification failed), removed, original stays in src: $rel" -ForegroundColor Red
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            Write-LogRow ([pscustomobject]@{ file = $rel; status = "failed"; encoder = $Encoder; crf = $Crf })
            continue
        }

        $outSize = (Get-Item -LiteralPath $tmp).Length
        $expectedSize = if ($SampleSeconds -gt 0 -and $dur -gt $SampleSeconds) { $f.Length * ($SampleSeconds / $dur) } else { $f.Length }
        $saving = [math]::Round((1 - $outSize / $expectedSize) * 100, 1)

        $ssim = $null
        if ($Quality) { $ssim = Get-Ssim $tmp $f.FullName $SampleSeconds }

        $status = "ok"
        if ($SampleSeconds -le 0 -and $outSize -ge $f.Length) {
            # Not smaller than the source: discard the result, keep the original in src, record the name
            $status = "larger_than_source"
            Remove-Item -LiteralPath $tmp -Force
            Add-Content -LiteralPath (Join-Path $LogDir ($logName + "_larger_than_source.txt")) -Value $rel -Encoding UTF8
        } else {
            Move-Item -LiteralPath $tmp -Destination $dest
            (Get-Item -LiteralPath $dest).LastWriteTime = $f.LastWriteTime
            (Get-Item -LiteralPath $dest).CreationTime = $f.CreationTime
            if ($SampleSeconds -le 0) { Move-ToSuccess $f.FullName $rel }
        }

        Write-Host ("{0}: saving {1}%  ssim={2}  time={3:N0}s" -f $status, $saving, $ssim, $sw.Elapsed.TotalSeconds)
        Write-LogRow ([pscustomobject]@{
                file = $rel; status = $status; encoder = $Encoder; crf = $Crf; sample_s = $SampleSeconds
                src_mb = [math]::Round($f.Length / 1MB, 1); out_mb = [math]::Round($outSize / 1MB, 1)
                saving_pct = $saving; ssim = $ssim; seconds = [math]::Round($sw.Elapsed.TotalSeconds)
            })
    }
    Write-Host "Done. Log: $log"
} finally {
    if ($mutex) { try { $mutex.ReleaseMutex() } catch { } }
}
