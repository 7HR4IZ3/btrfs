# Mounts a throwaway btrfs disk with linuxbtrfs.exe on a CI machine and puts it through a test.
param([Parameter(Mandatory)][string]$Image, [Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$Scenario)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'This script only runs on GitHub Actions.' }
. "$PSScriptRoot\annotate.ps1"
. "$PSScriptRoot\crash.ps1"
$log = "$OutDir\windows.txt"
$out = "$OutDir\linuxbtrfs.txt"
trap {
    $t = @("$_", $_.InvocationInfo.PositionMessage, '--- steps') + @(Get-Content $log -ErrorAction Ignore)
    Write-Annotation error "$Scenario failed" $t
    Write-Annotation error "$Scenario program output" @(Get-Content "$out*" -ErrorAction Ignore | Select-Object -Last 45)
    Write-Annotation error "$Scenario crash" @(Get-CrashNames ($Exe -replace '\.exe$', '-symbols.exe') @(Get-Content "$out*" -ErrorAction Ignore))
    break
}
Add-Type -Path "$PSScriptRoot\Stress.cs", "$PSScriptRoot\More.cs"
$env:PATH += ";${env:ProgramFiles(x86)}\WinFsp\bin"
$Image = (Resolve-Path $Image).Path
$Exe = (Resolve-Path $Exe).Path
$drive = 'R:'
$opts = if ($Scenario -eq 'zstd') { 'compress-force=zstd,commit=2' } else { 'commit=2' }   # commit often, as that's where things can go wrong

Mount-DiskImage $Image | Out-Null
$number = (Get-DiskImage $Image | Get-Disk).Number
$part = "\\.\Harddisk${number}Partition1"
Get-Partition -DiskNumber $number | Format-Table PartitionNumber, DriveLetter, Type, Size | Out-Host

$script:runs = 0
function Start-Drive {
    $script:runs++
    $script:proc = Start-Process $Exe -ArgumentList '--mem=1024', "--opts=$opts", $part, $drive -PassThru -NoNewWindow `
        -RedirectStandardOutput "$out$runs" -RedirectStandardError "$out$runs.err"
    $null = $proc.Handle   # or the exit code is lost
    foreach ($i in 1..120) {
        if (Test-Path "$drive\") { return }
        if ($proc.HasExited) { throw "the program ended with exit code $($proc.ExitCode)" }
        Start-Sleep -Milliseconds 500
    }
    throw 'the drive never appeared'
}
function Stop-Drive {
    & $Exe --stop $drive
    if ($LASTEXITCODE -ne 0) { throw 'could not ask the program to stop' }
    if (-not $proc.WaitForExit(180000)) { throw 'the program did not stop' }
    if ($proc.ExitCode -ne 0) { throw "the program ended with exit code $($proc.ExitCode)" }
}
function Step($Name, [scriptblock]$Body) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    $r = & $Body
    if ($proc.HasExited) { throw "the program ended during '$Name' with exit code $($proc.ExitCode)" }
    "{0,-28} {1,5:n0}s  {2}" -f $Name, $t.Elapsed.TotalSeconds, ($r -join ' ') | Tee-Object $log -Append | Out-Host
    Start-Sleep 3
}
function Assert($What, $Ok) { if (-not $Ok) { throw "wrong: $What" } }

# --- does it work at all?
$p = Start-Process $Exe -ArgumentList '--test', $part -PassThru -NoNewWindow -Wait -RedirectStandardOutput "${out}0" -RedirectStandardError "${out}0.err"
if ($p.ExitCode -ne 0) { throw "mounting and unmounting ended with exit code $($p.ExitCode)" }
Start-Drive
$w = "$drive\windows"
New-Item $w -ItemType Directory | Out-Null
Step 'basics' {
    [IO.File]::WriteAllText("$w\Hello.txt", 'hello')
    Assert 'reads back'        ([IO.File]::ReadAllText("$w\Hello.txt") -ceq 'hello')
    Assert 'ignores case'      ([IO.File]::ReadAllText("$w\HELLO.TXT") -ceq 'hello')
    [IO.File]::Move("$w\Hello.txt", "$w\hello.txt")
    Assert 'changes case'      ((Get-ChildItem $w).Name -ceq 'hello.txt')
    [IO.File]::WriteAllText("$w\Größe 日本.txt", 'x')
    Assert 'other alphabets'   ([IO.File]::Exists("$w\GRÖSSE 日本.txt") -or [IO.File]::Exists("$w\GRÖßE 日本.txt"))
    [IO.File]::SetLastWriteTimeUtc("$w\hello.txt", [datetime]'2020-02-03T04:05:06Z')
    Assert 'keeps times'       ([IO.File]::GetLastWriteTimeUtc("$w\hello.txt") -eq ([datetime]'2020-02-03T04:05:06Z').ToUniversalTime())
    $v = [IO.DriveInfo]::new('R')
    "format=$($v.DriveFormat) free_mb=$([math]::Round($v.AvailableFreeSpace / 1MB)) of $([math]::Round($v.TotalSize / 1MB))"
}

switch ($Scenario) {
    'races' {
        Step 'race: create same name'  { [Stress]::RaceCreate("$w\Race", 8, 1000) }
        Step 'race: open or create'    { [Stress]::RaceOpen("$w\RaceOpen", 8, 1000) }
        Step 'race: replace same name' { [Stress]::RaceReplace("$w\Replace", 8, 300) }
        Step 'time: open, write, close' { [Stress]::OpenWriteClose("$w\Timing", 3000) }
        Step 'race: write, last close' { [Stress]::RaceWrite("$w\RaceWrite", 4, 8, 2000, $false) }
        Step 'race: write, kept open'  { [Stress]::RaceWrite("$w\RaceWrite2", 4, 8, 2000, $true) }
        Step 'race: append'            { [Stress]::RaceAppend("$w\RaceAppend", 8, 3000) }
        Step 'race: preallocate'       { [Stress]::RacePrealloc("$w\RacePrealloc", 8, 300) }
        Step 'race: cached, uncached'  { [Stress]::RaceUncached("$w\RaceUncached", 8, 2000) }
    }
    'main' {
        Step 'shared: change original' { [Stress]::Shared("$drive\work", 0) }
        Step 'churn 1'                 { [Stress]::Churn("$w\Churn", 4, 1500, 1) }
        Step 'big files, all deleted'  { [Stress]::Big("$w\Big1", 8, 150, $false) }
        Step 'preallocate and delete'  { [Stress]::PreallocDelete("$w\Prealloc", 450) }
        Step 'preallocated by Linux'   { [Stress]::LinuxPrealloc("$drive\prealloc") }
        Step 'shared: empty snapshot'  { [Stress]::Shared("$drive\snap", 1) }
        Step 'shared: empty original'  { [Stress]::Shared("$drive\work", 1) }
        Step 'big files, one kept'     { [Stress]::Big("$w\Big2", 8, 150, $true) }
        Step 'churn 2'                 { [Stress]::Churn("$w\Churn2", 4, 1500, 100) }
    }
    'zstd' {
        Step 'read what Linux compressed' { [More]::CheckList("$drive\zstd", "$drive\zstd.sha256") }
        Move-Item "$drive\zstd" "$w\Linux"
        $files = [IO.Directory]::GetFiles("$w\Linux")
        Step 'edit what Linux compressed' { [More]::Edit("$w\LinuxNew", $files, 4, 1500, 1, $false) }
        Step 'edit new files'             { [More]::Edit("$w\New", @(), 4, 1500, 2, $false) }
        Step 'edit, flushing each write'  { [More]::Edit("$w\Flushed", @(), 4, 400, 3, $true) }
    }
    'full' {
        Step 'edit with space left'  { [More]::Edit("$w\Before", @(), 4, 500, 1, $true) }
        Step 'fill up'               { [More]::Fill("$w\Fill", 1) }
        Step 'edit while full'       { [More]::Edit("$w\While", @([IO.Directory]::GetFiles("$w\Before")), 4, 500, 2, $true) }
        Step 'delete some'           { [More]::Thin("$w\Fill", 4) }
        Start-Sleep 10
        Step 'edit with some space'  { [More]::Edit("$w\After", @(), 4, 300, 3, $true) }
        Step 'fill up again'         { [More]::Fill("$w\Fill", 2) }
        Step 'delete half'           { [More]::Thin("$w\Fill", 2) }
        Start-Sleep 10
        Step 'edit at the end'       { [More]::Edit("$w\End", @(), 4, 300, 4, $true) }
    }
    'crash' {
        # A shadow copy of C: holds the disk image as it was at one instant, just as if the power had gone.
        Step 'files made long before' { [More]::Edit("$w\Settled", @(), 4, 600, 1, $true) }
        Start-Sleep 10
        "manifest: $([More]::WriteManifest($w, "$OutDir\manifest.sha256")) files" | Tee-Object $log -Append | Out-Host
        [More]::StartChurn("$w\During")
        foreach ($i in 1..3) {
            Start-Sleep -Milliseconds (Get-Random -Minimum 6000 -Maximum 12000)
            $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = 'C:\'; Context = 'ClientAccessible' }
            if ($r.ReturnValue -ne 0) { throw "shadow copy failed with $($r.ReturnValue)" }
            $s = Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $r.ShadowID
            New-Item "$OutDir\cut$i" -ItemType Directory | Out-Null
            [IO.File]::Copy("$($s.DeviceObject)\$($Image.Substring(3))", "$OutDir\cut$i\fs.vhdx")
            Copy-Item "$OutDir\manifest.sha256" "$OutDir\cut$i"
            "power cut $i at $(Get-Date -Format T)" | Tee-Object $log -Append | Out-Host
        }
        # the program itself dies while busy, and is started again
        Stop-Process $proc -Force
        $null = $proc.WaitForExit(30000)
        [More]::StopChurn() | Out-Host
        Start-Sleep 5
        Start-Drive
        Step 'after killing the program' { [More]::CheckList($w, "$OutDir\manifest.sha256") }
        Step 'write again'               { [Stress]::Churn("$w\Later", 4, 500, 7) }
    }
}

[More]::ErrorReport() | Tee-Object $log -Append | Out-Host
[Stress]::ErrorReport() | Tee-Object $log -Append | Out-Host
if ($Scenario -in 'races', 'main') { "manifest: $([Stress]::Manifest($w, "$OutDir\manifest.sha256")) files" | Tee-Object $log -Append | Out-Host }
elseif ($Scenario -ne 'crash') { "manifest: $([More]::WriteManifest($w, "$OutDir\manifest.sha256")) files" | Tee-Object $log -Append | Out-Host }

"memory of the program: $([math]::Round((Get-Process -Id $proc.Id).PrivateMemorySize64 / 1MB)) MB, processor time $([math]::Round($proc.TotalProcessorTime.TotalSeconds)) s" | Tee-Object $log -Append | Out-Host
Stop-Drive
Dismount-DiskImage $Image | Out-Null
'detached cleanly' | Tee-Object $log -Append | Out-Host
if ($Scenario -eq 'crash') { foreach ($i in 1..3) { Copy-Item $log "$OutDir\cut$i" } }
Write-Annotation notice "$Scenario" (Get-Content $log)
Write-Annotation notice "$Scenario program output" @(Get-Content "$out*" | Where-Object { $_.Trim() } | Select-Object -Last 45)
