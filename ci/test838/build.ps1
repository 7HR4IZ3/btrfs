# Builds btrfs.sys (required) and test.exe (optional) with the runner's own VS and WDK.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\annotate.ps1"

$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -property installationPath
$inc = "${env:ProgramFiles(x86)}\Windows Kits\10\Include"
$kits = Get-ChildItem $inc -Directory | ForEach-Object {
    "$($_.Name) km=$(Test-Path "$($_.FullName)\km\ntifs.h") um=$(Test-Path "$($_.FullName)\um\windows.h")"
}
$sdk = Get-ChildItem $inc -Directory |
    Where-Object { (Test-Path "$($_.FullName)\km\ntifs.h") -and (Test-Path "$($_.FullName)\um\windows.h") } |
    Sort-Object { [version]$_.Name } | Select-Object -Last 1 -ExpandProperty Name
$libs = "${env:ProgramFiles(x86)}\Windows Kits\10\Lib\$sdk\km\x64"
$info = @("Visual Studio: $vs", "Windows Kit chosen: $sdk", 'Installed:') + $kits
$info += 'ntoskrnl', 'hal', 'BufferOverflowK', 'BufferOverflowFastFailK', 'rtlver' | ForEach-Object { "$_.lib $(Test-Path "$libs\$_.lib")" }
Write-Annotation notice 'Build tools' $info
if (-not $sdk) { throw "no Windows Kit with kernel headers under $inc" }

# Changes needed for this WDK, made to the checkout only and identically for both drivers
$f = 'src\fileinfo.c'
$old = Get-Content $f -Raw
$new = $old -replace '#define FILE_RENAME_INFORMATION_EX FILE_RENAME_INFORMATION\r?\n#define FILE_LINK_INFORMATION_EX FILE_LINK_INFORMATION(?=\r?\n)', '#include "../ci/test838/wdk-compat.h"'
if ($new -ceq $old) { throw "$f has changed: could not apply the WDK workaround" }
[IO.File]::WriteAllText((Resolve-Path $f).Path, $new)
if (-not (Test-Path "$libs\BufferOverflowK.lib")) {
    $f = (Resolve-Path 'CMakeLists.txt').Path
    [IO.File]::WriteAllText($f, [IO.File]::ReadAllText($f).Replace('target_link_libraries(btrfs BufferOverflowK)', 'target_link_libraries(btrfs bufferoverflowfastfailk)'))
}

@"
@echo off
call "$vs\VC\Auxiliary\Build\vcvars64.bat" $sdk || exit /b 11
cmake -G Ninja -DCMAKE_C_COMPILER=cl -DCMAKE_CXX_COMPILER=cl -DCMAKE_BUILD_TYPE=RelWithDebInfo -S . -B build || exit /b 12
cmake --build build --target btrfs -- -k 0 || exit /b 13
"@ | Set-Content "$env:RUNNER_TEMP\driver.cmd" -Encoding ascii

@"
@echo off
call "$vs\VC\Auxiliary\Build\vcvars64.bat" $sdk || exit /b 11
cmake --build build --target test -- -k 0 || exit /b 14
"@ | Set-Content "$env:RUNNER_TEMP\suite.cmd" -Encoding ascii

function Invoke-Build([string]$Name) {
    $log = "$env:RUNNER_TEMP\$Name.log"
    cmd /c "$env:RUNNER_TEMP\$Name.cmd 2>&1" | Tee-Object $log | Out-Host
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        $all = @(Get-Content $log)
        $bad = @($all | Select-String -Pattern '\berror\b|CMake Error|fatal|cannot open' | ForEach-Object Line | Select-Object -Unique -First 30)
        Write-Annotation warning "$Name build errors (exit $code)" $bad
        Write-Annotation warning "$Name build log, last lines" ($all | Select-Object -Last 25)
    }
    $code
}

$code = Invoke-Build 'driver'
if ($code -ne 0) { throw "driver build failed ($code)" }
Get-Item build\btrfs.sys | Format-List Name, Length

if ((Invoke-Build 'suite') -ne 0) { Write-Host "test.exe did not build, so the project's own test suite will be skipped" }
exit 0
