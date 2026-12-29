# Starts and stops linuxbtrfs.exe over and over on a CI machine, several at once, and says where it crashes if it does.
param([Parameter(Mandatory)][string]$Program, [Parameter(Mandatory)][string]$OutDir, [int]$Seconds = 150, [int]$Workers = 6)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'This script only runs on GitHub Actions.' }
. "$PSScriptRoot\annotate.ps1"
$env:PATH += ";${env:ProgramFiles(x86)}\WinFsp\bin"
New-Item $OutDir -ItemType Directory -Force | Out-Null

$all = 1..$Workers | ForEach-Object -ThrottleLimit $Workers -Parallel {
    $id = $_; $dir = $using:OutDir
    $image = "$dir\$id.img"
    Copy-Item "$using:Program\small.img" $image
    $until = (Get-Date).AddSeconds($using:Seconds)
    for ($n = 1; (Get-Date) -lt $until; $n++) {
        $log = "$dir\$id-$n"
        $t = [Diagnostics.Stopwatch]::StartNew()
        # half of them with little memory, as the time to give it back differs
        $p = Start-Process "$using:Program\linuxbtrfs.exe" -ArgumentList '--test', "--mem=$(if ($n % 2) { 512 } else { 128 })", $image `
            -PassThru -NoNewWindow -RedirectStandardOutput "$log.txt" -RedirectStandardError "$log.err"
        $null = $p.Handle
        if ($p.WaitForExit(40000)) { $p.WaitForExit(); $code = $p.ExitCode } else { $p.Kill(); $code = 'hung' }
        $clean = [bool](Select-String -Path "$log.txt" -SimpleMatch 'unmounted cleanly' -Quiet)
        [pscustomobject]@{ Log = $log; Code = $code; Clean = $clean; Ms = $t.ElapsedMilliseconds }
        if ($code -eq 0 -and $clean) { Remove-Item "$log.*" }
    }
}
$bad = @($all | Where-Object { $_.Code -ne 0 -or -not $_.Clean })
$ms = $all | Measure-Object Ms -Average -Maximum
$summary = "runs=$(@($all).Count) failed=$($bad.Count) ms_each=$([math]::Round($ms.Average)) slowest=$($ms.Maximum)"
$codes = $bad | Group-Object Code | ForEach-Object { "$($_.Count) times $(if ($_.Name -match '^-') { '0x{0:X8}' -f [int]$_.Name } else { $_.Name })" }
Write-Annotation $(if ($bad) { 'error' } else { 'notice' }) 'restarts' (@($summary) + @($codes))

# the offsets in a crash report, as function names
$symbols = "$Program\linuxbtrfs-symbols.exe"
$bytes = [byte[]]::new(4096)
$f = [IO.File]::OpenRead($symbols); $null = $f.Read($bytes, 0, 4096); $f.Dispose()
$base = [BitConverter]::ToInt64($bytes, [BitConverter]::ToInt32($bytes, 0x3c) + 24 + 24)
$tool = 'C:\mingw64\bin\addr2line.exe', 'C:\msys64\usr\bin\addr2line.exe', 'C:\Strawberry\c\bin\addr2line.exe' | Where-Object { Test-Path $_ } | Select-Object -First 1
foreach ($b in $bad | Select-Object -First 5) {
    $text = @(Get-Content "$($b.Log).txt" -Tail 4) + @(Get-Content "$($b.Log).err")
    $offsets = @([regex]::Matches(($text -match '^crash' -join ' '), '\+([0-9a-f]+)') | ForEach-Object { '0x{0:x}' -f ($base + [Convert]::ToInt64($_.Groups[1].Value, 16)) })
    $names = if ($tool -and $offsets) { & $tool -f -s -e $symbols @offsets } else { "no names: tool '$tool', $($offsets.Count) offsets" }
    $pairs = for ($i = 0; $i -lt $names.Count - 1; $i += 2) { "$($names[$i]) $($names[$i + 1])" }
    if (-not $pairs) { $pairs = $names }
    Write-Annotation warning "crash $(Split-Path $b.Log -Leaf) code $($b.Code)" (@($text | Where-Object { $_ -notmatch '^crash stack' }) + '--- the crash, then what its stack holds' + @($pairs | Where-Object { $_ -notmatch '^\?\?' }))
}
if ($bad) { exit 1 }
