import sqlite3, sys

db, name, kind, value = sys.argv[1:5]
con = sqlite3.connect(db)
cur = con.cursor()
row = cur.execute("select value_integer,value_real,value_text from Settings where name=?", (name,)).fetchone()
if row is None:
    print('NO SUCH SETTING:', name)
    sys.exit(2)
if kind == 'text':
    cur.execute("update Settings set value_text=? where name=?", (value, name))
elif kind == 'real':
    cur.execute("update Settings set value_real=? where name=?", (float(value), name))
else:
    cur.execute("update Settings set value_integer=? where name=?", (int(value), name))
con.commit()
print('before:', row)
print('after :', cur.execute("select value_integer,value_real,value_text from Settings where name=?", (name,)).fetchone())
con.close()
