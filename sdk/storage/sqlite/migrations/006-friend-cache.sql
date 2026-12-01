CREATE TABLE friend_cache_state(
  id INTEGER PRIMARY KEY CHECK(id=1),
  published_slot INTEGER NOT NULL CHECK(published_slot IN(0,1)),
  revision INTEGER CHECK(revision>=0),
  staged_revision INTEGER CHECK(staged_revision>=0)
) STRICT;
INSERT INTO friend_cache_state VALUES(1,0,NULL,NULL);

CREATE TABLE friend_cache_items(
  slot INTEGER NOT NULL CHECK(slot IN(0,1)),
  collection INTEGER NOT NULL CHECK(collection IN(0,1,2)),
  id TEXT NOT NULL COLLATE BINARY,
  request_id TEXT NOT NULL COLLATE BINARY,
  revision INTEGER NOT NULL CHECK(revision>=0),
  payload BLOB NOT NULL CHECK(length(payload) BETWEEN 1 AND 65536),
  PRIMARY KEY(slot,collection,id,request_id)
) WITHOUT ROWID, STRICT;
