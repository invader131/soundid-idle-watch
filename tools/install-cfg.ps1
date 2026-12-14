param(
    [Parameter(Mandatory=$true)][string]$Source,
    [string]$Live = (Join-Path $env:LOCALAPPDATA 'Sonarworks\SoundID Reference\Systemwide\Systemwide.cfg'),
    [switch]$DowngradeAsio,
    [switch]$DropStaleDevicePresets
)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path $Live)) { throw "settings file not found: $Live" }
if (Get-Process -Name 'SoundID Reference' -ErrorAction SilentlyContinue) {
    throw 'SoundID Reference is running - close it first'
}

# work on a copy, then move into place
$tmp = [System.IO.Path]::GetTempFileName()
Copy-Item $Source $tmp -Force

$py = @'
import sqlite3, sys
db, drop_asio, drop_stale = sys.argv[1], sys.argv[2] == "1", sys.argv[3] == "1"
con = sqlite3.connect(db)
cur = con.cursor()
ASIO_ID = '{CB7F9FFD-A33B-48B2-8BC0-437D94F37142}'
if drop_asio:
    n = cur.execute("update Devices set value_integer=0 where dataset_id=? and name='driverType' and value_integer=2", (ASIO_ID,)).rowcount
    print('downgraded ASIO device rows to driverType 0:', n)
    print('driverType now:', cur.execute("select dataset_id,value_integer from Devices where name='driverType'").fetchall())
if drop_stale:
    ids = {r[0] for r in cur.execute("select dataset_id from Devices")}
    devs = cur.execute("select dataset_id, value_text from DSPPresets where name='deviceId'").fetchall()
    stale = sorted({d for d, dev in devs if dev not in ids})
    print('stale preset datasets:', len(stale))
    for d in stale:
        cur.execute("delete from DSPPresets where dataset_id=?", (d,))
    # remove customEQ preset entries that pointed at deleted presets
    import json
    row = cur.execute("select value_text from Settings where name='customEQ'").fetchone()
    if row and row[0]:
        j = json.loads(row[0])
        kept = [p for p in j.get('presets', []) if str(p.get('dspPresetId') or '') not in stale]
        if len(kept) != len(j.get('presets', [])):
            j['presets'] = kept
            cur.execute("update Settings set value_text=? where name='customEQ'", (json.dumps(j),))
            print('customEQ presets kept:', len(kept))
    # drop dangling customEqPresetId refs left over
    print('remaining preset datasets:', cur.execute("select count(distinct dataset_id) from DSPPresets").fetchone()[0])
con.commit()
con.execute("vacuum")
con.close()
'@
$pyscript = Join-Path $env:TEMP 'sanitize-cfg.py'
Set-Content -Path $pyscript -Value $py -Encoding UTF8

$asioFlag = 0; if ($DowngradeAsio) { $asioFlag = 1 }
$staleFlag = 0; if ($DropStaleDevicePresets) { $staleFlag = 1 }
python $pyscript $tmp $asioFlag $staleFlag
if ($LASTEXITCODE -ne 0) { throw "sanitize failed" }

$stamp = Get-Date -Format yyyyMMdd-HHmmss
Copy-Item $Live "$Live.replaced-$stamp" -Force -ErrorAction SilentlyContinue
Move-Item $tmp $Live -Force
Remove-Item "$Live-journal" -Force -ErrorAction SilentlyContinue
Get-Item $Live | Select-Object Length, LastWriteTime
