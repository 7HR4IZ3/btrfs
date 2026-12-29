# Sees how much kernel memory is left behind when Defender looks at files, with NTFS to compare against.
# Run by run.ps1 -DefenderProbe, and uses its variables and functions. Only the first look at a file since it was
# mounted can leave something behind, so each step gets its own files and nothing opens them beforehand.
Add-Type -Path "$PSScriptRoot\Stress.cs"
$log = "$OutDir\defender.txt"
$tags = 'MHBt File CcSc MmCa'
$mp = "$env:ProgramFiles\Windows Defender\MpCmdRun.exe"

function Measure-Step([string]$Name, [scriptblock]$Body) {
    $Name | Add-Content $log
    "  before    $([Stress]::PoolTags($tags))" | Add-Content $log
    $t = [Diagnostics.Stopwatch]::StartNew()
    $r = & $Body
    "  after     $([Stress]::PoolTags($tags)) ($r, $([int]$t.Elapsed.TotalSeconds)s)" | Add-Content $log
    Start-Sleep 45   # several flush intervals, as that's when the driver frees what isn't in use
    "  45s later $([Stress]::PoolTags($tags))" | Add-Content $log
}

function Copy-Files([string]$To) {
    # real programs, libraries and scripts
    robocopy.exe "$env:ProgramFiles\Git" $To /E /NFL /NDL /NJH /NJS /NP /R:0 /MT:8 | Out-Host
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed with $LASTEXITCODE" }
}

$ntfs = "$env:SystemDrive\defender-probe"
foreach ($root in $ntfs, "$drive\defender") {
    foreach ($step in 'read', 'scan') { Copy-Files "$root\$step" }
}
$files = @(Get-ChildItem "$ntfs\scan" -Recurse -File -Force).Count
$drive = Mount-ReadOnly

$p = Get-MpPreference
foreach ($kind in 'ExclusionPath', 'ExclusionExtension', 'ExclusionProcess') {
    if ($p.$kind) { $a = @{ $kind = $p.$kind }; Remove-MpPreference @a -Force }
}
Set-MpPreference -DisableRealtimeMonitoring $false -DisableArchiveScanning $false -Force
Start-Sleep 20
$s = Get-MpComputerStatus
$left = (Get-MpPreference).ExclusionPath
"antivirus=$($s.AntivirusEnabled) real-time=$($s.RealTimeProtectionEnabled) exclusions=$(if ($left) { $left -join ',' } else { 'none' }) files per step=$files" | Set-Content $log

foreach ($where in @{ Name = 'NTFS'; Dir = $ntfs }, @{ Name = 'btrfs'; Dir = "$drive\defender" }) {
    $name = $where.Name; $dir = $where.Dir
    Measure-Step "$name, list" { "$([Stress]::Visit($dir, 'list')) files" }
    Measure-Step "$name, read" { "$([Stress]::Visit("$dir\read", 'read')) files" }
    Measure-Step "$name, Defender scan" {
        $scan = Start-Process $mp "-Scan -ScanType 3 -File `"$dir\scan`" -DisableRemediation" -PassThru -NoNewWindow -RedirectStandardOutput "$OutDir\scan.txt"
        $null = $scan.Handle   # or the exit code is lost
        if ($scan.WaitForExit(300000)) { "exit $($scan.ExitCode): $(Get-Content "$OutDir\scan.txt" | Select-Object -Last 1)" } else { 'still running' }
    }
}

fsutil.exe volume dismount $drive | Out-Host
Dismount-DiskImage $Image | Out-Null
Start-Sleep 5
"unmounted   $([Stress]::PoolTags($tags))" | Add-Content $log

Write-Annotation notice "Kernel memory with Defender ($Variant)" (Get-Content $log)
