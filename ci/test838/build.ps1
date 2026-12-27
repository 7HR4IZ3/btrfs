# Builds btrfs.sys (required) and test.exe (optional) with the runner's own VS and WDK.
$ErrorActionPreference = 'Stop'

$vs = & "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" -latest -products * -property installationPath
$inc = "${env:ProgramFiles(x86)}\Windows Kits\10\Include"
$sdk = Get-ChildItem $inc -Directory |
    Where-Object { (Test-Path "$($_.FullName)\km\ntifs.h") -and (Test-Path "$($_.FullName)\um\windows.h") } |
    Sort-Object { [version]$_.Name } | Select-Object -Last 1 -ExpandProperty Name
if (-not $sdk) { throw "no Windows Kit with kernel headers under $inc" }
Write-Host "Visual Studio: $vs`nWindows Kit:   $sdk"

@"
@echo off
call "$vs\VC\Auxiliary\Build\vcvars64.bat" $sdk || exit /b 1
cmake -G Ninja -DCMAKE_C_COMPILER=cl -DCMAKE_CXX_COMPILER=cl -DCMAKE_BUILD_TYPE=RelWithDebInfo -S . -B build || exit /b 1
cmake --build build --target btrfs || exit /b 1
cmake --build build --target test
if errorlevel 1 echo ::warning::test.exe did not build, so the project's own test suite will be skipped
exit /b 0
"@ | Set-Content "$env:RUNNER_TEMP\build.cmd" -Encoding ascii

cmd /c "$env:RUNNER_TEMP\build.cmd"
if ($LASTEXITCODE -ne 0) { throw "build failed ($LASTEXITCODE)" }
Get-Item build\btrfs.sys | Format-List Name, Length
