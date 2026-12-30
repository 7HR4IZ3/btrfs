# Starts and stops linuxbtrfs.exe over and over on a CI machine, several at once, and says where it crashes if it does.
param([Parameter(Mandatory)][string]$Program, [Parameter(Mandatory)][string]$OutDir, [int]$Seconds = 90, [int]$Workers = 6)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'This script only runs on GitHub Actions.' }
. "$PSScriptRoot\annotate.ps1"
. "$PSScriptRoot\crash.ps1"
trap { Write-Annotation error 'restarts failed' @("$_", $_.InvocationInfo.PositionMessage); break }
$env:PATH += ";${env:ProgramFiles(x86)}\WinFsp\bin"
New-Item $OutDir -ItemType Directory -Force | Out-Null

$ErrorActionPreference = 'Continue'   # what goes wrong in there is counted, and must not end it
$all = 1..$Workers | ForEach-Object -ThrottleLimit $Workers -Parallel {
    $id = $_; $dir = $using:OutDir
    $image = "$dir\$id.img"
    Copy-Item "$using:Program\small.img" $image
    $until = (Get-Date).AddSeconds($using:Seconds)
    for ($n = 1; (Get-Date) -lt $until; $n++) {
        $log = "$dir\$id-$n"
        $t = [Diagnostics.Stopwatch]::StartNew()
        $exe = if ($n % 4 -lt 2 -and (Test-Path "$using:Program\old.exe")) { 'old' } else { 'linuxbtrfs' }
        # half of them with little memory, as the time to give it back differs
        $p = Start-Process "$using:Program\$exe.exe" -ArgumentList '--test', "--mem=$(if ($n % 2) { 512 } else { 128 })", $image `
            -PassThru -NoNewWindow -RedirectStandardOutput "$log.txt" -RedirectStandardError "$log.err"
        $null = $p.Handle
        if ($p.WaitForExit(40000)) { $p.WaitForExit(); $code = $p.ExitCode } else { $p.Kill(); $code = 'hung' }
        $clean = [bool](Select-String -Path "$log.txt" -SimpleMatch 'unmounted cleanly' -Quiet)
        [pscustomobject]@{ Log = $log; Code = $code; Clean = $clean; Ms = $t.ElapsedMilliseconds; Kind = "$exe, $(if ($n % 2) { 512 } else { 128 }) MB"
            Text = @(Get-Content "$log.txt" | Where-Object { $_ -match ' after \d+ ms, |reboot: ' }) }
        if ($code -eq 0 -and $clean) { Remove-Item "$log.*" -ErrorAction Ignore }
    }
}
$ErrorActionPreference = 'Stop'
$bad = @($all | Where-Object { $_.Code -ne 0 -or -not $_.Clean })
$ms = $all | Measure-Object Ms -Average -Maximum
$summary = "runs=$(@($all).Count) failed=$($bad.Count) ms_each=$([math]::Round($ms.Average)) slowest=$($ms.Maximum)"
$codes = $bad | Group-Object Code | ForEach-Object { "$($_.Count) times $(if ($_.Name -match '^-') { '0x{0:X8}' -f [int]$_.Name } else { $_.Name })" }
$kinds = $all | Group-Object Kind | Sort-Object Name | ForEach-Object {
    $s = @($_.Group.Ms | Sort-Object)
    "$($_.Name): runs=$($s.Count) middle=$($s[[int][math]::Floor($s.Count / 2)]) ms, 90%=$($s[[int][math]::Floor($s.Count * 0.9)]) ms, slowest=$($s[-1]) ms, over 5 s=$(@($s | Where-Object { $_ -gt 5000 }).Count)"
}
Write-Annotation $(if ($bad) { 'error' } else { 'notice' }) 'restarts' (@($summary) + @($codes) + @($kinds))
$new = @($all | Where-Object Kind -like 'linuxbtrfs*' | Sort-Object Ms)
Write-Annotation notice 'restarts, middle and slowest' @(foreach ($r in @($new[[int][math]::Floor($new.Count / 2)]) + @($new | Select-Object -Last 3)) { "--- $($r.Kind): $($r.Ms) ms"; $r.Text })

foreach ($b in $bad | Select-Object -First 3) {
    $text = @(Get-Content "$($b.Log).txt" -Tail 4) + @(Get-Content "$($b.Log).err")
    $names = Get-CrashNames "$Program\linuxbtrfs-symbols.exe" $text
    Write-Annotation warning "crash $(Split-Path $b.Log -Leaf) code $($b.Code)" (@($text | Where-Object { $_ -notmatch '^crash stack' }) + '--- the crash, then what its stack holds' + @($names))
}
if ($bad) { exit 1 }
