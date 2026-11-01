# Build a fake chat.db for the Messages benchmarks: python3 scripts/make-bench-chatdb.py <dir>/Library/Messages/chat.db 400000
# then: HOMEPORT_BENCH=1 CFFIXED_USER_HOME=<dir> swift test --filter MessagesBenchTests. Synthetic data only.
import sqlite3, random, sys, os
p=sys.argv[1]; n=int(sys.argv[2])
for s in ["","-wal","-shm"]:
    try: os.remove(p+s)
    except FileNotFoundError: pass
db=sqlite3.connect(p); db.execute("PRAGMA journal_mode=WAL")
db.executescript("""
CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT);
CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, display_name TEXT, chat_identifier TEXT, service_name TEXT DEFAULT 'iMessage');
CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, date INTEGER,
  is_from_me INTEGER, handle_id INTEGER, item_type INTEGER DEFAULT 0, service TEXT,
  associated_message_type INTEGER DEFAULT 0, associated_message_guid TEXT, associated_message_emoji TEXT,
  cache_has_attachments INTEGER DEFAULT 0, is_sent INTEGER DEFAULT 1, error INTEGER DEFAULT 0,
  is_read INTEGER DEFAULT 1);
CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, PRIMARY KEY(chat_id,message_id));
CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);
CREATE INDEX message_idx_date ON message(date);
CREATE INDEX message_idx_handle ON message(handle_id);
CREATE INDEX cmj_msg ON chat_message_join(message_id);
""")
H=300
db.executemany("INSERT INTO handle VALUES(?,?)",[(i,f"+1555{i:07d}") for i in range(1,H+1)])
db.executemany("INSERT INTO chat(ROWID,display_name,chat_identifier) VALUES(?,?,?)",[(i,"" ,f"+1555{i:07d}") for i in range(1,H+1)])
db.executemany("INSERT INTO chat_handle_join VALUES(?,?)",[(i,i) for i in range(1,H+1)])
random.seed(1)
now=int((1791000000-978307200)*1e9)
def blob(t):
    b=t.encode()
    return b"\x04\x0bstreamtyped\x81\xe8\x03\x84\x01@\x84\x84\x84\x12NSAttributedString\x00\x84\x84\x08NSObject\x00\x85\x92\x84\x84\x84\x08NSString\x01\x94\x84\x01+"+(bytes([len(b)]) if len(b)<0x80 else b"\x81"+len(b).to_bytes(2,"little"))+b+b"\x86\x84\x02iI\x01"+bytes(random.getrandbits(8) for _ in range(200))
rows=[];cm=[]
for i in range(1,n+1):
    h=random.randint(1,H); t="message %d "%i+"lorem ipsum "*random.randint(1,8)
    nulltext=random.random()<0.3
    rows.append((i,f"g{i}",None if nulltext else t, blob(t), now-(n-i)*60_000_000_000, random.randint(0,1), h,"iMessage"))
    cm.append((h,i))
    if len(rows)==20000:
        db.executemany("INSERT INTO message(ROWID,guid,text,attributedBody,date,is_from_me,handle_id,service) VALUES(?,?,?,?,?,?,?,?)",rows)
        db.executemany("INSERT INTO chat_message_join VALUES(?,?)",cm); rows=[];cm=[]
db.executemany("INSERT INTO message(ROWID,guid,text,attributedBody,date,is_from_me,handle_id,service) VALUES(?,?,?,?,?,?,?,?)",rows)
db.executemany("INSERT INTO chat_message_join VALUES(?,?)",cm)
db.commit()
# leave some recent writes in the WAL, like a live Messages db
db.execute("PRAGMA wal_autocheckpoint=0")
db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
for j in range(500):
    db.execute("INSERT INTO message(guid,text,date,is_from_me,handle_id,service) VALUES(?,?,?,?,?,?)",(f"w{j}","recent",now+j,1,1,"iMessage"))
db.commit()
