# Compressed files, a full disk, and power cuts. Run by run.ps1 -Scenario, and uses its variables and functions.
Add-Type -Path "$PSScriptRoot\Stress.cs", "$PSScriptRoot\More.cs"
$log = "$OutDir\windows.txt"
function Step($Name, [scriptblock]$Body) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    $r = & $Body
    "{0,-28} {1,5:n0}s  {2}" -f $Name, $t.Elapsed.TotalSeconds, ($r -join ' ') | Tee-Object $log -Append | Out-Host
    Start-Sleep 3
}

$settings = @{ FlushInterval = 2 }   # commit often, as that's where things can go wrong
if ($Scenario -eq 'zstd') { $settings += @{ Compress = 1; CompressType = 3 } }
$drive = Mount-Again $settings
$w = "$drive\windows"
New-Item $w -ItemType Directory | Out-Null

switch ($Scenario) {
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
        Step 'delete at once, refill' { [More]::Thin("$w\Fill", 3); [More]::Fill("$w\Fill", 3) }
        Step 'delete half'           { [More]::Thin("$w\Fill", 2) }
        Start-Sleep 10
        Step 'edit at the end'       { [More]::Edit("$w\End", @(), 4, 300, 4, $true) }
    }
    'crash' {
        # A shadow copy of C: holds the disk image as it was at one instant, just as if the power had gone.
        Step 'files made long before' { [More]::Edit("$w\Settled", @(), 4, 600, 1, $true) }
        Start-Sleep 20
        "manifest: $([More]::WriteManifest($w, "$OutDir\manifest.sha256")) files" | Tee-Object $log -Append | Out-Host
        [More]::StartChurn("$w\During")
        foreach ($i in 1..3) {
            Start-Sleep -Milliseconds (Get-Random -Minimum 6000 -Maximum 12000)
            $r = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = 'C:\'; Context = 'ClientAccessible' }
            if ($r.ReturnValue -ne 0) { throw "shadow copy failed with $($r.ReturnValue)" }
            $s = Get-CimInstance Win32_ShadowCopy | Where-Object ID -eq $r.ShadowID
            New-Item "$OutDir\cut$i" -ItemType Directory | Out-Null
            [IO.File]::Copy("$($s.DeviceObject)\$((Resolve-Path $Image).Path.Substring(3))", "$OutDir\cut$i\fs.vhdx")
            Copy-Item "$OutDir\manifest.sha256" "$OutDir\cut$i"
            "power cut $i at $(Get-Date -Format T)" | Tee-Object $log -Append | Out-Host
        }
        Step 'busy during the cuts' { [More]::StopChurn() }
    }
}

[More]::ErrorReport() | Tee-Object $log -Append | Out-Host
if ($Scenario -eq 'crash') { [Stress]::ErrorReport() | Tee-Object $log -Append | Out-Host }
else { "manifest: $([More]::WriteManifest($w, "$OutDir\manifest.sha256")) files" | Tee-Object $log -Append | Out-Host }

Start-Sleep 10
fsutil.exe volume dismount $drive
if ($LASTEXITCODE -ne 0) { throw 'dismount failed' }
Dismount-DiskImage $Image | Out-Null
'detached cleanly' | Tee-Object $log -Append | Out-Host
if ($Scenario -eq 'crash') { foreach ($i in 1..3) { Copy-Item $log "$OutDir\cut$i" } }
Write-Annotation notice "$Scenario ($Variant)" (Get-Content $log)
