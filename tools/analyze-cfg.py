"""Dump the interesting tables of a SoundID Reference Systemwide.cfg (SQLite).

Usage:
    python analyze-cfg.py [cfg ...]

With no arguments the live settings file of the current user is read. Any number of
files can be passed, e.g. the live file plus a backup taken before an edit, so two
states can be diffed side by side.
"""
import sqlite3, json, sys, os

if sys.argv[1:]:
    paths = {os.path.basename(p): p for p in sys.argv[1:]}
else:
    paths = {
        'live': os.path.join(os.environ.get('LOCALAPPDATA', ''),
                             r'Sonarworks\SoundID Reference\Systemwide\Systemwide.cfg'),
    }


def rows(cur, table):
    return cur.execute(f'select dataset_id,name,idx,value_integer,value_real,value_text from {table}').fetchall()


for label, p in paths.items():
    print('=' * 70)
    print(label, os.path.exists(p), os.path.getsize(p) if os.path.exists(p) else '')
    if not os.path.exists(p):
        continue
    con = sqlite3.connect(f'file:{p}?mode=ro', uri=True)
    cur = con.cursor()
    print('-- VersionTable --', cur.execute('select * from VersionTable').fetchall())
    for t in ('Settings', 'DSPConfiguration', 'MIDIHotkeys'):
        print(f'-- {t} --')
        for r in rows(cur, t):
            v = r[3] if r[3] is not None else (r[4] if r[4] is not None else (r[5][:160] if r[5] else None))
            print('  ', r[0], '|', r[1], '| idx', r[2], '|', repr(v))
    # customEQ json structure
    ce = cur.execute("select value_text from Settings where name='customEQ'").fetchone()
    if ce and ce[0]:
        try:
            j = json.loads(ce[0])
            print('-- customEQ: valid JSON, keys', list(j.keys()))
            print('   activePreset:', j.get('activePreset'))
            for pr in j.get('presets', []):
                print('   preset dspPresetId=%s keys=%s filterGroups=%d' % (
                    pr.get('dspPresetId'), sorted(pr.keys())[:8], len(pr.get('filterGroups') or [])))
        except Exception as e:
            print('-- customEQ: INVALID JSON:', e, 'len', len(ce[0]))
    # DSPPresets: how many datasets, sample names
    ds = cur.execute('select dataset_id, count(*) from DSPPresets group by dataset_id order by count(*) desc').fetchall()
    print('-- DSPPresets datasets:', len(ds))
    for d, n in ds:
        names = cur.execute('select name,value_text,value_integer from DSPPresets where dataset_id=?', (d,)).fetchall()
        meta = {n2: (vt[:40] if vt else vi) for n2, vt, vi in names}
        print('    ', d, 'rows', n, {k: meta[k] for k in ('name', 'deviceId', 'translationCheckId', 'dspPresetId') if k in meta})
    # devices
    dv = cur.execute("select dataset_id, value_text from Devices where name='id'").fetchall()
    print('-- Devices ids:', len(dv), [d[1] for d in dv])
    dm = cur.execute("select dataset_id, name, value_integer, value_text from Devices where name in ('name','driverType','deviceName','type')").fetchall()
    for r in dm:
        print('    ', r)
    con.close()
