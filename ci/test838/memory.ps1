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
$drive = Mount-ReadOnly {
    "unmounted   $([Stress]::PoolTags($tags))" | Add-Content $log
}
Measure-Visits 'btrfs read-only' "$drive\memory"

Write-Annotation notice "Kernel memory left behind ($Variant)" (Get-Content $log)
