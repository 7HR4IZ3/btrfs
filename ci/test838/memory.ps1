# Sees how much kernel memory is left behind after closing files, with NTFS to compare against.
# Run by run.ps1 -MemoryProbe, and uses its variables and functions.
Add-Type -Path "$PSScriptRoot\Stress.cs"
$log = "$OutDir\memory.txt"
$count = 20000
$tags = 'MHBt File CcSc MmCa'

function Measure-Visits([string]$Name, [string]$Dir) {
    foreach ($how in 'list', 'read', 'overlap') {
        "$Name, $how" | Add-Content $log
        "  before    $([Stress]::PoolTags($tags))" | Add-Content $log
        $n = [Stress]::Visit($Dir, $how)
        "  $n files $([Stress]::PoolTags($tags))" | Add-Content $log
        Start-Sleep 45   # several flush intervals, as that's when the driver frees what isn't in use
        "  45s later $([Stress]::PoolTags($tags))" | Add-Content $log
    }
}

"Defender real-time protection: $((Get-MpComputerStatus -ErrorAction Ignore).RealTimeProtectionEnabled)" | Set-Content $log

$ntfs = "$env:SystemDrive\memory-probe"
[Stress]::MakeFiles($ntfs, $count) | Out-Null
Measure-Visits 'NTFS' $ntfs

[Stress]::MakeFiles("$drive\memory", $count) | Out-Null
Start-Sleep 45
Measure-Visits 'btrfs read-write' "$drive\memory"

# again on a fresh read-only mount
$keys = @(Get-ChildItem $svc | Where-Object PSChildName -match '^\{?[0-9a-f-]{36}\}?$')
if (-not $keys) { throw 'no registry key for the volume' }
$keys | ForEach-Object { New-ItemProperty $_.PSPath -Name Readonly -PropertyType DWord -Value 1 -Force | Out-Null }
fsutil.exe volume dismount $drive | Out-Host
Dismount-DiskImage $Image | Out-Null
if ($drive -eq 'R:') { mountvol.exe R: /D | Out-Host }
Start-Sleep 5
"unmounted   $([Stress]::PoolTags($tags))" | Add-Content $log

$drive = Mount-Image
$writable = try { [IO.File]::WriteAllText("$drive\x", 'x'); $true } catch { $false }
if ($writable) { throw 'the volume is not read-only' }
Measure-Visits 'btrfs read-only' "$drive\memory"

Write-Annotation notice "Kernel memory left behind ($Variant)" (Get-Content $log)
