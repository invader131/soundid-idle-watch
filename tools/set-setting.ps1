param(
    [Parameter(Mandatory=$true)][string]$Name,
    [ValidateSet('int','real','text')][string]$Kind = 'int',
    [Parameter(Mandatory=$true)][string]$Value,
    [string]$Live = (Join-Path $env:LOCALAPPDATA 'Sonarworks\SoundID Reference\Systemwide\Systemwide.cfg')
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Live)) { throw "settings file not found: $Live" }
if (Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue) {
    throw 'SoundID Reference is running - close it first'
}
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
python (Join-Path $here 'set-setting.py') $Live $Name $Kind $Value
if ($LASTEXITCODE -ne 0) { throw "set-setting failed with $LASTEXITCODE" }
