# Runs the project's own test suite several times, each on a fresh copy of the test disk.
param([Parameter(Mandatory)][string]$Image, [Parameter(Mandatory)][string]$OutDir, [int]$Runs = 3)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'This script only runs on GitHub Actions.' }
. "$PSScriptRoot\annotate.ps1"
if (-not (Test-Path build\test.exe)) { Write-Annotation warning 'Test suite' 'test.exe was not built'; exit 0 }
New-Item $OutDir -ItemType Directory -Force | Out-Null

$totals = foreach ($run in 1..$Runs) {
    $img = Join-Path $PWD "suite-$run.vhdx"
    Copy-Item $Image $img
    Mount-DiskImage $img | Out-Null
    $vol = $null
    foreach ($i in 1..60) {
        $vol = Get-CimInstance Win32_Volume | Where-Object FileSystem -eq 'Btrfs' | Select-Object -First 1
        if ($vol) { break }
        Start-Sleep 1
    }
    if (-not $vol) { Write-Annotation warning 'Test suite' "run ${run}: the btrfs volume never appeared"; break }
    $drive = $vol.DriveLetter
    if (-not $drive) { mountvol.exe S: $vol.DeviceID; $drive = 'S:' }

    $t = [Diagnostics.Stopwatch]::StartNew()
    ./build/test.exe "$drive\" | Set-Content "$OutDir\run$run.txt" -Encoding utf8
    "run ${run}: $(Get-Content "$OutDir\run$run.txt" -Tail 1) ($([int]$t.Elapsed.TotalSeconds)s)"

    fsutil.exe volume dismount $drive | Out-Null
    Dismount-DiskImage $img | Out-Null
    if ($drive -eq 'S:') { mountvol.exe S: /D | Out-Null }
    Remove-Item $img -ErrorAction Ignore
    Start-Sleep 3
}
Write-Annotation notice 'Test suite' $totals
exit 0