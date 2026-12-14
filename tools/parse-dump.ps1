param([Parameter(Mandatory=$true)][string]$Path)

$bytes = [System.IO.File]::ReadAllBytes($Path)
$sig = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 4)
"Signature: $sig"
$numStreams = [BitConverter]::ToUInt32($bytes, 8)
$dirRva = [BitConverter]::ToUInt32($bytes, 12)
"Streams: $numStreams  DirRVA: $dirRva"

$streams = @()
for ($i = 0; $i -lt $numStreams; $i++) {
    $off = $dirRva + ($i * 12)
    $type = [BitConverter]::ToUInt32($bytes, $off)
    $size = [BitConverter]::ToUInt32($bytes, $off + 4)
    $rva  = [BitConverter]::ToUInt32($bytes, $off + 8)
    $streams += [pscustomobject]@{ Type = $type; Size = $size; Rva = $rva }
}
$streams | Format-Table -AutoSize | Out-String | Write-Output

# Module list stream = 4
$modStream = $streams | Where-Object Type -eq 4 | Select-Object -First 1
if ($modStream) {
    $count = [BitConverter]::ToUInt32($bytes, $modStream.Rva)
    "Modules: $count"
    for ($i = 0; $i -lt $count; $i++) {
        # MINIDUMP_MODULE is 108 bytes
        $base = $modStream.Rva + 4 + ($i * 108)
        $modBase = [BitConverter]::ToUInt64($bytes, $base)
        $modSize = [BitConverter]::ToUInt32($bytes, $base + 8)
        $nameRva = [BitConverter]::ToUInt32($bytes, $base + 4 + 8 + 4 + 4 + 4 + 4 + 4 + 8 + 4 + 4 + 4 + 4 + 4 + 24 + 4 + 4 + 4 + 4)
        $nameLen = [BitConverter]::ToUInt32($bytes, $nameRva)
        $name = [System.Text.Encoding]::Unicode.GetString($bytes, $nameRva + 4, $nameLen)
        if ($name -match 'SoundID|cef|CrashRpt') {
            "{0}  base=0x{1:X} size=0x{2:X}  {3}" -f $i, $modBase, $modSize, $name
        }
    }
}

# Exception stream = 6
$exStream = $streams | Where-Object Type -eq 6 | Select-Object -First 1
if ($exStream) {
    $rva = $exStream.Rva
    $threadId = [BitConverter]::ToUInt32($bytes, $rva)
    $exCode = [BitConverter]::ToUInt32($bytes, $rva + 8)
    $exFlags = [BitConverter]::ToUInt32($bytes, $rva + 12)
    $exAddr = [BitConverter]::ToUInt64($bytes, $rva + 24)
    $numParams = [BitConverter]::ToUInt32($bytes, $rva + 32)
    "ExceptionThreadId: $threadId"
    ("ExceptionCode: 0x{0:X8}" -f $exCode)
    ("ExceptionFlags: 0x{0:X8}" -f $exFlags)
    ("ExceptionAddress: 0x{0:X16}" -f $exAddr)
    "NumberOfParameters: $numParams"
    for ($p = 0; $p -lt [Math]::Min($numParams, 15); $p++) {
        $v = [BitConverter]::ToUInt64($bytes, $rva + 40 + ($p * 8))
        ("  Param[{0}] = 0x{1:X16}" -f $p, $v)
    }

    # Thread list = 3 to get thread stack start
    $thStream = $streams | Where-Object Type -eq 3 | Select-Object -First 1
    if ($thStream) {
        $tcount = [BitConverter]::ToUInt32($bytes, $thStream.Rva)
        "Threads: $tcount"
        for ($i = 0; $i -lt $tcount; $i++) {
            $base = $thStream.Rva + 4 + ($i * 48)
            $tid = [BitConverter]::ToUInt32($bytes, $base)
            if ($tid -eq $threadId) {
                $stackStart = [BitConverter]::ToUInt64($bytes, $base + 24)
                $stackSize = [BitConverter]::ToUInt32($bytes, $base + 32)
                ("Crash thread stack: 0x{0:X} size 0x{1:X}" -f $stackStart, $stackSize)
            }
        }
    }
} else {
    "No exception stream found"
}
