"""Real PostgreSQL acceptance suites. 每个套件使用独立持久卷，不连接用户数据库。"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import uuid

from migrate import migration_sql
from identity_checks import check_identity_contract
from runtime import Commands, Database, DB_DIR, Failure, MAXIMUM, ROOT, image_identity, locked_metadata, verify_inspected_image


def equal(actual, expected, label):
    if actual != expected:
        raise Failure(label + ': assertion failed')


def scalar(db, sql, expected, label):
    equal(db.sql(sql).strip(), str(expected), label)


BASE_TABLES = {'im_users', 'im_devices', 'im_sessions', 'im_conversations',
               'im_conversation_members', 'im_messages', 'im_read_states', 'im_blocks'}
DURABILITY_TABLES = {'im_outbox_events', 'im_webhook_deliveries', 'im_push_tokens'}
SYNC_TABLES = {'im_conversation_sync_accounts', 'im_conversation_sync_keys',
               'im_conversation_sync_changes'}
AUTH_TABLES = {'im_auth_tokens'}
MEDIA_TABLES = {'im_media_assets'}
WEBHOOK_TABLES = {'im_webhook_endpoints', 'im_webhook_endpoint_revisions'}
ADMISSION_TABLES = {'im_session_revocation_events'}
GATEWAY_TABLES = {'im_gateway_handshakes'}
USER_PROFILE_TABLES = {'im_user_profiles'}
FRIEND_TABLES = {'im_friend_edges', 'im_friend_applications', 'im_friend_sync_accounts',
                 'im_friend_sync_changes'}
GROUP_TABLES = {'im_groups', 'im_group_requests', 'im_group_sync_accounts', 'im_group_sync_changes'}
ACCOUNT_REVOCATION_TABLES = {'im_account_revocation_requests'}
CONVERSATION_ACCOUNT_TABLES = {'im_conversation_account_settings'}
WEBHOOK_MANAGEMENT_TABLES = {'im_webhook_management_audit'}
ACTOR_TYPE_TABLES = {'im_user_actor_types'}
MESSAGE_VISIBILITY_TABLES = {'im_message_visibility_events'}
PUSH_TABLES = {'im_gateway_subscriptions', 'im_push_state', 'im_push_deliveries'}


def source_migrations():
    sources = sorted((DB_DIR/'migrations').glob('[0-9][0-9][0-9]_*.sql'))
    equal([int(p.name[:3]) for p in sources], list(range(1, len(sources)+1)),
          'source migration versions contiguous')
    return sources


def check_ledger(db, target=None):
    sources = source_migrations()
    target = len(sources) if target is None else target
    expected = [f'{i}|{hashlib.sha256(p.read_bytes()).hexdigest()}'
                for i, p in enumerate(sources[:target], 1)]
    equal(db.sql("SELECT version::text||'|'||sha256 FROM newim_meta.migrations ORDER BY version;").splitlines(),
          expected, 'complete ledger matches immutable source bytes')


def check_catalog(db, target=None):
    target = len(source_migrations()) if target is None else target
    expected = BASE_TABLES | (DURABILITY_TABLES if target >= 2 else set())
    expected |= SYNC_TABLES if target >= 3 else set()
    expected |= AUTH_TABLES if target >= 4 else set()
    expected |= MEDIA_TABLES if target >= 5 else set()
    expected |= WEBHOOK_TABLES if target >= 6 else set()
    expected |= ADMISSION_TABLES if target >= 8 else set()
    expected |= GATEWAY_TABLES if target >= 9 else set()
    expected |= USER_PROFILE_TABLES if target >= 10 else set()
    expected |= FRIEND_TABLES if target >= 11 else set()
    expected |= GROUP_TABLES if target >= 12 else set()
    expected |= ACCOUNT_REVOCATION_TABLES if target >= 13 else set()
    expected |= CONVERSATION_ACCOUNT_TABLES if target >= 18 else set()
    expected |= WEBHOOK_MANAGEMENT_TABLES if target >= 19 else set()
    expected |= ACTOR_TYPE_TABLES if target >= 20 else set()
    expected |= MESSAGE_VISIBILITY_TABLES if target >= 21 else set()
    expected |= PUSH_TABLES if target >= 22 else set()
    expected |= {'im_account_cancellations'} if target >= 24 else set()
    if target >= 25:
        expected |= {'im_retention_rules', 'im_retention_holds', 'im_account_private_cleanup'}
    if target >= 26:
        expected.add('im_media_disposals')
    if target >= 27:
        expected.add('im_shared_media')
    actual_tables = set(db.sql("SELECT tablename FROM pg_tables WHERE schemaname='newim';").splitlines())
    if actual_tables != expected:
        raise Failure('exact catalog table set: missing='+repr(sorted(expected-actual_tables))+
                      ' extra='+repr(sorted(actual_tables-expected)))
    if target >= 19:
        scalar(db, """SELECT count(*) FROM pg_index
WHERE indisvalid AND indisready AND indexrelid IN (
  'newim.im_webhook_management_replay_request_idx'::regclass,
  'newim.im_webhook_management_replay_delivery_idx'::regclass,
  'newim.im_webhook_deliveries_management_idx'::regclass,
  'newim.im_webhook_endpoints_active_idx'::regclass,
  'newim.im_webhook_revisions_key_idx'::regclass
);""", 5, 'webhook management uses valid indexes')
    scalar(db, "SELECT count(*) FROM pg_constraint WHERE connamespace='newim'::regnamespace AND contype='f' AND confdeltype<>'a';",
           0, 'no cascading deletes')
    functions = db.sql("SELECT p.oid::regprocedure::text FROM pg_proc p WHERE pronamespace='newim'::regnamespace ORDER BY 1;").splitlines()
    expected_functions = ['newim.persist_message(newim.identifier,newim.identifier,newim.identifier,newim.identifier,newim.message_type,integer,bigint,bytea,newim.identifier)'] if target >= 2 else []
    equal(functions, expected_functions, 'exact function signatures')
    privileges = db.sql("SELECT has_function_privilege('public',p.oid,'EXECUTE') FROM pg_proc p WHERE pronamespace='newim'::regnamespace ORDER BY p.oid::regprocedure::text;").splitlines()
    equal(privileges, ['f']*len(expected_functions), 'every function denies public execute')
    scalar(db, "SELECT has_schema_privilege('public','newim','USAGE');", 'f', 'schema denies public usage')
    scalar(db, "SELECT count(*) FROM pg_trigger WHERE tgrelid IN (SELECT oid FROM pg_class WHERE relnamespace='newim'::regnamespace) AND NOT tgisinternal;",
           0, 'no application triggers')
    policy_columns = db.sql("SELECT column_name||'|'||is_nullable FROM information_schema.columns "
                            "WHERE table_schema='newim' AND table_name='im_conversations' "
                            "AND column_name IN ('kind','direct_user_low','direct_user_high') "
                            "ORDER BY column_name;").splitlines()
    equal(policy_columns, ['direct_user_high|YES', 'direct_user_low|YES', 'kind|YES'] if target >= 7 else [],
          'conversation policy classification is additive and nullable')
    admission_columns = db.sql("SELECT table_name||'|'||column_name||'|'||is_nullable FROM information_schema.columns "
                               "WHERE table_schema='newim' AND ((table_name='im_devices' AND column_name IN "
                               "('last_active_at','platform')) OR (table_name='im_sessions' AND column_name='admitted_at')) "
                               "ORDER BY table_name,column_name;").splitlines()
    expected_admission = ['im_devices|last_active_at|YES', 'im_devices|platform|YES', 'im_sessions|admitted_at|YES']
    equal(admission_columns, expected_admission if target >= 8 else [], 'device admission metadata is additive and nullable')
    group_columns = db.sql("SELECT column_name||'|'||data_type||'|'||is_nullable FROM information_schema.columns "
                           "WHERE table_schema='newim' AND table_name='im_conversation_members' "
                           "AND column_name NOT IN ('conversation_id','user_id') ORDER BY column_name;").splitlines()
    expected_group = ['departed_at|timestamp with time zone|YES', 'departed_through_seq|bigint|YES',
                      'group_role|text|YES', 'history_after_seq|bigint|NO', 'mute_until|timestamp with time zone|YES']
    equal(group_columns, expected_group if target >= 12 else [], 'group member role and history column shapes')
    source_columns = db.sql("SELECT column_name||'|'||data_type||'|'||is_nullable||'|'||"
                            "COALESCE(domain_name,'')||'|'||COALESCE(column_default,'') "
                            "FROM information_schema.columns WHERE table_schema='newim' "
                            "AND table_name='im_conversation_sync_accounts' "
                            "AND column_name IN ('source_ready','source_after_key') ORDER BY column_name;").splitlines()
    expected_source = ['source_after_key|text|YES|identifier|', 'source_ready|boolean|NO||false']
    equal(source_columns, expected_source if target >= 14 else [], 'source readiness column shapes')
    source_indexes = db.sql("SELECT pg_get_indexdef(indexrelid) FROM pg_index WHERE indexrelid IN ("
                            "to_regclass('newim.im_conversation_members_sync_active_idx'),"
                            "to_regclass('newim.im_conversation_members_sync_user_active_idx')) ORDER BY 1;").splitlines()
    expected_indexes = [
        'CREATE INDEX im_conversation_members_sync_active_idx ON newim.im_conversation_members '
        'USING btree (conversation_id, user_id) WHERE (departed_at IS NULL)',
        'CREATE INDEX im_conversation_members_sync_user_active_idx ON newim.im_conversation_members '
        'USING btree (user_id, conversation_id) WHERE (departed_at IS NULL)',
    ]
    equal(source_indexes, expected_indexes if target >= 14 else [], 'active projection membership indexes')
    read_columns = db.sql("SELECT column_name||'|'||data_type||'|'||is_nullable||'|'||COALESCE(column_default,'') "
                          "FROM information_schema.columns WHERE table_schema='newim' "
                          "AND table_name='im_read_states' AND column_name='updated_at';").splitlines()
    equal(read_columns, ['updated_at|timestamp with time zone|YES|'] if target >= 15 else [],
          'read watermark timestamp is nullable and has no default')
    sender_indexes = db.sql("SELECT pg_get_indexdef(indexrelid)||'|'||indisvalid::text||'|'||"
                            "indisready::text||'|'||indislive::text FROM pg_index "
                            "WHERE indexrelid=to_regclass('newim.im_messages_conversation_sender_idx');").splitlines()
    expected_sender = [
        'CREATE INDEX im_messages_conversation_sender_idx ON newim.im_messages '
        'USING btree (conversation_id, sender_id)|true|true|true',
    ]
    equal(sender_indexes, expected_sender if target >= 16 else [], 'conversation and sender history index')
    read_sync_columns = db.sql("SELECT table_name||'|'||column_name||'|'||data_type||'|'||is_nullable||'|'||"
                               "COALESCE(column_default,'') FROM information_schema.columns WHERE table_schema='newim' "
                               "AND ((table_name='im_conversation_sync_accounts' AND column_name='read_state_epoch') "
                               "OR (table_name='im_conversation_sync_changes' AND column_name='last_read_seq')) "
                               "ORDER BY table_name;").splitlines()
    expected_read_sync = ['im_conversation_sync_accounts|read_state_epoch|bigint|YES|',
                          'im_conversation_sync_changes|last_read_seq|bigint|YES|']
    equal(read_sync_columns, expected_read_sync if target >= 17 else [], 'nullable read projection columns without defaults')
    settings_columns = db.sql("SELECT table_name||'|'||column_name||'|'||"
                              "COALESCE(domain_name,data_type)||'|'||is_nullable "
                              "FROM information_schema.columns WHERE table_schema='newim' "
                              "AND (table_name='im_conversation_account_settings' "
                              "OR (table_name='im_conversation_sync_changes' AND left(column_name,9)='settings_')) "
                              "ORDER BY table_name,ordinal_position;").splitlines()
    expected_settings = [
        'im_conversation_account_settings|conversation_id|identifier|NO',
        'im_conversation_account_settings|user_id|identifier|NO',
        'im_conversation_account_settings|version|bigint|NO',
        'im_conversation_account_settings|pinned|boolean|NO',
        'im_conversation_account_settings|muted|boolean|NO',
        'im_conversation_account_settings|draft|bytea|NO',
        'im_conversation_account_settings|clear_through_seq|bigint|NO',
        'im_conversation_account_settings|deleted_through_seq|bigint|YES',
        'im_conversation_sync_changes|settings_version|bigint|YES',
        'im_conversation_sync_changes|settings_pinned|boolean|YES',
        'im_conversation_sync_changes|settings_muted|boolean|YES',
        'im_conversation_sync_changes|settings_draft|bytea|YES',
        'im_conversation_sync_changes|settings_clear_through_seq|bigint|YES',
    ]
    equal(settings_columns, expected_settings if target >= 18 else [], 'account settings and optional revision column shapes')
    settings_keys = db.sql("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE "
                           "conrelid=to_regclass('newim.im_conversation_account_settings') "
                           "AND contype IN ('p','f') ORDER BY contype;").splitlines()
    expected_keys = ['FOREIGN KEY (conversation_id, user_id) REFERENCES newim.im_conversation_members(conversation_id, user_id)',
                     'PRIMARY KEY (conversation_id, user_id)']
    equal(settings_keys, expected_keys if target >= 18 else [], 'account settings reuse the member key')
    visibility_columns = db.sql(
        "SELECT column_name||'|'||data_type||'|'||is_nullable FROM information_schema.columns "
        "WHERE table_schema='newim' AND table_name='im_conversation_sync_changes' "
        "AND column_name IN ('unread_count','visibility_revision') ORDER BY column_name;"
    ).splitlines()
    expected_visibility = ['unread_count|bigint|YES', 'visibility_revision|bigint|YES']
    equal(visibility_columns, expected_visibility if target >= 21 else [], 'optional visibility projection columns')
    check_ledger(db, target)


def seed(db):
    db.sql("INSERT INTO newim.im_users(user_id) VALUES ('alice'),('bob'); "
           "INSERT INTO newim.im_conversations(conversation_id) VALUES ('room'),('other'); "
           "INSERT INTO newim.im_conversation_members VALUES ('room','alice'),('room','bob');")


def persist(client, *, room='room', server=None, event=None, sender='alice'):
    # Inputs are fixed test identifiers, never user/query text.
    server, event = server or 's_'+client, event or 'e_'+client
    return (f"SELECT conversation_seq FROM newim.persist_message('{sender}','{client}',"
            f"'{room}','{server}','text',1,123,convert_to('{{\"text\":\"test\"}}','UTF8'),'{event}');")


def snapshot(db):
    # Stable hashes cover ALL application/ledger rows without emitting message data.
    tables = db.sql("SELECT tablename FROM pg_tables WHERE schemaname IN ('newim','newim_meta') "
                    "ORDER BY schemaname,tablename;").splitlines()
    result = {}
    for table in tables:
        schema = 'newim_meta' if table == 'migrations' else 'newim'
        result[table] = db.sql(f"SELECT md5(COALESCE(string_agg(t::text,E'\\n' ORDER BY t::text),'')) "
                               f"FROM {schema}.{table} t;").strip()
    return result


def ensure_webhook_endpoint(db):
    # Provision a revision and pointer without a circular-FK violation.
    db.sql("INSERT INTO newim.im_webhook_endpoints(destination_id,status,active_revision) "
           "VALUES ('destination','active',NULL) ON CONFLICT DO NOTHING; ")
    db.sql("INSERT INTO newim.im_webhook_endpoint_revisions(destination_id,revision,url,key_id,secret_nonce,secret_ciphertext) "
           "VALUES ('destination',1,'https://webhook.internal.test/hook','webhook-key-1',"
           "decode(repeat('11',12),'hex'),decode(repeat('22',64),'hex')) ON CONFLICT DO NOTHING;")
    db.sql("UPDATE newim.im_webhook_endpoints SET active_revision=1 WHERE destination_id='destination';")


def codec_roundtrips(db, commands):
    binary = commands.directory / 'codec-test'
    commands.run(['go', 'build', '-trimpath', '-o', str(binary), './infra/db/tests/codec'],
                 timeout=120, label='build-real-codec-bridge')
    fixtures = json.loads((ROOT/'core/protocol/fixtures/cases.json').read_text())
    wires = [f['wire'] for f in fixtures if not f.get('error')]
    # Escaped NUL is legal in known text; Python never parses opaque numeric payloads.
    nul = json.loads(wires[0])
    nul['payload'] = {'text': '\x00'}
    wires.append(json.dumps(nul, ensure_ascii=True))
    for wire in wires:
        raw = commands.run([str(binary), 'decode'], data=wire.encode(), label='codec-decode').stdout
        row = json.loads(raw)
        payload = base64.b64decode(row['payload_base64'])
        # Codec has already checked ASCII grammar; hex carries opaque raw bytes.
        db.sql("TRUNCATE newim.im_users CASCADE;")
        db.sql(f"INSERT INTO newim.im_users(user_id) VALUES ('{row['sender_id']}'); "
               f"INSERT INTO newim.im_conversations(conversation_id) VALUES ('{row['conversation_id']}'); "
               "INSERT INTO newim.im_messages VALUES "
               f"('{row['server_id']}','{row['sender_id']}','{row['client_id']}',"
               f"'{row['conversation_id']}',{row['seq']},{row['protocol_version']},{row['schema_version']},"
               f"'{row['type']}',{row['time']},decode('{payload.hex()}','hex'));")
        loaded = json.loads(db.sql("SELECT json_build_object('protocol_version',protocol_version,"
                                   "'schema_version',schema_version,'client_id',client_msg_id,"
                                   "'server_id',server_msg_id,'conversation_id',conversation_id,"
                                   "'seq',conversation_seq::text,'sender_id',sender_id,'type',message_type,"
                                   "'time',server_time_ms::text,'payload_base64',"
                                   "replace(encode(payload_bytes,'base64'),E'\\n','')) FROM newim.im_messages;"))
        equal(loaded, row, 'all relational envelope fields and raw bytes preserved')
        encoded = commands.run([str(binary), 'encode'], data=json.dumps(loaded).encode(), label='codec-encode').stdout
        decoded = json.loads(commands.run([str(binary), 'decode'], data=encoded, label='codec-redecode').stdout)
        equal(decoded, row, 'real codec roundtrip')
    print(f'PASS codec relational roundtrips: {len(wires)} accepted fixtures/boundaries', flush=True)


def sync_constraints(db):
    db.sql("INSERT INTO newim.im_conversation_sync_accounts(user_id) VALUES ('alice'); "
           "INSERT INTO newim.im_conversation_sync_keys VALUES ('alice','room',1),('alice','other',2); "
           "INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',1,'room','upsert',1,'s_one'),"
           "('alice',2,'other','upsert',0,NULL),('alice',3,'room','remove',NULL,NULL);")
    scalar(db, "SELECT epoch||'|'||last_change_seq||'|'||min_valid_seq FROM newim.im_conversation_sync_accounts WHERE user_id='alice';",
           '1|0|0', 'initial account defaults')
    columns = {
        'accounts': 'user_id,epoch,last_change_seq,min_valid_seq,source_ready,source_after_key,read_state_epoch',
        'keys': 'user_id,conversation_id,first_change_seq',
        'changes': ('user_id,change_seq,conversation_id,kind,latest_seq,latest_server_msg_id,last_read_seq,'
                    'settings_version,settings_pinned,settings_muted,settings_draft,settings_clear_through_seq,'
                    'unread_count,visibility_revision'),
    }
    for suffix, expected in columns.items():
        scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
               f"WHERE table_schema='newim' AND table_name='im_conversation_sync_{suffix}';",
               expected, 'exact sync columns '+suffix)
    scalar(db, "SELECT pg_get_indexdef('newim.im_conversation_sync_changes_version_idx'::regclass);",
           'CREATE INDEX im_conversation_sync_changes_version_idx ON newim.im_conversation_sync_changes USING btree (user_id, conversation_id, change_seq DESC)',
           'version lookup index')
    scalar(db, "SELECT coll.collname FROM pg_attribute a JOIN pg_collation coll ON coll.oid=a.attcollation "
           "WHERE a.attrelid='newim.im_conversation_sync_keys'::regclass AND a.attname='conversation_id';",
           'C', 'directory identifier collation')
    negatives = [
        ("INSERT INTO newim.im_conversation_sync_accounts(user_id) VALUES ('missing');", '23503'),
        ("UPDATE newim.im_conversation_sync_accounts SET epoch=0;", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET epoch=NULL;", '23502'),
        ("UPDATE newim.im_conversation_sync_accounts SET last_change_seq=-1;", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET min_valid_seq=-1;", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET min_valid_seq=1;", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET source_ready=NULL;", '23502'),
        ("UPDATE newim.im_conversation_sync_accounts SET source_after_key='invalid key';", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET source_ready=true,source_after_key='other';", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET read_state_epoch=0;", '23514'),
        ("UPDATE newim.im_conversation_sync_accounts SET read_state_epoch=epoch+1;", '23514'),
        ("UPDATE newim.im_conversation_sync_keys SET first_change_seq=0;", '23514'),
        ("INSERT INTO newim.im_conversation_sync_keys VALUES ('bob','room',1);", '23503'),
        ("INSERT INTO newim.im_conversation_sync_keys VALUES ('alice','missing',1);", '23503'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('bob',1,'room','remove',NULL,NULL);", '23503'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',0,'room','upsert',0,NULL);", '23514'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',4,'room','invalid',0,NULL);", '23514'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',4,'room','upsert',NULL,NULL);", '23514'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',4,'room','upsert',-1,NULL);", '23514'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',4,'room','remove',0,NULL);", '23514'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',4,'room','remove',NULL,'s_one');", '23514'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',4,'other','upsert',1,'s_one');", '23503'),
        ("INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',1,'other','upsert',0,NULL);", '23505'),
        ("UPDATE newim.im_conversation_sync_changes SET last_read_seq=-1 WHERE kind='upsert';", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET last_read_seq=0 WHERE kind='remove';", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET unread_count=0 WHERE change_seq=1;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET unread_count=2,visibility_revision=0 WHERE change_seq=1;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET unread_count=0,visibility_revision=-1 WHERE change_seq=1;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET unread_count=0,visibility_revision=0 WHERE kind='remove';", '23514'),
        ("DELETE FROM newim.im_conversation_sync_keys WHERE conversation_id='room';", '23503'),
        ("DELETE FROM newim.im_conversation_sync_accounts WHERE user_id='alice';", '23503'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'sync constraint failures preserve state')
    # BIGINT boundaries are valid independently of application-level allocation.
    db.sql(f"BEGIN; UPDATE newim.im_conversation_sync_accounts SET epoch={MAXIMUM},last_change_seq={MAXIMUM},min_valid_seq={MAXIMUM}; "
           "UPDATE newim.im_conversation_sync_accounts SET read_state_epoch=epoch; "
           f"INSERT INTO newim.im_conversation_sync_changes VALUES ('alice',{MAXIMUM},'room','upsert',{MAXIMUM},NULL); "
           f"UPDATE newim.im_conversation_sync_changes SET last_read_seq={MAXIMUM} WHERE change_seq=2; ROLLBACK;")
    equal(snapshot(db), before, 'boundary transaction rollback')
    print(f'PASS sync schema constraints: {len(negatives)} rejected writes', flush=True)


def conversation_account_settings_constraints(db):
    db.sql("INSERT INTO newim.im_conversation_account_settings(conversation_id,user_id,version,deleted_through_seq) "
           "VALUES ('room','alice',1,0); "
           "INSERT INTO newim.im_conversation_account_settings(conversation_id,user_id,version,draft,clear_through_seq) "
           f"VALUES ('room','bob',{MAXIMUM},decode(repeat('00',4096),'hex'),{MAXIMUM}); "
           "UPDATE newim.im_conversation_sync_changes SET settings_version=1,settings_pinned=false,settings_muted=true,"
           "settings_draft=decode('c3a900','hex'),settings_clear_through_seq=0 WHERE change_seq=2;")
    scalar(db, "SELECT pinned::text||'|'||muted::text||'|'||octet_length(draft)||'|'||clear_through_seq||'|'||deleted_through_seq "
           "FROM newim.im_conversation_account_settings WHERE user_id='alice';",
           'false|false|0|0|0', 'explicit deletion at zero is distinct from absence')
    scalar(db, "SELECT octet_length(draft)||'|'||get_byte(draft,0)||'|'||(deleted_through_seq IS NULL)::text "
           "FROM newim.im_conversation_account_settings WHERE user_id='bob';",
           '4096|0|true', 'private draft accepts 4096 bytes including UTF-8 NUL')
    scalar(db, "SELECT encode(settings_draft,'hex') FROM newim.im_conversation_sync_changes WHERE change_seq=2;",
           'c3a900', 'complete upsert snapshot preserves draft bytes')
    negatives = [
        ("INSERT INTO newim.im_conversation_account_settings(conversation_id,user_id,version) VALUES ('other','alice',1);", '23503'),
        ("INSERT INTO newim.im_conversation_account_settings(conversation_id,user_id,version) VALUES ('room','alice',2);", '23505'),
        ("UPDATE newim.im_conversation_account_settings SET version=0;", '23514'),
        ("UPDATE newim.im_conversation_account_settings SET draft=decode(repeat('00',4097),'hex');", '23514'),
        ("UPDATE newim.im_conversation_account_settings SET pinned=NULL;", '23502'),
        ("UPDATE newim.im_conversation_account_settings SET clear_through_seq=-1;", '23514'),
        ("UPDATE newim.im_conversation_account_settings SET deleted_through_seq=-1;", '23514'),
        ("UPDATE newim.im_conversation_account_settings SET deleted_through_seq=clear_through_seq+1 "
         "WHERE user_id='alice';", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET settings_pinned=false WHERE change_seq=1;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET settings_version=0 WHERE change_seq=2;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET settings_draft=decode(repeat('00',4097),'hex') "
         "WHERE change_seq=2;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET settings_clear_through_seq=-1 WHERE change_seq=2;", '23514'),
        ("UPDATE newim.im_conversation_sync_changes SET settings_version=1,settings_pinned=false,settings_muted=false,"
         "settings_draft=''::bytea,settings_clear_through_seq=0 WHERE kind='remove';", '23514'),
    ]
    for sql, error in negatives:
        db.sql(sql, error=error)
    print(f'PASS conversation account settings constraints: {len(negatives)} rejected writes', flush=True)


def message_visibility_constraints(db):
    insert = (
        'INSERT INTO newim.im_message_visibility_events '
        '(conversation_id,visibility_revision,target_seq,actor_user_id,request_id,action,audience_user_id) VALUES '
    )
    db.sql(insert + "('room',1,1,'bob','hide_one','delete_for_me','bob');")
    db.sql(insert + "('room',2,1,'alice','recall_one','recall',NULL);")
    negatives = [
        ("('room',3,1,'alice','private_missing','delete_for_me',NULL);", '23514'),
        ("('room',3,1,'alice','private_other','delete_for_me','bob');", '23514'),
        ("('room',3,1,'alice','global_with_viewer','admin_remove','alice');", '23514'),
        ("('room',3,1,'alice','unknown','clear',NULL);", '23514'),
        ("('room',0,1,'alice','bad_revision','recall',NULL);", '23514'),
        ("('room',3,0,'alice','bad_target','recall',NULL);", '23514'),
        ("('room',3,999,'alice','missing_target','recall',NULL);", '23503'),
        ("('other',3,1,'alice','foreign_target','recall',NULL);", '23503'),
        ("('room',3,1,'alice','recall_one','delete_for_me','alice');", '23505'),
        ("('room',3,1,'alice','removed_again','admin_remove',NULL);", '23505'),
        ("('room',3,1,'bob','hidden_again','delete_for_me','bob');", '23505'),
    ]
    for values, error in negatives:
        db.sql(insert + values, error=error)
    scalar(db, "SELECT count(*) FROM newim.im_message_visibility_events;", 2,
           'failed visibility writes do not add events')
    scalar(db, "SELECT count(*) FROM newim.im_messages WHERE server_msg_id='s_one' "
               "AND payload_bytes=decode('7b2274657874223a2274657374227d','hex');", 1,
           'visibility events preserve the original stored message')
    print(f'PASS message visibility shape and identity: {len(negatives)} rejected writes', flush=True)


def push_constraints(db):
    db.sql(
        "INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,expires_at) "
        "VALUES (repeat('4',32),decode(repeat('44',32),'hex'),'session',clock_timestamp()+interval '1 hour'); "
        "INSERT INTO newim.im_gateway_subscriptions VALUES "
        "('push_connection','alice','phone','session',repeat('4',32),'room',"
        "statement_timestamp(),statement_timestamp()+interval '40 seconds'); "
        "UPDATE newim.im_push_tokens SET session_id='session',"
        "registration_version=nextval('newim.im_push_registration_version'),key_id='push_key',"
        "token_nonce=decode(repeat('11',12),'hex'),token_ciphertext=decode(repeat('22',32),'hex'),"
        "registered_at=clock_timestamp() WHERE user_id='alice'; "
        "INSERT INTO newim.im_push_deliveries(event_id,user_id,device_id,session_id,provider,registration_version) "
        "SELECT 'e_one',user_id,device_id,session_id,provider,registration_version FROM newim.im_push_tokens "
        "WHERE user_id='alice';"
    )
    failures = [
        ("UPDATE newim.im_gateway_subscriptions SET expires_at=refreshed_at;", '23514'),
        ("UPDATE newim.im_gateway_subscriptions SET token_id=repeat('2',32);", '23503'),
        ("UPDATE newim.im_gateway_subscriptions SET conversation_id='other';", '23503'),
        ("UPDATE newim.im_push_tokens SET token_nonce=decode('01','hex') WHERE user_id='alice';", '23514'),
        ("UPDATE newim.im_push_tokens SET key_id=NULL WHERE user_id='alice';", '23514'),
        ("UPDATE newim.im_push_tokens SET invalidated_at=registered_at-interval '1 second' WHERE user_id='alice';", '23514'),
        ("INSERT INTO newim.im_push_tokens(user_id,device_id,provider,token_ciphertext,session_id,registration_version,"
         "key_id,token_nonce,registered_at) SELECT user_id,device_id,'fcm',token_ciphertext,session_id,"
         "registration_version+1,key_id,token_nonce,registered_at FROM newim.im_push_tokens WHERE user_id='alice';", '23505'),
        ("UPDATE newim.im_push_deliveries SET status='leased';", '23514'),
        ("UPDATE newim.im_push_deliveries SET attempts=9;", '23514'),
        ("INSERT INTO newim.im_push_deliveries SELECT * FROM newim.im_push_deliveries;", '23505'),
        ("INSERT INTO newim.im_push_state VALUES (false,clock_timestamp());", '23514'),
    ]
    before = snapshot(db)
    for sql, state in failures:
        db.sql(sql, error=state)
    equal(snapshot(db), before, 'rejected push writes preserve registration and jobs')
    print(f'PASS push registration, lease and dispatch shape: {len(failures)} rejected writes', flush=True)


def schema(db, commands):
    check_identity_contract()
    previous = os.environ.get('NEWIM_DB_IMAGE')
    start = len(commands.records)
    try:
        os.environ['NEWIM_DB_IMAGE'] = 'newim-nonexistent-'+uuid.uuid4().hex
        try:
            image_identity(commands, prepare=True)
        except Failure:
            pass
        else:
            raise Failure('unavailable explicit image was substituted')
        if any(r['label'] == 'locked-image-pull' for r in commands.records[start:]):
            raise Failure('explicit selector unexpectedly triggered image pull')
    finally:
        if previous is None:
            os.environ.pop('NEWIM_DB_IMAGE', None)
        else:
            os.environ['NEWIM_DB_IMAGE'] = previous
    locked = locked_metadata(db.target)
    actual = json.loads(commands.run(['docker','image','inspect',db.image,'--format','{{json .}}'],label='identity-negative-test-source').stdout)
    for field, bad in [('Id','sha256:'+'0'*64),('Architecture','invalid'),('RootFS',{'Layers':[]}),('Descriptor',{'digest':'sha256:'+'0'*64})]:
        altered = dict(actual, **{field:bad})
        try:
            verify_inspected_image(altered,db.target,locked)
        except Failure:
            continue
        raise Failure('image identity negative assertion: '+field)
    db.sql(migration_sql())
    check_catalog(db)
    seed(db)
    ensure_webhook_endpoint(db)
    db.sql(persist('one'))
    db.sql("INSERT INTO newim.im_devices VALUES ('alice','phone',default); "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id) VALUES ('session','alice','phone'); "
           "INSERT INTO newim.im_push_tokens VALUES ('alice','phone','apns',decode('01','hex')); "
           "INSERT INTO newim.im_read_states VALUES ('room','alice',0); "
           "INSERT INTO newim.im_blocks VALUES ('alice','bob'); "
           "INSERT INTO newim.im_webhook_deliveries(delivery_id,event_id,destination_id,endpoint_revision,status,next_attempt_at) "
           "VALUES ('delivery','e_one','destination',1,'pending',clock_timestamp());")
    negatives = [
        ("INSERT INTO newim.im_users(user_id) VALUES ('bad id');", '23514'),
        ("INSERT INTO newim.im_users(user_id) VALUES (repeat('a',129));", '23514'),
        ("UPDATE newim.im_messages SET message_type='Bad';", '23514'),
        ("UPDATE newim.im_messages SET conversation_seq=-1;", '23514'),
        ("UPDATE newim.im_messages SET protocol_version=2;", '23514'),
        ("UPDATE newim.im_messages SET schema_version=0;", '23514'),
        ("UPDATE newim.im_messages SET server_time_ms=-1;", '23514'),
        ("UPDATE newim.im_messages SET payload_bytes=decode(repeat('00',65537),'hex');", '23514'),
        ("INSERT INTO newim.im_messages SELECT * FROM newim.im_messages;", '23505'),
        ("INSERT INTO newim.im_messages SELECT 'newserver',sender_id,client_msg_id,conversation_id,2,protocol_version,schema_version,message_type,server_time_ms,payload_bytes FROM newim.im_messages;", '23505'),
        ("INSERT INTO newim.im_messages SELECT 'newserver',sender_id,'newclient',conversation_id,conversation_seq,protocol_version,schema_version,message_type,server_time_ms,payload_bytes FROM newim.im_messages;", '23505'),
        ("UPDATE newim.im_conversations SET latest_server_msg_id='s_one' WHERE conversation_id='other';", '23503'),
        ("INSERT INTO newim.im_read_states VALUES ('other','alice',0);", '23503'),
        ("UPDATE newim.im_read_states SET read_seq=-1;", '23514'),
        ("INSERT INTO newim.im_blocks VALUES ('alice','alice');", '23514'),
        ("DELETE FROM newim.im_users WHERE user_id='alice';", '23503'),
        ("UPDATE newim.im_webhook_deliveries SET attempts=-1;", '23514'),
        ("INSERT INTO newim.im_push_tokens VALUES ('bob','missing','apns',decode('01','hex'));", '23503'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'negative writes preserve database')
    sync_constraints(db)
    conversation_account_settings_constraints(db)
    message_visibility_constraints(db)
    auth_constraints(db)
    account_revocation_constraints(db)
    gateway_handshake_constraints(db)
    user_profile_constraints(db)
    friend_constraints(db)
    group_constraints(db)
    media_constraints(db)
    webhook_constraints(db)
    push_constraints(db)
    print(f'PASS schema catalogs and {len(negatives)} negative writes', flush=True)
    codec_roundtrips(db, commands)
    db.sql("TRUNCATE newim.im_users CASCADE;")
    seed(db)
    # Selective populated plans, with planner defaults and real indexes.
    db.sql("INSERT INTO newim.im_messages SELECT 's_'||g,'alice','c_'||g,'room',g,1,1,'text',g,convert_to('{}','UTF8') FROM generate_series(1,10000) g; "
           "INSERT INTO newim.im_conversations(conversation_id) SELECT 'r_'||g FROM generate_series(1,10000) g; "
           "INSERT INTO newim.im_conversations(conversation_id) VALUES ('stranger_sibling'); "
           "INSERT INTO newim.im_messages SELECT 'bob_s_'||g,'bob','bob_c_'||g,'stranger_sibling',g,1,1,'text',g,convert_to('{}','UTF8') FROM generate_series(1,10000) g; "
           "INSERT INTO newim.im_conversation_members SELECT 'r_'||g,'alice' FROM generate_series(1,10000) g; "
           "INSERT INTO newim.im_outbox_events(event_id,server_msg_id,completed_at) SELECT 'e_'||g,'s_'||g,CASE WHEN g<=9900 THEN now() ELSE NULL END FROM generate_series(1,10000) g; "
           "INSERT INTO newim.im_webhook_deliveries(delivery_id,event_id,destination_id,endpoint_revision,status,next_attempt_at,lease_owner,lease_token,lease_expires_at) "
           "SELECT 'wd_'||g,'e_'||g,'destination',1,"
           "CASE WHEN g%100=0 THEN 'leased' ELSE 'pending' END, now()-interval '1 second',"
           "CASE WHEN g%100=0 THEN 'webhook-worker' ELSE NULL END,"
           "CASE WHEN g%100=0 THEN 'lease_'||g ELSE NULL END,"
           "CASE WHEN g%100=0 THEN now()-interval '1 minute' ELSE NULL END FROM generate_series(1,10000) g; "
           "ANALYZE newim.im_messages; ANALYZE newim.im_conversation_members; ANALYZE newim.im_outbox_events; ANALYZE newim.im_webhook_deliveries;")
    queries = [
        ("SELECT server_msg_id FROM newim.im_messages WHERE conversation_id='room' AND conversation_seq>9980 ORDER BY conversation_seq LIMIT 10", 'im_messages_conversation_seq_key'),
        ("SELECT server_msg_id FROM newim.im_messages WHERE sender_id='alice' AND client_msg_id='c_9999'", 'im_messages_sender_client_key'),
        ("SELECT conversation_id FROM newim.im_conversation_members WHERE user_id='alice' AND conversation_id>'r_9980' ORDER BY conversation_id LIMIT 10", 'im_conversation_members_user_idx'),
        ("SELECT event_id FROM newim.im_outbox_events WHERE completed_at IS NULL AND available_at<=now() ORDER BY available_at,event_id LIMIT 10", 'im_outbox_events_pending_idx'),
        ("SELECT event_id FROM newim.im_outbox_events WHERE webhook_fanout_at IS NULL AND created_at<=now() ORDER BY created_at,event_id LIMIT 10", 'im_outbox_events_webhook_pending_idx'),
        ("SELECT delivery_id FROM newim.im_webhook_deliveries WHERE status IN ('pending','retry') AND next_attempt_at<=now() ORDER BY next_attempt_at,delivery_id LIMIT 10", 'im_webhook_deliveries_claim_idx'),
        ("SELECT delivery_id FROM newim.im_webhook_deliveries WHERE status='leased' AND lease_expires_at<=now() ORDER BY lease_expires_at,delivery_id LIMIT 10", 'im_webhook_deliveries_lease_idx'),
    ]
    plans = []
    for query, index in queries:
        plan = json.loads(db.sql('EXPLAIN (ANALYZE,BUFFERS,FORMAT JSON) '+query))
        if index not in json.dumps(plan):
            raise Failure('populated query did not use expected index: '+index)
        plans.append({'index':index,'plan':plan})
    plans.append(stranger_message_index_plan(db))
    (commands.directory/'query-plans.json').write_text(json.dumps(plans,indent=2)+'\n')
    scalar(db, "SELECT string_agg(conversation_seq::text,',' ORDER BY conversation_seq) FROM (SELECT conversation_seq FROM newim.im_messages WHERE conversation_id='room' AND conversation_seq>9990 ORDER BY conversation_seq LIMIT 5) p;", '9991,9992,9993,9994,9995', 'numeric keyset order/limit')
    print(f'PASS {len(plans)} populated index plans, numeric bounded history', flush=True)


def stranger_message_index_plan(db):
    # A default first execution must stay bounded even when only two chats have long histories.
    prepare = """PREPARE stranger_history AS
        SELECT COALESCE((
            SELECT ROW(m.conversation_id,m.sender_id)=ROW($1,$2)
            FROM newim.im_messages AS m
            WHERE ROW(m.conversation_id,m.sender_id)>=ROW($1,$2)
            ORDER BY m.conversation_id,m.sender_id LIMIT 1
        ),false) AND NOT COALESCE((
            SELECT ROW(m.conversation_id,m.sender_id)=ROW($1,$3)
            FROM newim.im_messages AS m
            WHERE ROW(m.conversation_id,m.sender_id)>=ROW($1,$3)
            ORDER BY m.conversation_id,m.sender_id LIMIT 1
        ),false) AND NOT (
            EXISTS (SELECT 1 FROM newim.im_friend_edges WHERE owner_id=$2 AND peer_id=$3)
            AND EXISTS (SELECT 1 FROM newim.im_friend_edges WHERE owner_id=$3 AND peer_id=$2)
        ); """
    execution = "EXECUTE stranger_history('room','alice','bob');"
    scalar(db, prepare + execution, 't', 'peer history in the next conversation does not release the waiting sender')
    scalar(db, prepare + "EXECUTE stranger_history('stranger_sibling','bob','alice');",
           't', 'a later-sorting sender does not stand in for an absent peer')
    scalar(db, prepare + "EXECUTE stranger_history('other','alice','bob');",
           'f', 'the first row in the next conversation does not constrain an empty conversation')
    plan = json.loads(db.sql(prepare + 'EXPLAIN (ANALYZE,BUFFERS,FORMAT JSON) ' + execution))
    index = 'im_messages_conversation_sender_idx'
    scans = [scan for node in plan[0]['Plan'].get('Plans', []) if node['Node Type'] == 'Limit'
             for scan in node.get('Plans', []) if scan.get('Relation Name') == 'im_messages']
    if len(scans) != 2 or any(node.get('Index Name') != index or
                              not all(key in node.get('Index Cond', '') for key in ('conversation_id', 'sender_id')) or
                              node.get('Rows Removed by Filter', 0) for node in scans):
        raise Failure('stranger history probes must constrain both sender and conversation on the composite index')
    equal(sorted((node['Actual Loops'], node['Actual Rows']) for node in scans),
          [(1, 1), (1, 1)], 'sender history index lookups read one candidate per direction')
    return {'index': index, 'plan': plan}


def sync_migration_faults(db, commands):
    # Alter only owned copies; applied 001/002 checksums remain authoritative.
    marker = '-- SYNC_MIGRATION_FAULT_POINT'
    source = DB_DIR/'migrations/003_conversation_sync.sql'
    equal(source.read_text().count(marker), 1, 'unique sync fault injection marker')
    before = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/source.name
        candidate.write_text(source.read_text().replace(marker, 'SELECT 1/0;', 1))
        db.sql(migration_sql(3, directory=directory), error='22012')
        equal(snapshot(db), before, 'failed 003 leaves exact populated 002 state')
        check_catalog(db, 2)
        candidate.write_text(source.read_text().replace(marker, 'SELECT pg_sleep(30);', 1))
        held = db.session("SET application_name='newim_sync_migration_interrupt'; "+migration_sql(3, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_sync_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='newim_sync_migration_interrupt';")
        held.finish(error='57P01')
        equal(snapshot(db), before, 'terminated 003 leaves exact populated 002 state')
        check_catalog(db, 2)
    # Four first-time upgrades queue behind a real migration lock, then race.
    # 原始源码重试；锁屏障确保覆盖首次升级竞争，而非仅完成后的重放。
    gate = db.session("SET application_name='newim_upgrade_gate'; BEGIN; SELECT pg_advisory_xact_lock(1947620131);")
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_upgrade_gate' AND state='idle in transaction');")
    concurrent = [db.session("SET application_name='newim_upgrade_contender'; "+migration_sql(3)) for _ in range(4)]
    db.wait_sql("SELECT count(*)=4 FROM pg_stat_activity WHERE application_name='newim_upgrade_contender' AND wait_event_type='Lock';")
    gate.send('COMMIT;')
    gate.finish()
    for session in concurrent:
        session.finish()
    check_catalog(db, 3)
    after = snapshot(db)
    equal({k:after[k] for k in before if k!='migrations'},
          {k:v for k,v in before.items() if k!='migrations'}, '003 preserves all historical rows')
    for table in SYNC_TABLES:
        scalar(db, 'SELECT count(*) FROM newim.'+table+';', 0, 'migration performs no automatic backfill')
    print('PASS populated 003 failure/termination rollback, original-source restart and no implicit backfill', flush=True)


def auth_constraints(db):
    db.sql("INSERT INTO newim.im_devices VALUES ('alice','auth_phone',default) ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id) VALUES ('auth_session','alice','auth_phone') ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) "
           "VALUES ('0123456789abcdef0123456789abcdef',decode(repeat('01',32),'hex'),'auth_session',"
           "'2026-01-01 00:00:00+00','2026-01-01 01:00:00+00');")
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_auth_tokens';",
           'token_id,token_digest,session_id,created_at,expires_at,revoked_at', 'exact auth token columns')
    scalar(db, "SELECT pg_get_indexdef('newim.im_auth_tokens_session_idx'::regclass);",
           'CREATE INDEX im_auth_tokens_session_idx ON newim.im_auth_tokens USING btree (session_id, token_id)',
           'auth token session index')
    scalar(db, "SELECT coll.collname FROM pg_attribute a JOIN pg_collation coll ON coll.oid=a.attcollation "
           "WHERE a.attrelid='newim.im_auth_tokens'::regclass AND a.attname='token_id';",
           'C', 'auth token identifier collation')
    negatives = [
        ("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) VALUES ('0123456789abcdef0123456789abcdeF',decode(repeat('02',32),'hex'),'auth_session',now(),now()+interval '1 hour');", '23514'),
        ("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) VALUES ('0123456789abcdef0123456789abcde',decode(repeat('02',32),'hex'),'auth_session',now(),now()+interval '1 hour');", '23514'),
        ("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) VALUES ('fedcba9876543210fedcba9876543210',decode(repeat('02',31),'hex'),'auth_session',now(),now()+interval '1 hour');", '23514'),
        ("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) VALUES ('0123456789abcdef0123456789abcdef',decode(repeat('03',32),'hex'),'auth_session',now(),now()+interval '1 hour');", '23505'),
        ("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) VALUES ('fedcba9876543210fedcba9876543210',decode(repeat('01',32),'hex'),'auth_session',now(),now()+interval '1 hour');", '23505'),
        ("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) VALUES ('fedcba9876543210fedcba9876543210',decode(repeat('02',32),'hex'),'missing',now(),now()+interval '1 hour');", '23503'),
        ("UPDATE newim.im_auth_tokens SET expires_at=created_at WHERE token_id='0123456789abcdef0123456789abcdef';", '23514'),
        ("UPDATE newim.im_auth_tokens SET revoked_at=created_at-interval '1 second' WHERE token_id='0123456789abcdef0123456789abcdef';", '23514'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'auth constraint failures preserve state')
    print(f'PASS auth schema constraints: {len(negatives)} rejected writes', flush=True)



def account_revocation_constraints(db):
    scalar(db, "SELECT string_agg(column_name||'|'||is_nullable,',' ORDER BY ordinal_position) "
           "FROM information_schema.columns WHERE table_schema='newim' AND table_name='im_account_revocation_requests';",
           'user_id|NO,request_id|NO,reason|NO,revoked_sessions|NO,recorded_at|NO', 'exact account revocation receipt columns')
    scalar(db, "SELECT data_type FROM information_schema.columns WHERE table_schema='newim' "
           "AND table_name='im_account_revocation_requests' AND column_name='revoked_sessions';",
           'bigint', 'revocation receipt count uses BIGINT')
    db.sql("INSERT INTO newim.im_users(user_id) VALUES ('revocation_other'); "
           "INSERT INTO newim.im_devices(user_id,device_id) VALUES ('alice','revocation_device'); "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id) VALUES "
           "('reason_device','alice','revocation_device'),('reason_password','alice','revocation_device'),"
           "('reason_logout','alice','revocation_device'),('reason_block','alice','revocation_device'); "
           "INSERT INTO newim.im_session_revocation_events(user_id,device_id,session_id,revoked_at,reason) VALUES "
           "('alice','revocation_device','reason_device',clock_timestamp(),'device_limit'),"
           "('alice','revocation_device','reason_password',clock_timestamp(),'password_changed'),"
           "('alice','revocation_device','reason_logout',clock_timestamp(),'signed_out_all'),"
           "('alice','revocation_device','reason_block',clock_timestamp(),'account_blocked'); "
           "INSERT INTO newim.im_account_revocation_requests(user_id,request_id,reason,revoked_sessions) VALUES "
           "('alice','account_action','password_changed',0),"
           "('bob','other_action','account_blocked',1),"
           f"('revocation_other','account_action','signed_out_all',{MAXIMUM});")
    scalar(db, "SELECT count(*) FROM newim.im_account_revocation_requests WHERE request_id='account_action';",
           2, 'identical receipt keys are independent across accounts')
    scalar(db, "SELECT count(DISTINCT reason) FROM newim.im_session_revocation_events WHERE device_id='revocation_device';",
           4, 'legacy and account revocation event reasons coexist')
    negatives = [
        ("UPDATE newim.im_session_revocation_events SET reason='unknown' WHERE session_id='reason_logout';", '23514'),
        ("UPDATE newim.im_account_revocation_requests SET reason='device_limit' WHERE user_id='alice';", '23514'),
        ("UPDATE newim.im_account_revocation_requests SET reason='unknown' WHERE user_id='alice';", '23514'),
        ("UPDATE newim.im_account_revocation_requests SET revoked_sessions=-1 WHERE user_id='alice';", '23514'),
        ("UPDATE newim.im_account_revocation_requests SET recorded_at='infinity' WHERE user_id='alice';", '23514'),
        ("INSERT INTO newim.im_account_revocation_requests(user_id,request_id,reason,revoked_sessions) "
         "VALUES ('alice','account_action','signed_out_all',1);", '23505'),
        ("INSERT INTO newim.im_account_revocation_requests(user_id,request_id,reason,revoked_sessions) "
         "VALUES ('missing_account','account_action','signed_out_all',0);", '23503'),
        ("DELETE FROM newim.im_users WHERE user_id='revocation_other';", '23503'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'account revocation constraint failures preserve state')
    print(f'PASS account revocation schema constraints: {len(negatives)} rejected writes', flush=True)


def gateway_handshake_constraints(db):
    db.sql("INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) "
           "VALUES (repeat('d',32),decode(repeat('25',32),'hex'),'auth_session',"
           "'2026-01-01 00:00:00+00','2026-01-01 01:00:00+00');")
    db.sql("INSERT INTO newim.im_gateway_handshakes(token_id,nonce_hash,expires_at) "
           "SELECT token_id,decode(repeat('05',32),'hex'),expires_at FROM newim.im_auth_tokens "
           "WHERE session_id='auth_session';")
    scalar(db, "SELECT count(*) FROM newim.im_gateway_handshakes;", 2,
           'gateway replay identity is per token')
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_gateway_handshakes';",
           'token_id,nonce_hash,expires_at', 'exact gateway replay columns')
    scalar(db, "SELECT pg_get_indexdef('newim.im_gateway_handshakes_expiry_idx'::regclass);",
           'CREATE INDEX im_gateway_handshakes_expiry_idx ON newim.im_gateway_handshakes USING btree '
           '(expires_at, token_id, nonce_hash)', 'gateway replay expiry index')
    negatives = [
        ("INSERT INTO newim.im_gateway_handshakes SELECT * FROM newim.im_gateway_handshakes;", '23505'),
        ("UPDATE newim.im_gateway_handshakes SET nonce_hash=decode(repeat('05',31),'hex');", '23514'),
        ("UPDATE newim.im_gateway_handshakes SET expires_at='infinity';", '23514'),
        ("UPDATE newim.im_gateway_handshakes SET token_id=repeat('e',32) WHERE token_id=repeat('d',32);", '23503'),
        ("DELETE FROM newim.im_auth_tokens WHERE token_id=repeat('d',32);", '23503'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'gateway replay constraint failures preserve state')
    print(f'PASS gateway replay schema constraints: {len(negatives)} rejected writes', flush=True)


def user_profile_constraints(db):
    scalar(db, "SELECT string_agg(column_name||'|'||is_nullable,',' ORDER BY ordinal_position) "
           "FROM information_schema.columns WHERE table_schema='newim' AND table_name='im_user_profiles';",
           'user_id|NO,nickname|NO,face_url|NO,ex|NO', 'exact profile columns')
    db.sql("INSERT INTO newim.im_users(user_id) VALUES ('profile_user'); "
           "INSERT INTO newim.im_user_profiles(user_id) VALUES ('profile_user');")
    scalar(db, "SELECT nickname||'|'||face_url||'|'||ex FROM newim.im_user_profiles;", '||',
           'profile default fields are empty strings')
    db.sql("UPDATE newim.im_user_profiles "
           "SET nickname=repeat('a',128),face_url=repeat('b',2048),ex=repeat('c',4096);")
    negatives = [
        ("INSERT INTO newim.im_user_profiles(user_id) VALUES ('profile_user');", '23505'),
        ("INSERT INTO newim.im_user_profiles(user_id) VALUES ('missing');", '23503'),
        ("DELETE FROM newim.im_users WHERE user_id='profile_user';", '23503'),
        ("UPDATE newim.im_user_profiles SET nickname=NULL;", '23502'),
        ("UPDATE newim.im_user_profiles SET nickname=repeat(chr(20320),43);", '23514'),
        ("UPDATE newim.im_user_profiles SET face_url=repeat(chr(20320),683);", '23514'),
        ("UPDATE newim.im_user_profiles SET ex=repeat(chr(20320),1366);", '23514'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'profile constraint failures preserve state')
    print(f'PASS user profile schema constraints: {len(negatives)} rejected writes', flush=True)


def friend_constraints(db):
    db.sql("INSERT INTO newim.im_friend_edges(owner_id,peer_id) VALUES ('alice','bob'),('bob','alice'); "
           "INSERT INTO newim.im_friend_applications VALUES "
           "('alice','request1','bob','','pending'),('bob','request1','alice','','pending'); "
           "INSERT INTO newim.im_friend_sync_accounts VALUES ('alice',2),('bob',1); "
           "INSERT INTO newim.im_friend_sync_changes VALUES "
           "('alice',1,'application_changed','bob',jsonb_build_object('applicantId','alice','recipientId','bob')), "
           "('bob',1,'application_changed','alice',jsonb_build_object('applicantId','alice','recipientId','bob')), "
           "('alice',2,'friend_upserted','bob',jsonb_build_object('profile',jsonb_build_object('userId','bob')));")
    negatives = [
        ("INSERT INTO newim.im_friend_edges(owner_id,peer_id) VALUES ('alice','alice');", '23514'),
        ("UPDATE newim.im_friend_edges SET remark=repeat(chr(20320),171);", '23514'),
        ("INSERT INTO newim.im_friend_edges(owner_id,peer_id) VALUES ('alice','bob');", '23505'),
        ("INSERT INTO newim.im_friend_edges(owner_id,peer_id) VALUES ('alice','unknown_user');", '23503'),
        ("INSERT INTO newim.im_friend_applications VALUES ('alice','request2','bob','','pending');", '23505'),
        ("UPDATE newim.im_friend_applications SET message=repeat(chr(20320),171);", '23514'),
        ("UPDATE newim.im_friend_applications SET state='unknown';", '23514'),
        ("UPDATE newim.im_friend_sync_accounts SET latest_revision=-1;", '23514'),
        ("UPDATE newim.im_friend_sync_changes SET revision=0 WHERE owner_id='alice';", '23514'),
        ("UPDATE newim.im_friend_sync_changes SET payload=NULL WHERE owner_id='alice';", '23514'),
        ("INSERT INTO newim.im_friend_sync_changes VALUES "
         "('alice',3,'friend_removed','bob',jsonb_build_object('remark','private'));", '23514'),
        ("INSERT INTO newim.im_friend_sync_changes VALUES "
         "('alice',3,'friend_upserted','bob',jsonb_build_object('profile',jsonb_build_object('userId','alice')));", '23514'),
        ("INSERT INTO newim.im_friend_sync_changes VALUES "
         "('alice',3,'application_changed','bob',jsonb_build_object('applicantId','other','recipientId','bob'));", '23514'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'friend constraint failures preserve state')
    print(f'PASS friend schema constraints: {len(negatives)} rejected writes', flush=True)


def group_constraints(db):
    db.sql("INSERT INTO newim.im_users(user_id) VALUES ('group_applicant'); "
           "INSERT INTO newim.im_conversations(conversation_id,kind) VALUES ('managed_group','group'); "
           "INSERT INTO newim.im_groups(group_id,name) VALUES ('managed_group','Managed Group'); "
           "INSERT INTO newim.im_conversation_members(conversation_id,user_id,group_role) VALUES "
           "('managed_group','alice','owner'),('managed_group','bob','member'); "
           "INSERT INTO newim.im_group_requests(group_id,actor_id,request_id,user_id,kind,state) VALUES "
           "('managed_group','group_applicant','request1','group_applicant','join','pending'); "
           "INSERT INTO newim.im_group_sync_accounts VALUES ('alice',1); "
           "INSERT INTO newim.im_group_sync_changes VALUES "
           "('alice',1,'managed_group','group_changed',jsonb_build_object('groupId','managed_group')); "
           "UPDATE newim.im_conversation_members SET departed_at=clock_timestamp(),departed_through_seq=0 "
           "WHERE conversation_id='managed_group' AND user_id='bob';")
    scalar(db, "SELECT departed_through_seq FROM newim.im_conversation_members "
           "WHERE conversation_id='managed_group' AND user_id='bob';", 0, 'departure from an empty group has a real zero bound')
    scalar(db, "SELECT join_mode||'|'||member_limit||'|'||members_can_invite::text||'|'||"
           "history_enabled::text||'|'||muted::text FROM newim.im_groups WHERE group_id='managed_group';",
           '0|1000|true|true|false', 'initial group defaults')
    negatives = [
        ("UPDATE newim.im_conversation_members SET group_role='guest' WHERE conversation_id='managed_group';", '23514'),
        ("UPDATE newim.im_conversation_members SET group_role='owner',departed_at=NULL,departed_through_seq=NULL "
         "WHERE conversation_id='managed_group' AND user_id='bob';", '23505'),
        ("UPDATE newim.im_conversation_members SET departed_at=NULL WHERE conversation_id='managed_group' AND user_id='bob';", '23514'),
        ("UPDATE newim.im_conversation_members SET departed_through_seq=NULL "
         "WHERE conversation_id='managed_group' AND user_id='bob';", '23514'),
        ("UPDATE newim.im_conversation_members SET departed_through_seq=-1 "
         "WHERE conversation_id='managed_group' AND user_id='bob';", '23514'),
        ("UPDATE newim.im_conversation_members SET history_after_seq=1 "
         "WHERE conversation_id='managed_group' AND user_id='bob';", '23514'),
        ("UPDATE newim.im_conversation_members SET history_after_seq=-1 WHERE conversation_id='managed_group';", '23514'),
        ("UPDATE newim.im_conversation_members SET mute_until='infinity' WHERE conversation_id='managed_group';", '23514'),
        ("UPDATE newim.im_conversation_members SET history_after_seq=1 WHERE conversation_id='room';", '23514'),
        ("UPDATE newim.im_groups SET join_mode=3 WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_groups SET member_limit=1001 WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_groups SET dissolved_at='infinity' WHERE group_id='managed_group';", '23514'),
        ("INSERT INTO newim.im_groups(group_id,name) VALUES ('missing_conversation','Missing Group');", '23503'),
        ("INSERT INTO newim.im_group_requests(group_id,actor_id,request_id,user_id,kind,state) VALUES "
         "('managed_group','alice','request2','group_applicant','invite','pending');", '23505'),
        ("UPDATE newim.im_group_requests SET kind='invite' WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_group_requests SET state='accepted' WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_group_requests SET responded_at=clock_timestamp(),responded_by='alice' "
         "WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_group_sync_changes SET payload='[]'::jsonb WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_group_sync_changes SET revision=0 WHERE group_id='managed_group';", '23514'),
        ("UPDATE newim.im_group_sync_changes SET kind='unknown' WHERE group_id='managed_group';", '23514'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'group constraint failures preserve state')
    print(f'PASS group schema constraints: {len(negatives)} rejected writes', flush=True)


def media_constraints(db):
    # Additive 005 catalog, no-URL assertion and closed pending/ready state.
    db.sql("INSERT INTO newim.im_devices VALUES ('alice','media_phone',default) ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id) VALUES ('media_session','alice','media_phone') ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) "
           "VALUES ('fedcba9876543210fedcba9876543210',decode(repeat('04',32),'hex'),'media_session',"
           "'2026-01-01 00:00:00+00','2026-01-01 01:00:00+00') ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_media_assets(media_key,owner_user_id,device_id,session_id,connection_id,token_id,"
           "conversation_id,media_kind,content_type,declared_size_bytes,actual_size_bytes,sha256,upload_grant_id,"
           "upload_grant_digest,upload_expires_at,completed_at,state) VALUES "
           "('media_one','alice','media_phone','media_session','conn_media','fedcba9876543210fedcba9876543210',"
           "'room','image','image/jpeg',1,NULL,decode(repeat('ab',32),'hex'),"
           "'0123456789abcdef0123456789abcdef',decode(repeat('cd',32),'hex'),"
           "'2026-01-01 00:02:00+00',NULL,'pending');")
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_media_assets';",
           'media_key,owner_user_id,device_id,session_id,connection_id,token_id,conversation_id,'
           'media_kind,content_type,declared_size_bytes,actual_size_bytes,sha256,upload_grant_id,'
           'upload_grant_digest,upload_expires_at,completed_at,state', 'exact media asset columns')
    scalar(db, "SELECT count(*) FROM information_schema.columns WHERE table_schema='newim' "
           "AND table_name='im_media_assets' AND (column_name ILIKE '%url%' OR column_name ILIKE '%object%' "
           "OR column_name ILIKE '%public%' OR column_name ILIKE '%acl%' OR column_name ILIKE '%list%');",
           0, 'media table has no URL/object/public/list capability')
    equal(db.sql("SELECT conname||'|'||pg_get_constraintdef(oid) FROM pg_constraint "
                 "WHERE conrelid='newim.im_media_assets'::regclass AND contype='f' ORDER BY conname;").splitlines(), [
        'im_media_assets_device_fk|FOREIGN KEY (owner_user_id, device_id) REFERENCES newim.im_devices(user_id, device_id)',
        'im_media_assets_membership_fk|FOREIGN KEY (conversation_id, owner_user_id) REFERENCES newim.im_conversation_members(conversation_id, user_id)',
        'im_media_assets_session_identity_fk|FOREIGN KEY (owner_user_id, device_id, session_id) REFERENCES newim.im_sessions(user_id, device_id, session_id)',
        'im_media_assets_token_session_fk|FOREIGN KEY (token_id, session_id) REFERENCES newim.im_auth_tokens(token_id, session_id)',
    ], 'media concrete FK bindings')
    negatives = [
        ("UPDATE newim.im_media_assets SET media_key='bad/key';", '23514'),
        ("UPDATE newim.im_media_assets SET media_kind='document';", '23514'),
        ("UPDATE newim.im_media_assets SET content_type='Image/JPEG';", '23514'),
        ("UPDATE newim.im_media_assets SET content_type='image/jpeg;charset=utf-8';", '23514'),
        ("UPDATE newim.im_media_assets SET declared_size_bytes=0;", '23514'),
        ("UPDATE newim.im_media_assets SET declared_size_bytes=104857601;", '23514'),
        ("UPDATE newim.im_media_assets SET actual_size_bytes=1;", '23514'),
        ("UPDATE newim.im_media_assets SET completed_at=now();", '23514'),
        ("UPDATE newim.im_media_assets SET state='ready';", '23514'),
        ("UPDATE newim.im_media_assets SET sha256=decode(repeat('01',31),'hex');", '23514'),
        ("UPDATE newim.im_media_assets SET upload_grant_id='ABCDEF0123456789abcdef0123456789';", '23514'),
        ("UPDATE newim.im_media_assets SET upload_grant_digest=decode(repeat('01',31),'hex');", '23514'),
        ("INSERT INTO newim.im_media_assets SELECT 'media_two',owner_user_id,device_id,session_id,connection_id,token_id,conversation_id,media_kind,content_type,declared_size_bytes,actual_size_bytes,sha256,upload_grant_id,upload_grant_digest,upload_expires_at,completed_at,state FROM newim.im_media_assets;", '23505'),
        ("INSERT INTO newim.im_media_assets(media_key,owner_user_id,device_id,session_id,connection_id,token_id,conversation_id,media_kind,content_type,declared_size_bytes,sha256,upload_grant_id,upload_grant_digest,upload_expires_at,state) VALUES ('media_three','alice','media_phone','media_session','conn_media','fedcba9876543210fedcba9876543210','other','image','image/jpeg',1,decode(repeat('ab',32),'hex'),'11111111111111111111111111111111',decode(repeat('12',32),'hex'),'2026-01-01 00:02:00+00','pending');", '23503'),
        ("INSERT INTO newim.im_media_assets(media_key,owner_user_id,device_id,session_id,connection_id,token_id,conversation_id,media_kind,content_type,declared_size_bytes,sha256,upload_grant_id,upload_grant_digest,upload_expires_at,state) VALUES ('media_four','alice','media_phone','media_session','conn_media','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','room','image','image/jpeg',1,decode(repeat('ab',32),'hex'),'22222222222222222222222222222222',decode(repeat('34',32),'hex'),'2026-01-01 00:02:00+00','pending');", '23503'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'media constraint failures preserve state')
    print(f'PASS media schema constraints: {len(negatives)} rejected writes', flush=True)


def webhook_constraints(db):
    # Additive 006 catalog, revision snapshot safety and closed delivery states.
    ensure_webhook_endpoint(db)
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_outbox_events';",
           'event_id,server_msg_id,created_at,available_at,completed_at,webhook_fanout_at,webhook_fanout_error,push_fanout_at',
           'exact outbox columns with independent delivery markers')
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_webhook_endpoints';",
           'destination_id,status,active_revision,created_at,updated_at,revoked_at',
           'exact webhook endpoint columns')
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_webhook_endpoint_revisions';",
           'destination_id,revision,url,key_id,secret_nonce,secret_ciphertext,created_at',
           'exact webhook endpoint revision columns')
    scalar(db, "SELECT string_agg(column_name,',' ORDER BY ordinal_position) FROM information_schema.columns "
           "WHERE table_schema='newim' AND table_name='im_webhook_deliveries';",
           'delivery_id,event_id,destination_id,attempts,completed_at,endpoint_revision,status,next_attempt_at,'
           'lease_owner,lease_token,lease_expires_at,last_http_status,last_error_code,created_at,updated_at',
           'exact fenced webhook delivery columns')
    scalar(db, "SELECT pg_get_indexdef('newim.im_outbox_events_webhook_pending_idx'::regclass);",
           'CREATE INDEX im_outbox_events_webhook_pending_idx ON newim.im_outbox_events USING btree (created_at, event_id) WHERE (webhook_fanout_at IS NULL)',
           'dedicated webhook outbox index')
    for index in ('im_webhook_deliveries_claim_idx', 'im_webhook_deliveries_lease_idx',
                  'im_webhook_deliveries_destination_idx'):
        scalar(db, "SELECT count(*) FROM pg_indexes WHERE schemaname='newim' AND indexname='" + index + "';",
               1, 'webhook delivery index '+index)
    scalar(db, "SELECT pg_get_constraintdef(oid) FROM pg_constraint "
           "WHERE conrelid='newim.im_webhook_deliveries'::regclass AND contype='u' ORDER BY conname;",
           'UNIQUE (event_id, destination_id)', 'webhook event/destination uniqueness')
    equal(db.sql("SELECT conname||'|'||pg_get_constraintdef(oid) FROM pg_constraint "
                 "WHERE conrelid='newim.im_webhook_deliveries'::regclass AND contype='f' ORDER BY conname;").splitlines(), [
        'im_webhook_deliveries_endpoint_revision_fk|FOREIGN KEY (destination_id, endpoint_revision) REFERENCES newim.im_webhook_endpoint_revisions(destination_id, revision)',
        'im_webhook_deliveries_event_id_fkey|FOREIGN KEY (event_id) REFERENCES newim.im_outbox_events(event_id)',
    ], 'webhook delivery FK bindings')
    db.sql("INSERT INTO newim.im_webhook_endpoint_revisions(destination_id,revision,url,key_id,secret_nonce,secret_ciphertext) "
           "VALUES ('destination',2,'https://webhook.internal.test/hook-v2','webhook-key-2',"
           "decode(repeat('33',12),'hex'),decode(repeat('44',64),'hex'));")
    negatives = [
        ("UPDATE newim.im_webhook_endpoints SET status='invalid' WHERE destination_id='destination';", '23514'),
        ("UPDATE newim.im_webhook_endpoints SET status='revoked' WHERE destination_id='destination';", '23514'),
        ("UPDATE newim.im_webhook_endpoint_revisions SET key_id='bad/key' WHERE destination_id='destination' AND revision=1;", '23514'),
        ("UPDATE newim.im_webhook_endpoint_revisions SET secret_nonce=decode('00','hex') WHERE destination_id='destination' AND revision=1;", '23514'),
        ("INSERT INTO newim.im_webhook_endpoint_revisions(destination_id,revision,url,key_id,secret_nonce,secret_ciphertext) "
         "VALUES ('destination',2,'https://webhook.internal.test/duplicate','key',decode(repeat('55',12),'hex'),decode(repeat('66',64),'hex'));", '23505'),
        ("UPDATE newim.im_webhook_deliveries SET status='invalid' WHERE delivery_id='delivery';", '23514'),
        ("UPDATE newim.im_webhook_deliveries SET endpoint_revision=NULL WHERE delivery_id='delivery';", '23514'),
        ("UPDATE newim.im_webhook_deliveries SET endpoint_revision=999 WHERE delivery_id='delivery';", '23503'),
        ("UPDATE newim.im_webhook_deliveries SET status='leased' WHERE delivery_id='delivery';", '23514'),
        ("UPDATE newim.im_webhook_deliveries SET last_http_status=99 WHERE delivery_id='delivery';", '23514'),
        ("UPDATE newim.im_webhook_deliveries SET last_error_code='lowercase' WHERE delivery_id='delivery';", '23514'),
        ("INSERT INTO newim.im_webhook_deliveries(delivery_id,event_id,destination_id,endpoint_revision,status,next_attempt_at) "
         "VALUES ('duplicate_delivery','e_one','destination',1,'pending',clock_timestamp());", '23505'),
        ("DELETE FROM newim.im_webhook_endpoints WHERE destination_id='destination';", '23503'),
    ]
    before = snapshot(db)
    for sql, error in negatives:
        db.sql(sql, error=error)
    equal(snapshot(db), before, 'webhook constraint failures preserve state')
    print(f'PASS webhook schema constraints: {len(negatives)} rejected writes', flush=True)


def auth_migration_faults(db, commands):
    # Alter only an owned 004 copy; populated 001-003 bytes must survive every failure.
    marker = '-- AUTH_MIGRATION_FAULT_POINT'
    source = DB_DIR/'migrations/004_auth_sessions.sql'
    equal(source.read_text().count(marker), 1, 'unique auth migration fault injection marker')
    db.sql("INSERT INTO newim.im_devices VALUES ('alice','migration_auth_phone',default) ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id) VALUES ('migration_auth_session','alice','migration_auth_phone') ON CONFLICT DO NOTHING;")
    before = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='auth-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/source.name
        candidate.write_text(source.read_text().replace(marker, 'SELECT 1/0;', 1))
        db.sql(migration_sql(directory=directory), error='22012')
        equal(snapshot(db), before, 'failed 004 leaves exact populated 003 state')
        check_catalog(db, 3)
        candidate.write_text(source.read_text().replace(marker, 'SELECT pg_sleep(30);', 1))
        held = db.session("SET application_name='newim_auth_migration_interrupt'; "+migration_sql(directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_auth_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='newim_auth_migration_interrupt';")
        held.finish(error='57P01')
        equal(snapshot(db), before, 'terminated 004 leaves exact populated 003 state')
        check_catalog(db, 3)
    db.sql(migration_sql(4))
    check_catalog(db, 4)
    after = snapshot(db)
    equal({k:after[k] for k in before if k!='migrations'},
          {k:v for k,v in before.items() if k!='migrations'}, '004 preserves all historical rows')
    for table in AUTH_TABLES:
        scalar(db, 'SELECT count(*) FROM newim.'+table+';', 0, 'auth migration performs no implicit backfill')
    print('PASS populated 004 failure/termination rollback and original-source retry', flush=True)



def media_migration_faults(db, commands):
    # Alter only an owned 005 copy; populated 001-004 bytes must survive every failure.
    marker = '-- MEDIA_MIGRATION_FAULT_POINT'
    source = DB_DIR/'migrations/005_media_assets.sql'
    equal(source.read_text().count(marker), 1, 'unique media migration fault injection marker')
    db.sql("INSERT INTO newim.im_devices VALUES ('alice','migration_media_phone',default) ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id) VALUES ('migration_media_session','alice','migration_media_phone') ON CONFLICT DO NOTHING; "
           "INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at) "
           "VALUES ('abcdef0123456789abcdef0123456789',decode(repeat('05',32),'hex'),'migration_media_session',"
           "'2026-01-01 00:00:00+00','2026-01-01 01:00:00+00') ON CONFLICT DO NOTHING;")
    before = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='media-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/source.name
        candidate.write_text(source.read_text().replace(marker, 'SELECT 1/0;', 1))
        db.sql(migration_sql(directory=directory), error='22012')
        equal(snapshot(db), before, 'failed 005 leaves exact populated 004 state')
        check_catalog(db, 4)
        candidate.write_text(source.read_text().replace(marker, 'SELECT pg_sleep(30);', 1))
        held = db.session("SET application_name='newim_media_migration_interrupt'; "+migration_sql(directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_media_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='newim_media_migration_interrupt';")
        held.finish(error='57P01')
        equal(snapshot(db), before, 'terminated 005 leaves exact populated 004 state')
        check_catalog(db, 4)
    db.sql(migration_sql(5))
    check_catalog(db, 5)
    after = snapshot(db)
    equal({k:after[k] for k in before if k!='migrations'},
          {k:v for k,v in before.items() if k!='migrations'}, '005 preserves all historical rows')
    scalar(db, 'SELECT count(*) FROM newim.im_media_assets;', 0, 'media migration performs no implicit backfill')
    print('PASS populated 005 failure/termination rollback and original-source retry', flush=True)


def webhook_migration_faults(db, commands):
    # Alter only an owned 006 copy; populated 001-005 bytes must survive every failure.
    marker = '-- WEBHOOK_MIGRATION_FAULT_POINT'
    source = DB_DIR/'migrations/006_webhook_delivery.sql'
    equal(source.read_text().count(marker), 1, 'unique webhook migration fault injection marker')
    db.sql("INSERT INTO newim.im_webhook_deliveries(delivery_id,event_id,destination_id,attempts,completed_at) VALUES "
           "('legacy_pending','e_migration_durable','legacy_destination',2,NULL),"
           "('legacy_completed','e_migration_durable','legacy_other',3,now()-interval '1 hour');")
    legacy_before = db.sql("SELECT delivery_id||'|'||event_id||'|'||destination_id||'|'||attempts::text||'|'||"
                           "COALESCE(completed_at::text,'NULL') FROM newim.im_webhook_deliveries ORDER BY delivery_id;")
    before = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='webhook-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/source.name
        candidate.write_text(source.read_text().replace(marker, 'SELECT 1/0;', 1))
        db.sql(migration_sql(6, directory=directory), error='22012')
        equal(snapshot(db), before, 'failed 006 leaves exact populated 005 state')
        check_catalog(db, 5)
        candidate.write_text(source.read_text().replace(marker, 'SELECT pg_sleep(30);', 1))
        held = db.session("SET application_name='newim_webhook_migration_interrupt'; "+migration_sql(6, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_webhook_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='newim_webhook_migration_interrupt';")
        held.finish(error='57P01')
        equal(snapshot(db), before, 'terminated 006 leaves exact populated 005 state')
        check_catalog(db, 5)
    db.sql(migration_sql(6))
    check_catalog(db, 6)
    scalar(db, "SELECT count(*) FROM newim.im_outbox_events WHERE webhook_fanout_at IS NOT NULL;",
           1, '006 cuts over every pre-existing outbox event')
    equal(db.sql("SELECT delivery_id||'|'||event_id||'|'||destination_id||'|'||attempts::text||'|'||"
                 "COALESCE(completed_at::text,'NULL') FROM newim.im_webhook_deliveries ORDER BY delivery_id;"),
          legacy_before, '006 preserves legacy delivery identity, attempts and completion')
    scalar(db, "SELECT count(*) FROM newim.im_webhook_deliveries WHERE delivery_id IN ('legacy_pending','legacy_completed') "
           "AND status='dead_letter' AND endpoint_revision IS NULL AND next_attempt_at IS NULL;",
           2, '006 marks all existing deliveries as dead-letter legacy rows')
    scalar(db, "SELECT count(*) FROM newim.im_webhook_deliveries WHERE created_at IS NULL OR updated_at IS NULL;",
           0, '006 gives every delivery bounded audit timestamps')
    scalar(db, "SELECT count(*) FROM newim.im_webhook_endpoints;", 0, '006 performs no endpoint backfill')
    db.sql(persist('migration_webhook_post'))
    scalar(db, "SELECT count(*) FROM newim.im_outbox_events WHERE event_id='e_migration_webhook_post' AND webhook_fanout_at IS NULL;",
           1, 'post-006 outbox events remain pending for webhook fan-out')
    print('PASS populated 006 failure/termination rollback, legacy dead-letter cutover and original-source retry', flush=True)


def direct_policy_migration(db):
    # The three added fields change the record shape. Compare the original
    # conversation columns and verify every other historical table exactly.
    conversation_hash = ("SELECT md5(string_agg(ROW(conversation_id,last_seq,latest_server_msg_id)::text,"
                         " E'\\n' ORDER BY conversation_id)) FROM newim.im_conversations;")
    original_conversations = db.sql(conversation_hash)
    historical = snapshot(db)
    db.sql(migration_sql(7))
    check_catalog(db, 7)
    upgraded = snapshot(db)
    compare = set(historical) - {'im_conversations', 'migrations'}
    equal({key: upgraded[key] for key in compare}, {key: historical[key] for key in compare},
          '007 preserves every pre-existing message, member and related row')
    equal(db.sql(conversation_hash), original_conversations, '007 preserves original conversation columns')
    scalar(db, "SELECT count(*) FROM newim.im_conversations WHERE kind IS NOT NULL "
           "OR direct_user_low IS NOT NULL OR direct_user_high IS NOT NULL;", 0, '007 does not guess legacy classification')
    print('PASS populated 007 preserves historical data and leaves classification unassigned', flush=True)


def device_admission_migration(db):
    original_projection = (
        "SELECT md5(string_agg(ROW(user_id,device_id,created_at)::text,E'\\n' ORDER BY user_id,device_id)) "
        "FROM newim.im_devices;",
        "SELECT md5(string_agg(ROW(session_id,user_id,device_id,created_at,revoked_at)::text,E'\\n' ORDER BY session_id)) "
        "FROM newim.im_sessions;",
    )
    identity_hashes = [db.sql(query) for query in original_projection]
    historical = snapshot(db)
    db.sql(migration_sql(8))
    check_catalog(db, 8)
    upgraded = snapshot(db)
    compare = set(historical) - {'im_devices', 'im_sessions', 'migrations'}
    equal({key: upgraded[key] for key in compare}, {key: historical[key] for key in compare},
          '008 preserves every pre-existing token and related row')
    equal([db.sql(query) for query in original_projection], identity_hashes, '008 preserves original devices and sessions')
    scalar(db, "SELECT count(*) FROM newim.im_devices WHERE platform IS NOT NULL OR last_active_at IS NOT NULL;",
           0, '008 leaves legacy device platform and activity unassigned')
    scalar(db, "SELECT count(*) FROM newim.im_sessions WHERE admitted_at IS NOT NULL;",
           0, '008 does not admit historical sessions')
    scalar(db, "SELECT count(*) FROM newim.im_session_revocation_events;", 0, '008 does not invent revocations')
    print('PASS populated 008 preserves historical device, session and token data', flush=True)


def gateway_handshake_migration(db):
    historical = snapshot(db)
    db.sql(migration_sql(9))
    check_catalog(db, 9)
    upgraded = snapshot(db)
    equal({k: v for k, v in upgraded.items() if k not in {'migrations', 'im_gateway_handshakes'}},
          {k: v for k, v in historical.items() if k != 'migrations'}, '009 preserves all historical rows')
    scalar(db, "SELECT count(*) FROM newim.im_gateway_handshakes;", 0,
           '009 creates no unverified replay records')
    print('PASS populated 009 preserves historical data and leaves replay storage empty', flush=True)


def user_profile_migration(db):
    historical = snapshot(db)
    db.sql(migration_sql(10))
    check_catalog(db, 10)
    upgraded = snapshot(db)
    equal({k: v for k, v in upgraded.items() if k not in {'migrations', 'im_user_profiles'}},
          {k: v for k, v in historical.items() if k != 'migrations'}, '010 preserves all historical rows')
    scalar(db, "SELECT count(*) FROM newim.im_user_profiles;", 0, '010 leaves historical profiles unset')
    print('PASS populated 010 preserves historical users, devices, sessions and tokens', flush=True)


def friend_migration(db):
    db.sql("INSERT INTO newim.im_user_profiles(user_id,nickname) VALUES ('bob','Existing Profile'); "
           "INSERT INTO newim.im_blocks(user_id,blocked_user_id) VALUES ('alice','bob');")
    historical = snapshot(db)
    db.sql(migration_sql(11))
    check_catalog(db, 11)
    upgraded = snapshot(db)
    equal({k: v for k, v in upgraded.items() if k not in FRIEND_TABLES | {'migrations'}},
          {k: v for k, v in historical.items() if k != 'migrations'}, '011 preserves all historical rows')
    for table in sorted(FRIEND_TABLES):
        scalar(db, f"SELECT count(*) FROM newim.{table};", 0, '011 leaves '+table+' empty')
    print('PASS populated 011 preserves users, profiles, conversations and directional blocks', flush=True)


def group_migration(db):
    db.sql("UPDATE newim.im_conversations SET kind='group' WHERE conversation_id='room'; "
           "INSERT INTO newim.im_conversations(conversation_id,kind,direct_user_low,direct_user_high) "
           "VALUES ('migration_direct','direct','alice','bob'); "
           "INSERT INTO newim.im_conversation_members VALUES ('migration_direct','alice'),('migration_direct','bob'); "
           "INSERT INTO newim.im_read_states VALUES ('room','alice',1),('migration_direct','bob',0); "
           "INSERT INTO newim.im_media_assets(media_key,owner_user_id,device_id,session_id,connection_id,token_id,"
           "conversation_id,media_kind,content_type,declared_size_bytes,sha256,upload_grant_id,"
           "upload_grant_digest,upload_expires_at,state) VALUES "
           "('migration_existing_asset','alice','migration_media_phone','migration_media_session','old_connection',"
           "'abcdef0123456789abcdef0123456789','room','image','image/png',8,decode(repeat('a1',32),'hex'),"
           "repeat('b',32),decode(repeat('a2',32),'hex'),'2026-01-01 00:30:00+00','pending');")
    member_projection = ("SELECT md5(string_agg(ROW(conversation_id,user_id)::text,E'\\n' "
                         "ORDER BY conversation_id,user_id)) FROM newim.im_conversation_members;")
    members = db.sql(member_projection)
    historical = snapshot(db)
    db.sql(migration_sql(12))
    check_catalog(db, 12)
    upgraded = snapshot(db)
    changes = GROUP_TABLES | {'migrations', 'im_conversation_members'}
    equal({k: v for k, v in upgraded.items() if k not in changes},
          {k: v for k, v in historical.items() if k not in changes}, '012 preserves conversations, media, read states and other rows')
    equal(db.sql(member_projection), members, '012 preserves historical membership identities and count')
    scalar(db, "SELECT count(*) FROM newim.im_conversation_members WHERE group_role IS NOT NULL OR mute_until IS NOT NULL "
           "OR history_after_seq<>0 OR departed_at IS NOT NULL OR departed_through_seq IS NOT NULL;",
           0, '012 leaves all historical membership roles and bounds at legacy defaults')
    for table in sorted(GROUP_TABLES):
        scalar(db, f"SELECT count(*) FROM newim.{table};", 0, '012 leaves '+table+' empty')
    print('PASS populated 012 preserves group/direct membership, historical messages, media and reads', flush=True)


def account_revocation_migration(db, commands):
    db.sql("INSERT INTO newim.im_devices(user_id,device_id) VALUES ('alice','migration_limited_device'); "
           "INSERT INTO newim.im_sessions(session_id,user_id,device_id,created_at,revoked_at) VALUES "
           "('migration_limited_session','alice','migration_limited_device','2026-01-01 00:00:00+00','2026-01-01 00:30:00+00'); "
           "INSERT INTO newim.im_auth_tokens(token_id,token_digest,session_id,created_at,expires_at,revoked_at) VALUES "
           "(repeat('c',32),decode(repeat('c3',32),'hex'),'migration_limited_session',"
           "'2026-01-01 00:00:00+00','2026-01-01 01:00:00+00','2026-01-01 00:30:00+00'); "
           "INSERT INTO newim.im_session_revocation_events(user_id,device_id,session_id,revoked_at,reason) VALUES "
           "('alice','migration_limited_device','migration_limited_session','2026-01-01 00:30:00+00','device_limit');")
    sequence_sql = "SELECT last_value||'|'||is_called FROM newim.im_session_revocation_events_event_id_seq;"
    historical_sequence = db.sql(sequence_sql)
    historical = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='account-revocation-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'013_account_revocation.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(13, directory=directory), error='22012')
        check_catalog(db, 12)
        equal(snapshot(db), historical, 'failed 013 preserves exact populated 012 rows')
        db.sql("UPDATE newim.im_session_revocation_events SET reason='password_changed' "
               "WHERE session_id='migration_limited_session';", error='23514')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_account_revocation_migration_interrupt'; "+
                          migration_sql(13, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_account_revocation_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_account_revocation_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 12)
        equal(snapshot(db), historical, 'terminated 013 preserves exact populated 012 rows')
    db.sql(migration_sql(13))
    check_catalog(db, 13)
    upgraded = snapshot(db)
    equal({k: v for k, v in upgraded.items() if k not in ACCOUNT_REVOCATION_TABLES | {'migrations'}},
          {k: v for k, v in historical.items() if k != 'migrations'}, '013 preserves existing auth events and all old rows')
    equal(db.sql(sequence_sql), historical_sequence, '013 preserves the existing event sequence and call state')
    scalar(db, "SELECT count(*) FROM newim.im_account_revocation_requests;", 0, '013 does not invent historical receipts')
    print('PASS populated 013 preserves device revocations and previous data after failure and termination', flush=True)


def source_projection_migration(db, commands):
    db.sql("INSERT INTO newim.im_conversation_sync_accounts(user_id,epoch,last_change_seq,min_valid_seq) "
           "VALUES ('alice',2,1,1); "
           "INSERT INTO newim.im_conversation_sync_keys(user_id,conversation_id,first_change_seq) VALUES ('alice','room',1); "
           "INSERT INTO newim.im_conversation_sync_changes(user_id,change_seq,conversation_id,kind,latest_seq,latest_server_msg_id) "
           "VALUES ('alice',1,'room','upsert',1,'legacy');")
    historical = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='source-projection-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'014_conversation_projection_sources.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(14, directory=directory), error='22012')
        check_catalog(db, 13)
        equal(snapshot(db), historical, 'failed 014 preserves exact populated 013 rows')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_source_projection_migration_interrupt'; " +
                          migration_sql(14, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_source_projection_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_source_projection_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 13)
        equal(snapshot(db), historical, 'terminated 014 preserves exact populated 013 rows')
    db.sql(migration_sql(14))
    check_catalog(db, 14)
    upgraded = snapshot(db)
    changed_tables = {'im_conversation_sync_accounts', 'migrations'}
    equal({k: v for k, v in upgraded.items() if k not in changed_tables},
          {k: v for k, v in historical.items() if k not in changed_tables}, '014 preserves existing projection history and other rows')
    scalar(db, "SELECT user_id||'|'||epoch||'|'||last_change_seq||'|'||min_valid_seq||'|'||"
           "source_ready::text||'|'||(source_after_key IS NULL)::text FROM newim.im_conversation_sync_accounts;",
           'alice|2|1|1|false|true', '014 preserves the existing head without marking it ready')
    print('PASS populated 014 failure/termination rollback and existing projection history', flush=True)


def read_watermark_migration(db, commands):
    db.sql("INSERT INTO newim.im_read_states(conversation_id,user_id,read_seq) "
           f"VALUES ('room','bob',{MAXIMUM});")
    scalar(db, "SELECT read_seq>last_seq FROM newim.im_read_states JOIN newim.im_conversations USING(conversation_id) "
           "WHERE conversation_id='room' AND user_id='bob';",
           't', 'legacy watermark above the conversation head')
    watermark_sql = "SELECT conversation_id,user_id,read_seq FROM newim.im_read_states ORDER BY conversation_id,user_id;"
    keys_sql = ("SELECT oid,conindid,conname,pg_get_constraintdef(oid) FROM pg_constraint "
                "WHERE conrelid='newim.im_read_states'::regclass AND contype IN ('p','f') ORDER BY conname;")
    historical = snapshot(db)
    watermarks = db.sql(watermark_sql)
    keys = db.sql(keys_sql)
    with tempfile.TemporaryDirectory(prefix='read-watermark-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'015_read_watermark.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(15, directory=directory), error='22012')
        check_catalog(db, 14)
        equal(snapshot(db), historical, 'failed 015 preserves exact populated 014 rows')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_read_watermark_migration_interrupt'; " +
                          migration_sql(15, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_read_watermark_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_read_watermark_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 14)
        equal(snapshot(db), historical, 'terminated 015 preserves exact populated 014 rows')
    db.sql(migration_sql(15))
    check_catalog(db, 15)
    upgraded = snapshot(db)
    changed_tables = {'im_read_states', 'migrations'}
    equal({k: v for k, v in upgraded.items() if k not in changed_tables},
          {k: v for k, v in historical.items() if k not in changed_tables}, '015 preserves every other table')
    equal(db.sql(watermark_sql), watermarks, '015 preserves all prior watermark values')
    equal(db.sql(keys_sql), keys, '015 preserves existing read state primary key and membership reference')
    scalar(db, "SELECT count(*) FROM newim.im_read_states WHERE updated_at IS NOT NULL;",
           0, '015 does not fabricate timestamps')
    db.sql("INSERT INTO newim.im_read_states(conversation_id,user_id,read_seq) VALUES ('room','bob',0);",
           error='23505')
    print('PASS populated 015 failure/termination rollback and existing read watermarks, timestamps and keys', flush=True)


def stranger_message_index_migration(db, commands):
    db.sql(persist('stranger_legacy_reply', sender='bob'))
    historical = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='stranger-message-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'016_stranger_message_index.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(16, directory=directory), error='22012')
        check_catalog(db, 15)
        equal(snapshot(db), historical, 'failed 016 preserves exact populated 015 rows')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_stranger_message_migration_interrupt'; " +
                          migration_sql(16, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_stranger_message_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_stranger_message_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 15)
        equal(snapshot(db), historical, 'terminated 016 preserves exact populated 015 rows')
    db.sql(migration_sql(16))
    check_catalog(db, 16)
    upgraded = snapshot(db)
    equal({k: v for k, v in upgraded.items() if k != 'migrations'},
          {k: v for k, v in historical.items() if k != 'migrations'}, '016 preserves every application row')
    print('PASS populated 016 failure/termination rollback, exact sender index and original rows', flush=True)


def conversation_read_sync_migration(db, commands):
    db.sql("INSERT INTO newim.im_conversation_sync_accounts(user_id,epoch,last_change_seq,min_valid_seq,source_after_key) "
           "VALUES ('bob',3,2,1,'room'); "
           "INSERT INTO newim.im_conversation_sync_keys(user_id,conversation_id,first_change_seq) VALUES ('bob','other',1); "
           "INSERT INTO newim.im_conversation_sync_changes(user_id,change_seq,conversation_id,kind,latest_seq,latest_server_msg_id) "
           "VALUES ('bob',1,'other','upsert',0,NULL),('bob',2,'other','remove',NULL,NULL);")
    legacy_accounts = "SELECT to_jsonb(a)-'read_state_epoch' FROM newim.im_conversation_sync_accounts a ORDER BY user_id;"
    legacy_changes = "SELECT to_jsonb(c)-'last_read_seq' FROM newim.im_conversation_sync_changes c ORDER BY user_id,change_seq;"
    historical = snapshot(db)
    accounts = db.sql(legacy_accounts)
    changes = db.sql(legacy_changes)
    with tempfile.TemporaryDirectory(prefix='conversation-read-sync-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'017_conversation_read_sync.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(17, directory=directory), error='22012')
        check_catalog(db, 16)
        equal(snapshot(db), historical, 'failed 017 preserves populated 016 rows')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_conversation_read_sync_migration_interrupt'; " +
                          migration_sql(17, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_conversation_read_sync_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_conversation_read_sync_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 16)
        equal(snapshot(db), historical, 'terminated 017 preserves populated 016 rows')
    db.sql(migration_sql(17))
    check_catalog(db, 17)
    upgraded = snapshot(db)
    changed_tables = {'im_conversation_sync_accounts', 'im_conversation_sync_changes', 'migrations'}
    equal({k: v for k, v in upgraded.items() if k not in changed_tables},
          {k: v for k, v in historical.items() if k not in changed_tables}, '017 preserves every other table')
    equal(db.sql(legacy_accounts), accounts, '017 preserves epochs, readiness and backfill progress')
    equal(db.sql(legacy_changes), changes, '017 preserves historical upserts and tombstones')
    scalar(db, "SELECT count(*) FROM newim.im_conversation_sync_accounts WHERE read_state_epoch IS NOT NULL;",
           0, '017 does not mark old accounts ready for read sync')
    scalar(db, "SELECT count(*) FROM newim.im_conversation_sync_changes WHERE last_read_seq IS NOT NULL;",
           0, '017 does not fill historical read sequences')
    print('PASS populated 017 failure/termination rollback and immutable projection history', flush=True)


def conversation_account_settings_migration(db, commands):
    legacy_changes = ("SELECT to_jsonb(c)-ARRAY['settings_version','settings_pinned','settings_muted','settings_draft',"
                      "'settings_clear_through_seq'] FROM newim.im_conversation_sync_changes c ORDER BY user_id,change_seq;")
    historical = snapshot(db)
    changes = db.sql(legacy_changes)
    with tempfile.TemporaryDirectory(prefix='conversation-account-settings-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'018_conversation_account_settings.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(18, directory=directory), error='22012')
        check_catalog(db, 17)
        equal(snapshot(db), historical, 'failed 018 preserves populated 017 rows')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_conversation_account_settings_migration_interrupt'; " +
                          migration_sql(18, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_conversation_account_settings_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_conversation_account_settings_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 17)
        equal(snapshot(db), historical, 'terminated 018 preserves populated 017 rows')
    db.sql(migration_sql(18))
    check_catalog(db, 18)
    upgraded = snapshot(db)
    changed_tables = CONVERSATION_ACCOUNT_TABLES | {'im_conversation_sync_changes', 'migrations'}
    equal({k: v for k, v in upgraded.items() if k not in changed_tables},
          {k: v for k, v in historical.items() if k not in changed_tables}, '018 preserves every other table')
    equal(db.sql(legacy_changes), changes, '018 preserves historical revisions and read positions')
    scalar(db, "SELECT count(*) FROM newim.im_conversation_account_settings;",
           0, '018 does not invent account settings')
    scalar(db, "SELECT count(*) FROM newim.im_conversation_sync_changes WHERE settings_version IS NOT NULL;",
           0, '018 does not invent historical settings snapshots')
    db.sql("INSERT INTO newim.im_conversation_account_settings(conversation_id,user_id,version,pinned) "
           "VALUES ('room','alice',1,true);")
    print('PASS populated 018 failure/termination rollback and unchanged settings history', flush=True)


def webhook_management_migration(db, commands):
    ensure_webhook_endpoint(db)
    history = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='webhook-management-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'019_webhook_management.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(19, directory=directory), error='22012')
        check_catalog(db, 18)
        equal(snapshot(db), history, 'failed 019 preserves populated 018')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_webhook_management_migration_interrupt'; " +
                          migration_sql(19, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_webhook_management_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_webhook_management_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 18)
        equal(snapshot(db), history, 'terminated 019 preserves populated 018')
    db.sql(migration_sql(19))
    check_catalog(db, 19)
    added = WEBHOOK_MANAGEMENT_TABLES | {'migrations'}
    equal({k: v for k, v in snapshot(db).items() if k not in added},
          {k: v for k, v in history.items() if k not in added}, '019 preserves historical endpoint and delivery rows')
    scalar(db, 'SELECT count(*) FROM newim.im_webhook_management_audit;', 0, '019 starts with empty audit')
    insert = ('INSERT INTO newim.im_webhook_management_audit(action,request_id,destination_id,revision) VALUES ')
    db.sql(insert+"('create','management_create','destination',1);")
    db.sql(insert+"('bad','management_bad_action','destination',1);", error='23514')
    db.sql(insert+"('replay','management_missing_delivery','destination',1);", error='23514')
    db.sql(insert+"('update','management_unknown_revision','destination',2147483647);", error='23503')
    print('PASS populated 019 failure/termination rollback and webhook audit constraints', flush=True)


def actor_type_migration(db, commands):
    historical = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='actor-type-migration-copy-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory/path.name).write_bytes(path.read_bytes())
        candidate = directory/'020_message_actor_kind.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(20, directory=directory), error='22012')
        check_catalog(db, 19)
        equal(snapshot(db), historical, 'failed 020 preserves populated 019')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        held = db.session("SET application_name='newim_actor_type_migration_interrupt'; " +
                          migration_sql(20, directory=directory))
        db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name="
                    "'newim_actor_type_migration_interrupt' AND wait_event='PgSleep');")
        db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
               "WHERE application_name='newim_actor_type_migration_interrupt';")
        held.finish(error='57P01')
        check_catalog(db, 19)
        equal(snapshot(db), historical, 'terminated 020 preserves populated 019')
    db.sql(migration_sql(20))
    check_catalog(db, 20)
    added = ACTOR_TYPE_TABLES | {'migrations'}
    equal({k: v for k, v in snapshot(db).items() if k not in added},
          {k: v for k, v in historical.items() if k not in added}, '020 preserves all historical accounts and messages')
    scalar(db, 'SELECT count(*) FROM newim.im_user_actor_types;', 0, 'legacy account types use the absent default')
    db.sql("INSERT INTO newim.im_users(user_id) VALUES ('fixture_actor_bot');")
    insert = 'INSERT INTO newim.im_user_actor_types(user_id,actor_type) VALUES '
    db.sql(insert+"('fixture_actor_bot','BOT');")
    db.sql(insert+"('fixture_actor_bot','SYSTEM');", error='23505')
    db.sql(insert+"('fixture_actor_missing','AI_AGENT');", error='23503')
    db.sql(insert+"('alice','HUMAN');", error='23514')
    db.sql(insert+"('alice','ADMIN');", error='23514')
    print('PASS populated 020 failure/termination rollback and actor types', flush=True)


def message_visibility_migration(db, commands):
    projection = (
        "SELECT md5(COALESCE(string_agg(row_state,'|' ORDER BY row_state),'')) "
        "FROM (SELECT (to_jsonb(change)-'unread_count'-'visibility_revision')::text AS row_state "
        "FROM newim.im_conversation_sync_changes change) legacy;"
    )
    historical = snapshot(db)
    original_projection = db.sql(projection)
    with tempfile.TemporaryDirectory(prefix='message-visibility-migration-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory / path.name).write_bytes(path.read_bytes())
        candidate = directory / '021_message_visibility.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(21, directory=directory), error='22012')
        check_catalog(db, 20)
        equal(snapshot(db), historical, 'failed 021 preserves populated 020')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        name = 'newim_message_visibility_migration_interrupt'
        held = db.session(f"SET application_name='{name}'; " + migration_sql(21, directory=directory))
        db.wait_sql(f"SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='{name}' "
                    "AND wait_event='PgSleep');")
        db.sql(f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='{name}';")
        held.finish(error='57P01')
        check_catalog(db, 20)
        equal(snapshot(db), historical, 'terminated 021 preserves populated 020')
    db.sql(migration_sql(21))
    check_catalog(db, 21)
    changed = MESSAGE_VISIBILITY_TABLES | {'migrations', 'im_conversation_sync_changes'}
    equal({table: digest for table, digest in snapshot(db).items() if table not in changed},
          {table: digest for table, digest in historical.items() if table not in changed},
          '021 preserves historical messages, read states and delivery rows')
    equal(db.sql(projection), original_projection, '021 preserves previous projection revisions')
    scalar(db, "SELECT count(*) FROM newim.im_conversation_sync_changes "
               "WHERE unread_count IS NOT NULL OR visibility_revision IS NOT NULL;", 0,
           '021 introduces optional projection fields without backfilling historical rows')
    print('PASS populated 021 failure/termination rollback and additive visibility ledger', flush=True)


def offline_push_migration(db, commands):
    db.sql(
        "INSERT INTO newim.im_devices(user_id,device_id) VALUES ('alice','legacy_push_device'); "
        "INSERT INTO newim.im_push_tokens(user_id,device_id,provider,token_ciphertext) "
        "VALUES ('alice','legacy_push_device','apns',decode('0102','hex'));"
    )
    historical = snapshot(db)
    with tempfile.TemporaryDirectory(prefix='offline-push-migration-', dir=commands.directory) as owned:
        directory = Path(owned)
        for path in source_migrations():
            (directory / path.name).write_bytes(path.read_bytes())
        candidate = directory / '022_offline_push.sql'
        original = candidate.read_text()
        candidate.write_text(original + "\nSELECT 1/0;\n")
        db.sql(migration_sql(22, directory=directory), error='22012')
        check_catalog(db, 21)
        equal(snapshot(db), historical, 'failed 022 preserves populated 021')
        candidate.write_text(original + "\nSELECT pg_sleep(30);\n")
        name = 'newim_push_migration_interrupt'
        held = db.session(f"SET application_name='{name}'; " + migration_sql(22, directory=directory))
        db.wait_sql(f"SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='{name}' "
                    "AND wait_event='PgSleep');")
        db.sql(f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='{name}';")
        held.finish(error='57P01')
        check_catalog(db, 21)
        equal(snapshot(db), historical, 'terminated 022 preserves populated 021')
    db.sql(migration_sql(22))
    check_catalog(db, 22)
    changed = PUSH_TABLES | {'migrations', 'im_push_tokens', 'im_outbox_events'}
    equal({k:v for k,v in snapshot(db).items() if k not in changed},
          {k:v for k,v in historical.items() if k not in changed}, '022 preserves historical message state')
    scalar(db, "SELECT count(*) FROM newim.im_push_tokens WHERE device_id='legacy_push_device' "
               "AND token_ciphertext=decode('0102','hex') AND registration_version IS NULL;",
           1, '022 keeps legacy ciphertext outside the versioned registration path')
    scalar(db, "SELECT count(*) FROM newim.im_push_state;", 0, '022 does not schedule old events')
    scalar(db, "SELECT count(*) FROM newim.im_outbox_events WHERE push_fanout_at IS NOT NULL;",
           0, '022 preserves historical outbox pending markers')
    print('PASS populated 022 failure/termination rollback and offline push state', flush=True)


def migrations(db, commands):
    head = len(source_migrations())
    db.sql(migration_sql(1))
    check_catalog(db, 1)
    seed(db)
    db.sql("INSERT INTO newim.im_messages VALUES ('legacy','alice','legacy','room',1,1,1,'text',10,convert_to('{}','UTF8')); "
           "UPDATE newim.im_conversations SET last_seq=1,latest_server_msg_id='legacy' WHERE conversation_id='room';")
    before = snapshot(db)
    db.sql(migration_sql(2))
    check_catalog(db, 2)
    after = snapshot(db)
    equal({k:after[k] for k in before if k!='migrations'}, {k:v for k,v in before.items() if k!='migrations'}, 'historical 001 to 002 preserves populated rows and payload')
    db.sql("UPDATE newim.im_messages SET conversation_seq=-1;", error='23514')
    db.sql("UPDATE newim.im_conversations SET latest_server_msg_id='legacy' WHERE conversation_id='other';", error='23503')
    db.sql(persist('migration_durable'))
    sync_migration_faults(db, commands)
    auth_migration_faults(db, commands)
    media_migration_faults(db, commands)
    webhook_migration_faults(db, commands)
    direct_policy_migration(db)
    device_admission_migration(db)
    gateway_handshake_migration(db)
    user_profile_migration(db)
    friend_migration(db)
    group_migration(db)
    account_revocation_migration(db, commands)
    source_projection_migration(db, commands)
    read_watermark_migration(db, commands)
    stranger_message_index_migration(db, commands)
    conversation_read_sync_migration(db, commands)
    conversation_account_settings_migration(db, commands)
    webhook_management_migration(db, commands)
    actor_type_migration(db, commands)
    message_visibility_migration(db, commands)
    offline_push_migration(db, commands)
    before = snapshot(db)
    db.sql(migration_sql(23))
    check_ledger(db, 23)
    after = snapshot(db)
    equal({table: digest for table, digest in after.items() if table != 'migrations'},
          {table: digest for table, digest in before.items() if table != 'migrations'},
          '023 preserves populated push state')
    print('PASS populated 023 preserves application rows and records the migration', flush=True)
    before = after
    db.sql(migration_sql(24))
    check_catalog(db, 24)
    after = snapshot(db)
    equal({k: v for k, v in after.items() if k not in ('migrations', 'im_account_cancellations')},
          {k: v for k, v in before.items() if k != 'migrations'}, '024 preserves populated accounts')
    scalar(db, "SELECT count(*) FROM newim.im_account_cancellations;", 0, '024 starts with no requests')
    db.sql("INSERT INTO newim.im_account_cancellations VALUES ('alice','first',now(),NULL);")
    db.sql("INSERT INTO newim.im_account_cancellations VALUES ('alice','second',now(),NULL);", error='23505')
    for offset in ('-1 second', '720 hours'):
        db.sql(f"UPDATE newim.im_account_cancellations SET withdrawn_at=requested_at+interval '{offset}';",
               error='23514')
    db.sql("UPDATE newim.im_account_cancellations SET withdrawn_at=requested_at+interval '719 hours';"
           "INSERT INTO newim.im_account_cancellations VALUES ('alice','second',now(),NULL);")
    after = snapshot(db)
    print('PASS populated 024 preserves prior rows and enforces withdrawal constraints', flush=True)
    before = after
    db.sql(migration_sql(25))
    check_catalog(db, 25)
    after = snapshot(db)
    equal({k: after[k] for k in before if k != 'migrations'},
          {k: v for k, v in before.items() if k != 'migrations'}, '025 preserves cancellation receipts')
    for table in ('im_retention_rules', 'im_retention_holds', 'im_account_private_cleanup'):
        scalar(db, f"SELECT count(*) FROM newim.{table};", 0, '025 starts without implicit policy or receipts')
    for rule in ("'unknown',1", "'all',1", "'media',0", "'message',-1", "'recall_audit',9223372037"):
        db.sql(f"INSERT INTO newim.im_retention_rules VALUES ({rule});", error='23514')
    db.sql("INSERT INTO newim.im_retention_holds VALUES ('alice','case_one','unknown');", error='23514')
    db.sql("INSERT INTO newim.im_account_private_cleanup(user_id,request_id) VALUES ('alice','absent');",
           error='23503')
    db.sql("INSERT INTO newim.im_retention_rules VALUES ('media',86400);"
           "INSERT INTO newim.im_retention_holds VALUES ('alice','case_one','all');")
    after = snapshot(db)
    print('PASS populated 025 preserves existing requests and validates retention rules', flush=True)
    before = after
    db.sql(migration_sql(26))
    check_catalog(db, 26)
    after = snapshot(db)
    equal({k: after[k] for k in before if k != 'migrations'},
          {k: v for k, v in before.items() if k != 'migrations'}, '026 preserves assets and retention')
    scalar(db, "SELECT count(*) FROM newim.im_media_disposals;", 0, '026 starts without receipts')
    db.sql("INSERT INTO newim.im_media_disposals(media_key,user_id,request_id) VALUES ('asset','alice','absent');",
           error='23503')
    print('PASS populated 026 preserves existing assets and retention policy', flush=True)
    before = after
    db.sql(migration_sql(27))
    check_catalog(db, 27)
    after = snapshot(db)
    equal({k: after[k] for k in before if k != 'migrations'},
          {k: v for k, v in before.items() if k != 'migrations'}, '027 preserves uploads and disposal receipts')
    scalar(db, "SELECT count(*) FROM newim.im_shared_media;", 0, '027 does not infer sharing')
    db.sql("INSERT INTO newim.im_shared_media VALUES ('asset','absent','absent',1,decode(repeat('01',32),'hex'));",
           error='23503')
    print('PASS populated 027 preserves existing grants and rejects unbound downloads', flush=True)
    db.sql(migration_sql())
    equal(snapshot(db), after, 'head replay stable')
    concurrent = [db.session(migration_sql()) for _ in range(4)]
    for session in concurrent:
        session.finish()
    equal(snapshot(db), after, 'competing head migration replay')
    check_catalog(db)
    # Check every applied checksum, including the latest migration.
    for version, path in enumerate(source_migrations(), 1):
        original = hashlib.sha256(path.read_bytes()).hexdigest()
        db.sql(f"UPDATE newim_meta.migrations SET sha256=repeat('0',64) WHERE version={version};")
        db.sql(migration_sql(), error='NM002')
        db.sql(f"UPDATE newim_meta.migrations SET sha256='{original}' WHERE version={version};")
    future = head+1
    db.sql(f"INSERT INTO newim_meta.migrations VALUES ({future},repeat('0',64),default);")
    db.sql(migration_sql(), error='NM001')
    db.sql(f'DELETE FROM newim_meta.migrations WHERE version={future};')
    db.sql('DELETE FROM newim_meta.migrations WHERE version=1;')
    db.sql(migration_sql(), error='NM003')
    original = hashlib.sha256(source_migrations()[0].read_bytes()).hexdigest()
    db.sql(f"INSERT INTO newim_meta.migrations VALUES (1,'{original}',now());")
    check_catalog(db)
    # Preserve 002 injection coverage on a fresh atomic install.
    db.sql('CREATE DATABASE migration_failure;')
    failure_marker = 'CREATE TABLE newim.im_outbox_events'
    equal(migration_sql().count(failure_marker), 1, 'unique durability failure injection marker')
    failing = migration_sql().replace(failure_marker, "SELECT 1/0;\n"+failure_marker, 1)
    db.sql(failing, database='migration_failure', error='22012')
    equal(db.sql("SELECT count(*) FROM pg_namespace WHERE nspname IN ('newim','newim_meta');", database='migration_failure').strip(), '0', 'atomic failed initial install')
    # Preserve historical 002 termination, then recover directly to newest head.
    db.sql('DROP SCHEMA newim CASCADE; DROP SCHEMA newim_meta CASCADE;')
    held = db.session("SET application_name='newim_migration_interrupt'; "+migration_sql(2).replace('COMMIT;', 'SELECT pg_sleep(30); COMMIT;'))
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_migration_interrupt' AND wait_event='PgSleep');")
    db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='newim_migration_interrupt';")
    held.finish(error='57P01')
    scalar(db, "SELECT count(*) FROM pg_namespace WHERE nspname IN ('newim','newim_meta');", 0, 'killed historical migration rollback')
    db.sql(migration_sql())
    check_catalog(db)
    scalar(db, 'SELECT count(*) FROM newim_meta.migrations;', head, 'restart completes newest migration')
    print('PASS empty/populated 1 to 2 to head migration, head replay/concurrency/checksum/future/gap, failure and termination recovery', flush=True)


def sequence(db, commands):
    db.sql(migration_sql())
    seed(db)
    sessions = [db.session(persist('parallel_'+str(i))) for i in range(16)]
    seqs = sorted(int(s.finish().strip()) for s in sessions)
    equal(seqs, list(range(1,17)), 'concurrent conversation allocation')
    sessions = [db.session(persist('duplicate', server='ds_'+str(i), event='de_'+str(i))) for i in range(12)]
    equal({s.finish().strip() for s in sessions}, {'17'}, 'same conversation duplicate race')
    # Force a cross-conversation race while the winning identity is uncommitted.
    held = db.session("SET application_name='newim_duplicate_winner'; BEGIN; "+persist('cross')+"SELECT pg_sleep(0.1);")
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_duplicate_winner' AND state='idle in transaction');")
    loser = db.session("SET application_name='newim_duplicate_loser'; "+persist('cross',room='other',server='cross_loser',event='cross_loser_event'))
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_duplicate_loser' AND wait_event_type='Lock');")
    held.send('COMMIT;')
    held.finish()
    equal(loser.finish().strip(), '18', 'cross conversation retry original')
    scalar(db, "SELECT last_seq FROM newim.im_conversations WHERE conversation_id='other';", 0, 'loser counter rolled back')
    # The primary key may win constraint selection when a retry reuses server ID.
    # The returned identity must not depend on PostgreSQL's unique-index check order.
    held = db.session("SET application_name='newim_same_server_winner'; BEGIN; "+persist('same_server',server='shared_server',event='shared_winner_event'))
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_same_server_winner' AND state='idle in transaction');")
    loser = db.session("SET application_name='newim_same_server_loser'; "+persist('same_server',room='other',server='shared_server',event='shared_loser_event'))
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_same_server_loser' AND wait_event_type='Lock');")
    held.send('COMMIT;')
    held.finish()
    equal(loser.finish().strip(), '19', 'same-server cross-conversation retry returns original')
    scalar(db, "SELECT last_seq FROM newim.im_conversations WHERE conversation_id='other';", 0, 'same-server loser allocation rolled back')
    scalar(db, "SELECT conversation_id||'|'||server_msg_id FROM newim.im_messages WHERE sender_id='alice' AND client_msg_id='same_server';", 'room|shared_server', 'original identity unchanged')
    scalar(db, "SELECT count(*) FROM newim.im_outbox_events WHERE event_id='shared_loser_event';", 0, 'same-server loser outbox rolled back')
    before = snapshot(db)
    db.sql('BEGIN; '+persist('rolled_back')+' ROLLBACK;')
    equal(snapshot(db), before, 'outer rollback atomicity')
    db.sql(persist('id_collision',server='s_parallel_0'), error='23505')
    db.sql(persist('event_collision',event='e_parallel_0'), error='23505')
    equal(snapshot(db), before, 'server/event collision counter and summary rollback')
    db.sql('BEGIN ISOLATION LEVEL REPEATABLE READ; '+persist('isolation'), error='NI003')
    db.sql(persist('missing',room='missing'), error='NI001')
    # Independent conversation progresses while one conversation is locked.
    lock = db.session("SET application_name='newim_room_lock'; BEGIN; SELECT 1 FROM newim.im_conversations WHERE conversation_id='room' FOR UPDATE;")
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_room_lock' AND state='idle in transaction');")
    scalar(db, persist('unrelated',room='other'), 1, 'unrelated conversation not blocked')
    lock.send('ROLLBACK;')
    lock.finish()
    db.sql(f"UPDATE newim.im_conversations SET last_seq={MAXIMUM-1} WHERE conversation_id='other';")
    scalar(db, persist('maximum',room='other'), MAXIMUM, 'last representable allocation')
    before = snapshot(db)
    db.sql(persist('overflow',room='other'), error='NI002')
    equal(snapshot(db), before, 'overflow atomicity')
    scalar(db, persist('maximum',room='other'), MAXIMUM, 'duplicate still retrievable at exhaustion')
    scalar(db, "SELECT count(*) FROM newim.im_messages m FULL JOIN newim.im_outbox_events o USING(server_msg_id) WHERE m.server_msg_id IS NULL OR o.server_msg_id IS NULL;", 0, 'message/outbox atomicity')
    scalar(db, "SELECT count(*) FROM newim.im_conversations c JOIN newim.im_messages m ON c.latest_server_msg_id=m.server_msg_id WHERE c.last_seq<>m.conversation_seq;", 0, 'summary matches latest')
    print('PASS 16 writers, 12 duplicate writers, different/same-server cross-conversation races, rollback/collisions/overflow, independent conversation progress', flush=True)


def repair(db, commands, image, target):
    db.sql(migration_sql())
    seed(db)
    for i in range(5):
        db.sql(persist('committed_'+str(i)))
    committed = snapshot(db)
    # Backend death and whole PostgreSQL process death must both abort uncommitted state.
    held = db.session("SET application_name='newim_repair_backend'; BEGIN; "+persist('uncommitted_backend'))
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_repair_backend' AND state='idle in transaction');")
    db.sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='newim_repair_backend';")
    held.send('COMMIT;')
    held.finish(error='57P01')
    equal(snapshot(db), committed, 'terminated backend preserves committed state')
    held = db.session("SET application_name='newim_repair_crash'; BEGIN; "+persist('uncommitted_crash'))
    db.wait_sql("SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='newim_repair_crash' AND state='idle in transaction');")
    commands.run(['docker','kill','--signal','KILL',db.name], label='crash-owned-postgres')
    held.cancel()
    commands.run(['docker','start',db.name], label='restart-owned-volume')
    db.ready()
    equal(snapshot(db), committed, 'process crash recovery exact committed snapshot')
    scalar(db, persist('uncommitted_crash'), 6, 'retry after crash allocates once')
    # Runbook logical backup, new durable volume, restore and verified forward repair.
    dump = commands.run(['docker','exec',db.name,'pg_dump','-U','newim_test','-d','newim_test','--format=custom','--no-owner'], timeout=45,label='logical-backup').stdout
    (commands.directory/'backup-sha256.txt').write_text(hashlib.sha256(dump).hexdigest()+'\n')
    with Database(commands,image,target) as restored:
        commands.run(['docker','exec','-i',restored.name,'pg_restore','-U','newim_test','-d','newim_test','--exit-on-error','--single-transaction','--no-owner'],data=dump,timeout=45,label='restore-new-volume')
        equal(snapshot(restored),snapshot(db),'restored all tables/ledger exactly')
        check_catalog(restored)
        scalar(restored, "SELECT has_schema_privilege('public','newim','USAGE');", 'f', 'restored schema privilege')
        restored.sql(migration_sql())
        # Derived summary can be repaired under the same conversation lock; never renumber IDs.
        restored.sql("UPDATE newim.im_conversations SET latest_server_msg_id=NULL WHERE conversation_id='room';")
        restored.sql((DB_DIR/'repair-summary.sql').read_text())
        equal(snapshot(restored),snapshot(db),'forward summary repair exact state')
        scalar(restored,persist('after_restore'),7,'allocation resumes after restore')
        scalar(restored,"SELECT count(*) FROM newim.im_outbox_events;",7,'outbox preserved and resumed')
    print('PASS backend termination, SIGKILL/restart durable volume, dump/restore new volume, forward repair, resumed allocation',flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('suite', choices=['prepare','schema','migrations','sequence','repair'])
    args = parser.parse_args()
    run = ROOT/'build/db-runs'/(args.suite+'-'+uuid.uuid4().hex)
    commands = Commands(run)
    started = time.monotonic()
    outcome = 'fail'
    try:
        image,target = image_identity(commands,prepare=args.suite=='prepare')
        if args.suite=='prepare':
            commands.run(['docker','run','--rm','--pull','never','--platform',target,'--network','none',
                          '--read-only','--tmpfs','/var/lib/postgresql:rw,noexec,nosuid,size=1048576',
                          '--user','postgres','--entrypoint','postgres',image,'--version'], label='postgres-executable-version')
        else:
            with Database(commands,image,target) as db:
                if args.suite=='repair':
                    repair(db,commands,image,target)
                else:
                    globals()[args.suite](db,commands)
        outcome='pass'
    except (Failure,OSError,ValueError) as exc:
        print('FAIL '+str(exc),file=sys.stderr)
        return 1
    finally:
        (run/'result.json').write_text(json.dumps({'suite':args.suite,'result':outcome,'elapsed_seconds':round(time.monotonic()-started,3)},indent=2)+'\n')
        print('Evidence: '+str(run.relative_to(ROOT)),flush=True)
    print('PASS '+args.suite,flush=True)
    return 0


if __name__=='__main__':
    sys.exit(main())
