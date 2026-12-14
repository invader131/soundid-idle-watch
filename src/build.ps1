#requires -Version 5.1
<#
    build.ps1 - compile src\soundid-idle-watch.cs into dist\soundid-idle-watch.exe

    Uses the C# 5 compiler that ships with .NET Framework 4.x, so nothing has to be
    installed. The result is a 36 KB GUI-subsystem exe with no dependencies beyond
    the framework.

    The exit code is the compiler's, so this works unattended:
        powershell -ExecutionPolicy Bypass -File .\src\build.ps1
#>

$ErrorActionPreference = 'Stop'

$repo   = Split-Path -Parent $PSScriptRoot
$source = Join-Path $PSScriptRoot 'soundid-idle-watch.cs'
$output = Join-Path $repo 'dist\soundid-idle-watch.exe'
$csc    = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'

if (-not (Test-Path $csc)) { throw "C# compiler not found at $csc" }
if (-not (Test-Path $source)) { throw "source not found at $source" }
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $output) | Out-Null

& $csc /nologo /target:winexe /optimize+ /warn:4 "/out:$output" $source
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }

$file = Get-Item $output
$hash = (Get-FileHash $output -Algorithm SHA256).Hash
"built {0} ({1:N1} KB)" -f $file.FullName, ($file.Length / 1KB)
"SHA256 {0}" -f $hash
