"""Check that every JSON-valued row of a Systemwide.cfg parses, and print the
per-preset device/filter references.

Usage:
    python validate-presets.py [cfg ...]

With no arguments the live settings file of the current user is checked. Pass one or
more files (live + backup) to compare a before/after state.
"""
import sqlite3, json, os, sys

if sys.argv[1:]:
    paths = {os.path.basename(p): p for p in sys.argv[1:]}
else:
    paths = {
        'live': os.path.join(os.environ.get('LOCALAPPDATA', ''),
                             r'Sonarworks\SoundID Reference\Systemwide\Systemwide.cfg'),
    }

for label, p in paths.items():
    print('=' * 60)
    print(label)
    if not os.path.exists(p):
        print('  missing:', p)
        continue
    con = sqlite3.connect(f'file:{p}?mode=ro', uri=True)
    cur = con.cursor()
    bad = 0
    names = {}
    for ds, name, idx, vi, vr, vt in cur.execute('select * from DSPPresets'):
        if vt and vt.lstrip()[:1] in '{[':
            try:
                json.loads(vt)
            except Exception as e:
                bad += 1
                print(f'  BAD JSON ds={ds} name={name} idx={idx} len={len(vt)} err={e}')
        names[(ds, name)] = (vi, vr, vt)
    print('  bad json rows:', bad)

    # per-dataset: filterGroupsFile and filterGroups refs
    for ds in sorted({d for d, _ in names}):
        fg = names.get((ds, 'filterGroups'))
        fgf = names.get((ds, 'filterGroupsFile'))
        dev = names.get((ds, 'deviceId'))
        nm = names.get((ds, 'name'))
        flags = (ds, nm[2] if nm else None, dev[2] if dev else None,
                 len(fg[2]) if fg and fg[2] else None, fgf[2] if fgf else None)
        print('   ', flags)
    con.close()
