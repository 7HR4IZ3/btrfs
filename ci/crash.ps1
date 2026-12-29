# Turns the offsets in the program's crash reports into function names. The first is where it crashed, and the rest is
# whatever its stack held, so not all of those were being called.
function Get-CrashNames([string]$Symbols, [string[]]$Text) {
    $offsets = @([regex]::Matches((@($Text) -match '^crash' -join ' '), '\+([0-9a-f]+)') | ForEach-Object { [Convert]::ToInt64($_.Groups[1].Value, 16) })
    if (-not $offsets) { return 'no crash report' }
    $tool = 'C:\mingw64\bin\addr2line.exe', 'C:\msys64\usr\bin\addr2line.exe', 'C:\Strawberry\c\bin\addr2line.exe' | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $tool) { return 'no addr2line here' }
    $bytes = [byte[]]::new(4096)
    $f = [IO.File]::OpenRead($Symbols); $null = $f.Read($bytes, 0, 4096); $f.Dispose()
    $base = [BitConverter]::ToInt64($bytes, [BitConverter]::ToInt32($bytes, 0x3c) + 24 + 24)
    $names = @(& $tool -f -s -e $Symbols @($offsets | ForEach-Object { '0x{0:x}' -f ($base + $_) }))
    for ($i = 0; $i -lt $offsets.Count; $i++) { '+{0:x} {1} {2}' -f $offsets[$i], $names[2 * $i], $names[2 * $i + 1] }
}
