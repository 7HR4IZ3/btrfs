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
Add-Type -Path "$PSScriptRoot\Stress.cs", "$PSScriptRoot\More.cs", "$PSScriptRoot\Extra.cs"
$env:PATH += ";${env:ProgramFiles(x86)}\WinFsp\bin"
$Image = (Resolve-Path $Image).Path
$Exe = (Resolve-Path $Exe).Path
$drive = 'R:'
$opts = if ($Scenario -eq 'zstd') { 'compress-force=zstd,commit=2' } else { 'commit=2' }   # commit often, as that's where things can go wrong

# how often to compare what it remembers about folders with what Linux says. Those that are timed shouldn't do that much.
$check = if ($Scenario -in 'copy', 'git', 'large') { 256 } else { 8 }

Mount-DiskImage $Image | Out-Null
$number = (Get-DiskImage $Image | Get-Disk).Number
$part = "\\.\Harddisk${number}Partition1"
Get-Partition -DiskNumber $number | Format-Table PartitionNumber, DriveLetter, Type, Size | Out-Host

$script:runs = 0
function Start-Drive {
    $script:runs++
    $a = @('--mem=1024', "--opts=$opts") + $(if ($Scenario -eq 'record') { "--record=$OutDir\record.bin" } elseif ($Scenario -in 'mapped', 'git') { '--files=500' }) + @("--check=$check", $part, $drive)
    $script:proc = Start-Process $Exe -ArgumentList $a -PassThru -NoNewWindow `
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
function Run($Program) {
    $o = & $Program @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "$Program $args ended with $LASTEXITCODE`: $($o | Select-Object -Last 5)" }
    $o
}
function Copy-Tree($From, $To) {
    $o = robocopy $From $To /E /MT:8 /R:0 /NFL /NDL /NJH /NP
    if ($LASTEXITCODE -ge 8) { throw "robocopy ended with $LASTEXITCODE`: $($o | Where-Object { $_ } | Select-Object -Last 12)" }
}
function Assert($What, $Ok) { if (-not $Ok) { throw "wrong: $What" } }

# --- does it work at all?
if ($Scenario -ne 'record') {   # that one has to record everything that is ever written
    $p = Start-Process $Exe -ArgumentList '--test', $part -PassThru -NoNewWindow -Wait -RedirectStandardOutput "${out}0" -RedirectStandardError "${out}0.err"
    if ($p.ExitCode -ne 0) { throw "mounting and unmounting ended with exit code $($p.ExitCode)" }
}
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
    # names it remembers must follow what happens to the folder
    New-Item "$w\Names\Sub" -ItemType Directory | Out-Null
    Assert 'missing'           (-not [IO.File]::Exists("$w\Names\ONE.TXT"))
    [IO.File]::WriteAllText("$w\Names\One.txt", '1')
    Assert 'new file'          ([IO.File]::ReadAllText("$w\Names\ONE.TXT") -ceq '1')
    [IO.File]::Move("$w\Names\One.txt", "$w\Names\Sub\Two.txt")
    Assert 'moved away'        (-not [IO.File]::Exists("$w\Names\ONE.TXT"))
    Assert 'moved here'        ([IO.File]::ReadAllText("$w\NAMES\SUB\TWO.TXT") -ceq '1')
    [IO.Directory]::Move("$w\Names\Sub", "$w\Names\Other")
    Assert 'folder renamed'    ([IO.File]::ReadAllText("$w\NAMES\OTHER\TWO.TXT") -ceq '1' -and -not [IO.Directory]::Exists("$w\Names\SUB"))
    [IO.File]::Delete("$w\Names\Other\TWO.txt")
    Assert 'deleted'           (-not [IO.File]::Exists("$w\Names\Other\TWO.TXT"))
    [IO.Directory]::Delete("$w\Names\Other")
    New-Item "$w\Names\Other" -ItemType Directory | Out-Null
    [IO.File]::WriteAllText("$w\Names\Other\three.txt", '3')
    Assert 'folder made again' ([IO.File]::ReadAllText("$w\Names\OTHER\THREE.TXT") -ceq '3' -and @(Get-ChildItem "$w\Names" -Recurse).Count -eq 2)
    # and so must what it remembers about the folder itself. WinFsp may give an older answer for a second.
    function Changed($Folder, [scriptblock]$Do) {
        $before = [IO.Directory]::GetLastWriteTimeUtc($Folder)
        Start-Sleep -Milliseconds 50
        & $Do
        foreach ($i in 1..30) { if ([IO.Directory]::GetLastWriteTimeUtc($Folder) -gt $before) { return $true }; Start-Sleep -Milliseconds 100 }
        $false
    }
    Assert 'folder time: new file' (Changed "$w\Names" { [IO.File]::WriteAllText("$w\Names\four.txt", '4') })
    Assert 'folder time: moved'    (Changed "$w\NAMES\other" { [IO.File]::Move("$w\Names\four.txt", "$w\Names\Other\four.txt") })
    Assert 'folder time: deleted'  (Changed "$w\Names\Other" { [IO.File]::Delete("$w\NAMES\OTHER\FOUR.TXT") })
    [IO.Directory]::SetLastWriteTimeUtc("$w\Names\Other", [datetime]'2021-02-03T04:05:06Z')
    Start-Sleep 2
    Assert 'folder time: set'      ([IO.Directory]::GetLastWriteTimeUtc("$w\names\other") -eq ([datetime]'2021-02-03T04:05:06Z').ToUniversalTime())
    [IO.Directory]::Move("$w\Names", "$w\Moved")
    New-Item "$w\Names\Other" -ItemType Directory | Out-Null
    Assert 'a new folder there'    ([IO.File]::Exists("$w\MOVED\OTHER\THREE.TXT") -and -not [IO.File]::Exists("$w\Names\Other\three.txt"))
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
    'record' {
        Step 'journal' { [More]::Journal("$w\Journal", 4, 60, "$OutDir\record.bin", "$OutDir\journal.txt") }
    }
    'large' {
        Step 'one large folder' { [More]::LargeFolder("$w\Large", 20000, 240) }
    }
    'mapped' {
        Step 'mapped into memory' { $r = [More]::Mapped("$w\Mapped", 8000, 4); Assert "nothing is wrong: $r" ($r -match ' wrong=0$'); $r }
        Step 'many open at once'  { $r = [More]::ManyOpen("$w\Open", 3000, 4, 5000); Assert "nothing is wrong: $r" ($r -match ' wrong=0$'); $r }
        Step 'edit as well'       { [More]::Edit("$w\Edit", @(), 4, 300, 1, $false) }
        Step 'map more'           { $r = [More]::Mapped("$w\Mapped2", 4000, 4); Assert "nothing is wrong: $r" ($r -match ' wrong=0$'); $r }
    }
    'copy' {
        $git = 'C:\Program Files\Git'
        Step 'robocopy to NTFS' { Copy-Tree $git 'C:\compare'; '(to compare with)' }
        Step 'robocopy'         { Copy-Tree $git "$w\Git"; [More]::CompareTree($git, "$w\Git") }
        Step 'copy on the disk' { Copy-Tree "$w\Git" "$w\Git2"; [More]::CompareTree("$w\Git", "$w\Git2") }
        Step 'delete the copy'  { Run cmd /c rd /s /q "$w\Git"; Assert 'gone' (-not (Test-Path "$w\Git")); [More]::Forget("$w\Git\") }
        Step '7-Zip' {
            Run 7z a -mx1 "$w\git.7z" "$w\Git2" | Out-Null
            Run 7z x "-o$w\Unpacked" "$w\git.7z" | Out-Null
            [More]::CompareTree("$w\Git2", "$w\Unpacked\Git2")
        }
    }
    'git' {
        Run git config --global safe.directory '*'
        Run git config --global core.autocrlf false
        Run git config --global user.name test
        Run git config --global user.email test@example.invalid
        Step 'git: commit' {
            Copy-Tree 'C:\Program Files\Git\usr\share' "$w\Repo"
            Run git -C "$w\Repo" init -q
            Run git -C "$w\Repo" add -A
            Run git -C "$w\Repo" commit -qm first
            Run git -C "$w\Repo" fsck --full
            "files=$(@(Run git -C "$w\Repo" ls-files).Count) changed=$(@(Run git -C "$w\Repo" status --porcelain).Count)"
        }
        Step 'git: clone and pack' {
            Run git clone -q --no-local "$w\Repo" "$w\Clone"
            Run git -C "$w\Clone" gc -q
            Run git -C "$w\Clone" fsck --full
            "files=$(@(Run git -C "$w\Clone" ls-files).Count) changed=$(@(Run git -C "$w\Clone" status --porcelain).Count)"
        }
        Step 'compare' {   # the clone went through git's own packing, and both must hold what was copied
            "repo: $([More]::CompareTree('C:\Program Files\Git\usr\share', "$w\Repo"))"
            "clone: $([More]::CompareTree('C:\Program Files\Git\usr\share', "$w\Clone"))"
        }
    }
    'pause' {
        Step 'files made before' { [More]::Edit("$w\Before", @(), 4, 300, 1, $true) }
        [More]::StartChurn("$w\During")
        Start-Sleep 5
        Step 'frozen for 45 s'   { [More]::Freeze($proc.Id, 45); Start-Sleep 10; [More]::StopChurn() }
        Step 'files made after'  { [More]::Edit("$w\After", @(), 4, 300, 2, $true) }
        Step 'clock moved' {
            $late = foreach ($h in 1, -1) {
                Set-Date (Get-Date).AddHours($h) | Out-Null
                Start-Sleep 8
                [IO.File]::WriteAllText("$w\clock$h.txt", 'x')
                [math]::Round(([datetime]::UtcNow - [IO.File]::GetLastWriteTimeUtc("$w\clock$h.txt")).TotalSeconds, 1)
            }
            foreach ($l in $late) { Assert "the time of a new file, which is $l s off" ([math]::Abs($l) -lt 2) }
            "seconds off: $late"
        }
        # As a service, which is how Windows can tell it that it's shutting down. The service doesn't have WinFsp in its path.
        Stop-Drive
        Copy-Item "${env:ProgramFiles(x86)}\WinFsp\bin\winfsp-x64.dll" (Split-Path $Exe)
        New-Service linuxbtrfs-test -StartupType Manual -BinaryPathName "`"$Exe`" --service --log=${out}-service --mem=1024 --opts=$opts $part $drive" | Out-Null
        foreach ($i in 1..3) {
            Start-Service linuxbtrfs-test
            foreach ($j in 1..60) { if (Test-Path "$drive\") { break }; Start-Sleep -Milliseconds 500 }
            $r = [More]::Edit("$w\Service$i", @(), 4, 150, 10 + $i, $false)
            Assert "everything can be written, but $r" ($r -match 'dropped=0 ')
            [More]::StartChurn("$w\Busy$i")
            Start-Sleep 4
            $t = [Diagnostics.Stopwatch]::StartNew()
            Stop-Service linuxbtrfs-test
            $s = Get-CimInstance Win32_Service -Filter "Name='linuxbtrfs-test'"
            "service $i`: $r; stopped while busy in $([math]::Round($t.Elapsed.TotalSeconds, 1)) s, state=$($s.State) exit=$($s.ExitCode)" | Tee-Object $log -Append | Out-Host
            [More]::StopChurn() | Out-Host
            Assert 'the service stops without errors' ($s.State -eq 'Stopped' -and $s.ExitCode -eq 0)
        }
        $ms = Get-ItemPropertyValue HKLM:\SYSTEM\CurrentControlSet\Services\linuxbtrfs-test PreshutdownTimeout
        "Windows gives it $ms ms at shutdown" | Tee-Object $log -Append | Out-Host
        Assert 'the time at shutdown' ($ms -eq 120000)
        Start-Drive
        [More]::WriteManifest($w, "$OutDir\manifest.sha256") | Out-Null
        Step 'after the service' { [More]::CheckList($w, "$OutDir\manifest.sha256") }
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
if ($Scenario -in 'mapped', 'git') {   # or this didn't test what it's for
    $m = Select-String -Path "$out*" -Pattern '(\d+) were put aside, and (\d+) opened again' | Select-Object -Last 1
    "files put aside: $($m.Line)" | Tee-Object $log -Append | Out-Host
    Assert 'too few files were put aside' ($m -and [int]$m.Matches[0].Groups[1].Value -gt 1000)
    if ($Scenario -eq 'mapped') { Assert 'too few files were opened again' ([int]$m.Matches[0].Groups[2].Value -gt 1000) }
}
# from every start, but the one that was killed on purpose had no chance to say it
$folders = @(Select-String -Path "$out*" -Pattern '^folders: (\d+) answers from memory, (\d+) checked, (\d+) wrong')
$folders.Line | Tee-Object $log -Append | Out-Host
Assert 'what it remembered about folders' ($folders -and -not ($folders | Where-Object { [int]$_.Matches[0].Groups[3].Value }))
Assert 'too little was checked' (($folders | ForEach-Object { [int]$_.Matches[0].Groups[2].Value } | Measure-Object -Sum).Sum -gt 20)
Dismount-DiskImage $Image | Out-Null
'detached cleanly' | Tee-Object $log -Append | Out-Host
if ($Scenario -eq 'crash') { foreach ($i in 1..3) { Copy-Item $log "$OutDir\cut$i" } }
Write-Annotation notice "$Scenario" (Get-Content $log)
Write-Annotation notice "$Scenario program output" @(Get-Content "$out*" | Where-Object { $_.Trim() } | Select-Object -Last 45)
