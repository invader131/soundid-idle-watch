"""Print one preset dataset in full, plus the customEQ list and the recent
calibration profiles.

Usage:
    python inspect-preset.py [cfg] [dataset_id]

With no cfg argument the live settings file of the current user is used; with no
dataset_id the first dataset found is printed.
"""
import sqlite3, json, os, sys

if len(sys.argv) > 1:
    p = sys.argv[1]
else:
    p = os.path.join(os.environ.get('LOCALAPPDATA', ''),
                     r'Sonarworks\SoundID Reference\Systemwide\Systemwide.cfg')

con = sqlite3.connect(f'file:{p}?mode=ro', uri=True)
cur = con.cursor()

if len(sys.argv) > 2:
    dataset = sys.argv[2]
else:
    dataset = cur.execute('select dataset_id from DSPPresets limit 1').fetchone()[0]

print(f'--- DSPPresets names for dataset {dataset} ---')
for name, idx, vi, vr, vt in cur.execute(
        "select name,idx,value_integer,value_real,value_text from DSPPresets where dataset_id=? order by name",
        (dataset,)):
    t = (vt[:120] + '...') if vt and len(vt) > 120 else vt
    print(f'  {name}[{idx}] int={vi} real={vr} text={t}')
print()
print('--- customEQ presets (ids/names/files) ---')
j = json.loads(cur.execute("select value_text from Settings where name='customEQ'").fetchone()[0])
print('activePreset:', j['activePreset'])
for pr in j['presets']:
    fg = pr.get('filterGroups') or [{}]
    print('  id=%s dspPresetId=%s name=%s file=%s modified=%s groups=%d' % (
        pr.get('id'), pr.get('dspPresetId'), pr.get('name'), pr.get('filterGroupsFile'),
        pr.get('modified'), len(fg)))
    print('     firstGroup keys:', sorted(fg[0].keys()))
print()
print('--- DSPConfiguration.recentCalibrationProfiles ---')
v = cur.execute("select value_text from DSPConfiguration where name='recentCalibrationProfiles'").fetchone()[0]
for e in json.loads(v):
    print('  ', e.get('name'), '| mode', e.get('mode'), '| exists:', os.path.exists(e.get('path', '')), '|', e.get('path'))
