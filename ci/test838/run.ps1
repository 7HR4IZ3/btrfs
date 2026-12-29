# Loads the freshly built driver on a throwaway CI machine and hammers a test image with it.
# NEVER run this on a real PC: it replaces the installed driver and trusts a throwaway certificate.
param([Parameter(Mandatory)][string]$Image, [Parameter(Mandatory)][string]$OutDir, [string]$Variant = 'patched', [switch]$HangProbe, [switch]$MemoryProbe, [switch]$DefenderProbe, [string]$Scenario)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'This script only runs on GitHub Actions.' }
. "$PSScriptRoot\annotate.ps1"
trap {
    $done = if (Test-Path "$OutDir\windows.txt") { Get-Content "$OutDir\windows.txt" } else { 'no workload output yet' }
    Write-Annotation error 'Windows run failed' (@("$_", $_.InvocationInfo.PositionMessage, '---') + $done)
    break
}

New-Item $OutDir -ItemType Directory -Force | Out-Null
$svc = 'HKLM:\SYSTEM\CurrentControlSet\Services\btrfs'
$installed = "$env:SystemRoot\System32\drivers\btrfs.sys"

# --- make a driver package from our build. The official installer is no use here, as it starts its own btrfs.sys.
function Invoke-Tool([string]$Exe) {
    $out = & $Exe @args 2>&1 | Out-String
    Write-Host $out
    if ($LASTEXITCODE -ne 0) { throw "$(Split-Path $Exe -Leaf) failed ($LASTEXITCODE): $out" }
}
function Find-KitTool([string]$Name) {
    $t = Get-Item "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\$Name" | Sort-Object { [version]$_.Directory.Parent.Name } | Select-Object -Last 1
    if (-not $t) { throw "$Name not found" }
    $t.FullName
}

$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Throwaway CI test signing' -CertStoreLocation Cert:\LocalMachine\My
foreach ($s in 'Root', 'TrustedPublisher') {
    $store = [Security.Cryptography.X509Certificates.X509Store]::new($s, 'LocalMachine')
    $store.Open('ReadWrite'); $store.Add($cert); $store.Close()
}

$pkg = "$env:RUNNER_TEMP\pkg"
New-Item "$pkg\amd64" -ItemType Directory -Force | Out-Null
Copy-Item build\btrfs.sys "$pkg\amd64\"
Copy-Item src\btrfs-vol.inf $pkg
$signtool = Find-KitTool signtool.exe
Invoke-Tool $signtool sign /sm /s My /sha1 $cert.Thumbprint /fd SHA256 "$pkg\amd64\btrfs.sys"

# src/btrfs.cdf, cut down to the files we have
$keep = Get-Content src\btrfs.cdf | Where-Object { $_ -notmatch '^<HASH>' -or $_ -match '^<HASH>(btrfs-vol\.inf|amd64_btrfs\.sys)' }
$keep | Set-Content "$pkg\btrfs.cdf" -Encoding ascii
Push-Location $pkg
Invoke-Tool (Find-KitTool makecat.exe) -v btrfs.cdf
Invoke-Tool $signtool sign /sm /s My /sha1 $cert.Thumbprint /fd SHA256 btrfs.cat
Pop-Location
Invoke-Tool pnputil.exe /add-driver "$pkg\btrfs-vol.inf"

# --- the service, with the same settings as the official installer
Copy-Item "$pkg\amd64\btrfs.sys" $installed
Invoke-Tool sc.exe create btrfs type= kernel start= system error= normal group= 'File System' binPath= '\SystemRoot\System32\drivers\btrfs.sys'
New-ItemProperty $svc -Name FlushInterval -PropertyType DWord -Value 5 -Force | Out-Null   # more commits, more chances to go wrong
Invoke-Tool sc.exe start btrfs
if ((Get-FileHash $installed).Hash -ne (Get-FileHash "$pkg\amd64\btrfs.sys").Hash) { throw 'the installed driver is not the one we built' }

# --- attach the image
$Image = (Resolve-Path $Image).Path
function Mount-Image {
    Mount-DiskImage $Image | Out-Null
    $vol = $null
    foreach ($i in 1..60) {
        $vol = Get-CimInstance Win32_Volume | Where-Object FileSystem -eq 'Btrfs' | Select-Object -First 1
        if ($vol) { break }
        Start-Sleep 1
    }
    if (-not $vol) {
        $d = @(Get-Disk | Format-Table Number, FriendlyName, PartitionStyle, OperationalStatus, IsOffline, IsReadOnly -AutoSize | Out-String)
        $d += Get-CimInstance Win32_Volume | Format-Table DeviceID, DriveLetter, FileSystem -AutoSize | Out-String -Width 200
        $d += Get-PnpDevice | Where-Object InstanceId -match 'btrfs' | Format-Table Status, Problem, InstanceId -AutoSize | Out-String -Width 200
        $d += sc.exe query btrfs
        Write-Annotation warning 'Disk state' $d
        $s = Get-Content "$env:SystemRoot\INF\setupapi.dev.log" -ErrorAction Ignore | Select-String -Pattern 'btrfs|^!' | Select-Object -Last 40 | ForEach-Object Line
        Write-Annotation warning 'Device install log' $s
        throw 'the btrfs volume never appeared'
    }
    if (-not $vol.DriveLetter) {
        mountvol.exe R: $vol.DeviceID
        if ($LASTEXITCODE -ne 0) { throw 'could not give the volume a drive letter' }
        return 'R:'
    }
    $vol.DriveLetter
}
# Mounts the volume again with other settings. The script block runs while it is not mounted.
function Mount-Again([hashtable]$Settings, [scriptblock]$Between) {
    $keys = @(Get-ChildItem $svc | Where-Object PSChildName -match '^\{?[0-9a-f-]{36}\}?$')
    if (-not $keys) { throw 'no registry key for the volume' }
    foreach ($k in $keys) { foreach ($s in $Settings.Keys) { New-ItemProperty $k.PSPath -Name $s -PropertyType DWord -Value $Settings[$s] -Force | Out-Null } }
    fsutil.exe volume dismount $drive | Out-Host
    Dismount-DiskImage $Image | Out-Null
    if ($drive -eq 'R:') { mountvol.exe R: /D | Out-Host }
    Start-Sleep 5
    if ($Between) { & $Between | Out-Null }
    Mount-Image
}
function Mount-ReadOnly([scriptblock]$Between) {
    $new = Mount-Again @{ Readonly = 1 } $Between
    $writable = try { [IO.File]::WriteAllText("$new\x", 'x'); $true } catch { $false }
    if ($writable) { throw 'the volume is not read-only' }
    $new
}
$drive = Mount-Image
Write-Host "btrfs volume at $drive"

# --- only see whether mixing cached and uncached writes locks the driver up. If it does, nothing can stop
# the process, so leave it behind.
if ($HangProbe) {
    $out = "$OutDir\probe.txt"
    $code = "Add-Type -Path '$PSScriptRoot\Stress.cs'; [Stress]::RaceUncached('$drive\probe', 8, 4000) | Set-Content '$out'; [Stress]::ErrorReport() | Add-Content '$out'"
    $p = Start-Process pwsh -ArgumentList '-NoProfile', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))) -PassThru
    $r = if ($p.WaitForExit(180000)) { @("finished, exit code $($p.ExitCode)") + @(Get-Content $out -ErrorAction Ignore) } else { 'STUCK: still running after 3 minutes' }
    Write-Annotation notice "Cached and uncached writes ($Variant)" $r
    exit 0
}

if ($MemoryProbe) { . "$PSScriptRoot\memory.ps1"; exit 0 }
if ($DefenderProbe) { . "$PSScriptRoot\defender.ps1"; exit 0 }
if ($Scenario) { . "$PSScriptRoot\more.ps1"; exit 0 }

# --- workload
Add-Type -Path "$PSScriptRoot\Stress.cs"
$log = "$OutDir\windows.txt"
function Step($Name, [scriptblock]$Body) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    $r = & $Body
    "{0,-28} {1,5:n0}s  {2}" -f $Name, $t.Elapsed.TotalSeconds, ($r -join ' ') | Tee-Object $log -Append | Out-Host
    Start-Sleep 7   # let a transaction commit between steps
}

$w = "$drive\windows"
New-Item $w -ItemType Directory | Out-Null
Step 'shared: change original'   { [Stress]::Shared("$drive\work", 0) }
Step 'churn 1'                   { [Stress]::Churn("$w\Churn", 4, 1500, 1) }
Step 'big files, all deleted'    { [Stress]::Big("$w\Big1", 8, 150, $false) }
Step 'race: create same name'    { [Stress]::RaceCreate("$w\Race", 8, 2000) }
Step 'race: open or create'      { [Stress]::RaceOpen("$w\RaceOpen", 8, 2000) }
Step 'race: replace same name'   { [Stress]::RaceReplace("$w\Replace", 8, 500) }
Step 'time: open, write, close'  { [Stress]::OpenWriteClose("$w\Timing", 3000) }
Step 'race: write, last close'   { [Stress]::RaceWrite("$w\RaceWrite", 4, 8, 5000, $false) }
Step 'race: write, kept open'    { [Stress]::RaceWrite("$w\RaceWrite2", 4, 8, 5000, $true) }
Step 'race: append'              { [Stress]::RaceAppend("$w\RaceAppend", 8, 5000) }
Step 'race: preallocate'         { [Stress]::RacePrealloc("$w\RacePrealloc", 8, 500) }
Step 'preallocate and delete'    { [Stress]::PreallocDelete("$w\Prealloc", 450) }
Step 'preallocated by Linux'     { [Stress]::LinuxPrealloc("$drive\prealloc") }
Step 'shared: empty snapshot'    { [Stress]::Shared("$drive\snap", 1) }
Step 'shared: empty original'    { [Stress]::Shared("$drive\work", 1) }
Step 'big files, one kept'       { [Stress]::Big("$w\Big2", 8, 150, $true) }
Step 'churn 2'                   { [Stress]::Churn("$w\Churn2", 4, 1500, 100) }
# The original driver returns from the first race with a lock still held, so it would only hang. The second
# can make it hang too, which the workflow's hang-probe job checks.
if ($Variant -ne 'original') {
    Step 'race: create stream'   { [Stress]::RaceStream("$w\RaceStream", 8, 1000) }
    Step 'race: cached, uncached' { [Stress]::RaceUncached("$w\RaceUncached", 8, 4000) }
}

[Stress]::ErrorReport() | Tee-Object $log -Append | Out-Host
$n = [Stress]::Manifest($w, "$OutDir\manifest.sha256")
"manifest: $n files" | Tee-Object $log -Append | Out-Host

# --- detach cleanly, so that any damage is the driver's doing and not ours
Start-Sleep 20
fsutil.exe volume dismount $drive
if ($LASTEXITCODE -ne 0) { throw 'dismount failed' }
Dismount-DiskImage $Image | Out-Null
'detached cleanly' | Tee-Object $log -Append | Out-Host
Write-Annotation notice 'Windows run' (Get-Content $log)
