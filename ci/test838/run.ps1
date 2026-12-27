# Loads the freshly built driver on a throwaway CI machine and hammers a test image with it.
# NEVER run this on a real PC: it replaces the installed driver and trusts a throwaway certificate.
param([Parameter(Mandatory)][string]$Image, [Parameter(Mandatory)][string]$OutDir)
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

# --- install the official package (for its INFs), then swap in our own btrfs.sys before it is started
$pkg = "$env:RUNNER_TEMP\pkg"
Invoke-WebRequest 'https://github.com/maharmstone/btrfs/releases/download/v1.10/btrfs-1.10.zip' -OutFile "$pkg.zip"
if ((Get-FileHash "$pkg.zip").Hash -ne '82303494B4FD4C23AD7C6FD69A886CB1A317A0293EE6E283B7C009117133B0C3') { throw 'release zip hash mismatch' }
Expand-Archive "$pkg.zip" $pkg -Force

function Add-TrustedCert($Cert, [string[]]$Stores) {
    foreach ($s in $Stores) {
        $store = [Security.Cryptography.X509Certificates.X509Store]::new($s, 'LocalMachine')
        $store.Open('ReadWrite'); $store.Add($Cert); $store.Close()
    }
}
Add-TrustedCert (Get-AuthenticodeSignature "$pkg\amd64\btrfs.sys").SignerCertificate @('TrustedPublisher')

$p = Start-Process rundll32.exe -PassThru -ArgumentList "setupapi.dll,InstallHinfSection DefaultInstall 128 $pkg\btrfs.inf"
if (-not $p.WaitForExit(120000)) { Write-Host '::warning::driver installer still running after 120s'; $p.Kill() }

if (-not (Get-ItemProperty $svc -ErrorAction Ignore).ImagePath) {
    Write-Host '::warning::INF install did not register the service; creating it directly'
    sc.exe create btrfs type= filesys start= demand binPath= "$installed"
    if ($LASTEXITCODE -ne 0) { throw 'could not create the service' }
}

$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Throwaway CI test signing' -CertStoreLocation Cert:\LocalMachine\My
Add-TrustedCert $cert @('Root', 'TrustedPublisher')
$sig = Set-AuthenticodeSignature build\btrfs.sys -Certificate $cert -HashAlgorithm SHA256
if ($sig.Status -ne 'Valid') { throw "signing: $($sig.StatusMessage)" }

Copy-Item build\btrfs.sys $installed -Force
New-ItemProperty $svc -Name FlushInterval -PropertyType DWord -Value 5 -Force | Out-Null   # more commits, more chances to go wrong
sc.exe start btrfs
if ($LASTEXITCODE -ne 0) { bcdedit.exe /enum '{current}'; throw "driver did not start ($LASTEXITCODE)" }
if ((Get-FileHash $installed).Hash -ne (Get-FileHash build\btrfs.sys).Hash) { throw 'the loaded driver is not the one we built' }

# --- attach the image
$Image = (Resolve-Path $Image).Path
Mount-DiskImage $Image | Out-Null
$vol = $null
foreach ($i in 1..60) {
    $vol = Get-CimInstance Win32_Volume | Where-Object FileSystem -eq 'Btrfs' | Select-Object -First 1
    if ($vol) { break }
    Start-Sleep 1
}
if (-not $vol) {
    Get-Disk | Format-Table; Get-CimInstance Win32_Volume | Format-Table DeviceID, DriveLetter, FileSystem
    throw 'the btrfs volume never appeared'
}
if (-not $vol.DriveLetter) {
    mountvol.exe R: $vol.DeviceID
    if ($LASTEXITCODE -ne 0) { throw 'could not give the volume a drive letter' }
    $drive = 'R:'
} else { $drive = $vol.DriveLetter }
Write-Host "btrfs volume at $drive"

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
Step 'race: replace same name'   { [Stress]::RaceReplace("$w\Replace", 8, 500) }
Step 'shared: empty snapshot'    { [Stress]::Shared("$drive\snap", 1) }
Step 'shared: empty original'    { [Stress]::Shared("$drive\work", 1) }
Step 'big files, one kept'       { [Stress]::Big("$w\Big2", 8, 150, $true) }
Step 'churn 2'                   { [Stress]::Churn("$w\Churn2", 4, 1500, 100) }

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
