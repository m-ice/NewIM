mod common;
use common::*;
use newim_sdk_core::store::*;
use newim_store_sqlite::{Limits, SqliteStore, quarantine, rebuild, salvage_pending};
use std::{
    fs,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[test]
fn crash_child() {
    let Some(path) = std::env::var_os("NEWIM_TEST_CRASH_ROOT") else {
        return;
    };
    let root = std::path::PathBuf::from(path);
    let mut s = SqliteStore::open(&root, "alice", Limits::default()).unwrap();
    run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
    // Keep the actual adapter alive so committed state remains in WAL.
    let conn = rusqlite::Connection::open(root.join("active/store.db")).unwrap();
    conn.execute_batch(
        "BEGIN IMMEDIATE; INSERT INTO pending_outbox VALUES('alice','uncommitted','room',X'01');",
    )
    .unwrap();
    fs::write(root.join("ready"), b"committed-and-uncommitted").unwrap();
    loop {
        std::thread::sleep(Duration::from_secs(1));
    }
}
#[test]
fn process_kill_recovers_wal_and_receipt() {
    let d = Directory::new();
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "crash_child", "--nocapture"])
        .env("NEWIM_TEST_CRASH_ROOT", &d.0)
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let start = Instant::now();
    while !d.0.join("ready").exists() {
        if start.elapsed() > Duration::from_secs(10) {
            let _ = child.kill();
            let _ = child.wait();
            panic!("child handshake timed out");
        }
        assert!(
            child.try_wait().unwrap().is_none(),
            "child exited before handshake"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    child.kill().unwrap();
    assert!(!child.wait().unwrap().success());
    let mut s = d.open();
    assert!(matches!(
        run(&mut s, 1, Action::Enqueue(pending(1))),
        Ok(Response::Committed(Receipt { replayed: true, .. }))
    ));
    assert!(
        matches!(run(&mut s,2,Action::Pending{after:None,limit:64}),Ok(Response::Pending(PendingPage{ref items,..})) if items.len()==1 && items[0].client_id=="c1")
    );
}
#[test]
fn quarantine_export_and_rebuild_preserve_evidence() {
    let d = Directory::new();
    let mut s = d.open();
    let old = s.fence().clone();
    run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
    assert_eq!(quarantine(&d.0, "first").unwrap_err(), StoreError::Busy);
    drop(s);
    quarantine(&d.0, "first").unwrap();
    assert!(matches!(
        SqliteStore::open(&d.0, "alice", Limits::default()),
        Err(StoreError::RecoveryRequired)
    ));
    let bytes = fs::read(d.0.join("quarantine-first/store.db")).unwrap();
    let page = salvage_pending(&d.0, "first", "alice", None, 64).unwrap();
    assert_eq!(page.items, vec![pending(1)]);
    assert_eq!(
        salvage_pending(&d.0, "first", "bob", None, 64),
        Err(StoreError::StaleGeneration)
    );
    let mut fresh = rebuild(&d.0, "alice", Limits::default()).unwrap();
    assert_ne!(&old, fresh.fence());
    assert!(snapshot(&mut fresh).recovery_required);
    assert_eq!(snapshot(&mut fresh).cursor, Blob(vec![]));
    drop(fresh);
    assert_eq!(
        fs::read(d.0.join("quarantine-first/store.db")).unwrap(),
        bytes
    );
    assert!(snapshot(&mut d.open()).recovery_required);
}
#[test]
fn real_corruption_never_reports_pending_recovered() {
    let d = Directory::new();
    let mut s = d.open();
    run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
    drop(s);
    let db = d.0.join("active/store.db");
    let mut data = fs::read(&db).unwrap();
    data[..16].fill(0x55);
    fs::write(&db, &data).unwrap();
    assert!(matches!(
        SqliteStore::open(&d.0, "alice", Limits::default()),
        Err(StoreError::Corrupt)
    ));
    assert_eq!(fs::read(&db).unwrap(), data);
    quarantine(&d.0, "corrupt").unwrap();
    assert_eq!(
        salvage_pending(&d.0, "corrupt", "alice", None, 64),
        Err(StoreError::RecoveryRequired)
    );
    let mut s = rebuild(&d.0, "alice", Limits::default()).unwrap();
    assert!(snapshot(&mut s).recovery_required);
    assert_eq!(
        fs::read(d.0.join("quarantine-corrupt/store.db")).unwrap(),
        data
    );
}
#[test]
fn recovery_marker_interruption() {
    let d = Directory::new();
    drop(d.open());
    fs::write(d.0.join("RECOVERY"), b"interrupted").unwrap();
    assert!(matches!(
        SqliteStore::open(&d.0, "alice", Limits::default()),
        Err(StoreError::RecoveryRequired)
    ));
    quarantine(&d.0, "interrupted").unwrap();
    quarantine(&d.0, "interrupted").unwrap();
    let mut s = rebuild(&d.0, "alice", Limits::default()).unwrap();
    assert!(snapshot(&mut s).recovery_required);
    drop(s);
    fs::write(d.0.join("RECOVERY"), b"interrupted").unwrap();
    drop(rebuild(&d.0, "alice", Limits::default()).unwrap());
}

#[cfg(not(windows))]
#[test]
fn symlink_account_roots_are_rejected() {
    let d = Directory::new();
    drop(d.open());
    let other = Directory::new();
    std::os::unix::fs::symlink(&d.0, &other.0).unwrap();
    assert!(matches!(
        SqliteStore::open(&other.0, "alice", Limits::default()),
        Err(StoreError::InvalidInput)
    ));
    fs::remove_file(&other.0).unwrap();
}

#[cfg(windows)]
#[test]
fn sqlite_files_with_public_acl_are_rejected() {
    for name in [
        "store.db",
        "store.db-wal",
        "store.db-shm",
        "store.db-journal",
    ] {
        let d = Directory::new();
        drop(d.open());
        let path = d.0.join("active").join(name);
        if !path.exists() {
            fs::write(&path, []).unwrap();
        }
        // Use the well-known Everyone SID so the check works on localized Windows.
        let result = Command::new("icacls.exe")
            .arg(&path)
            .args(["/grant", "*S-1-1-0:(R)"])
            .output()
            .unwrap();
        assert!(result.status.success(), "could not prepare the ACL fixture");
        assert!(
            matches!(
                SqliteStore::open(&d.0, "alice", Limits::default()),
                Err(StoreError::InvalidInput)
            ),
            "{name}"
        );
    }
}

#[cfg(windows)]
#[test]
fn interrupted_directory_publish_recovers_empty_staging() {
    let d = Directory::new();
    newim_store_windows::prepare_root(&d.0).unwrap();
    let staging = d.0.join("active.creating");
    fs::create_dir(&staging).unwrap();
    fs::write(staging.join("unexpected"), b"keep").unwrap();
    assert!(matches!(
        SqliteStore::open(&d.0, "alice", Limits::default()),
        Err(StoreError::RecoveryRequired)
    ));
    assert!(!d.0.join("active").exists());
    assert_eq!(fs::read(staging.join("unexpected")).unwrap(), b"keep");
    fs::remove_file(staging.join("unexpected")).unwrap();
    let mut store = d.open();
    run(&mut store, 1, Action::Enqueue(pending(1))).unwrap();
    drop(store);
    assert!(!staging.exists());
    assert!(matches!(
        run(&mut d.open(), 1, Action::Enqueue(pending(1))),
        Ok(Response::Committed(Receipt { replayed: true, .. }))
    ));
}

#[cfg(windows)]
#[test]
fn interrupted_marker_write_retries_from_committed_state() {
    for partial in [&b""[..], &b"NewIM"[..]] {
        let d = Directory::new();
        let mut store = d.open();
        let fence = store.fence().clone();
        run(&mut store, 1, Action::Enqueue(pending(1))).unwrap();
        drop(store);
        fs::remove_file(d.0.join("initialized")).unwrap();
        fs::write(d.0.join("active/initialized.next"), partial).unwrap();

        let mut reopened = d.open();
        assert_eq!(reopened.fence(), &fence);
        assert!(matches!(
            run(&mut reopened, 1, Action::Enqueue(pending(1))),
            Ok(Response::Committed(Receipt { replayed: true, .. }))
        ));
        drop(reopened);
        fs::write(d.0.join("active/recovery.next"), partial).unwrap();
        quarantine(&d.0, "interrupted").unwrap();
        quarantine(&d.0, "interrupted").unwrap();
        assert_eq!(
            salvage_pending(&d.0, "interrupted", "alice", None, 1)
                .unwrap()
                .items,
            vec![pending(1)]
        );
        drop(rebuild(&d.0, "alice", Limits::default()).unwrap());
        assert!(snapshot(&mut d.open()).recovery_required);
    }
}

#[test]
fn oversized_quarantine_row_is_error_not_empty_page() {
    let d = Directory::new();
    drop(d.open());
    let conn = d.db();
    conn.execute_batch("PRAGMA ignore_check_constraints=ON; INSERT INTO pending_outbox VALUES('alice','oversized','room',zeroblob(300000));").unwrap();
    drop(conn);
    quarantine(&d.0, "oversized").unwrap();
    assert_eq!(
        salvage_pending(&d.0, "oversized", "alice", None, 64),
        Err(StoreError::RecoveryRequired)
    );
}

#[test]
fn initialized_database_loss_never_recreates_healthy_state() {
    for damage in ["truncate", "empty_sqlite", "missing", "foreign_instance"] {
        let d = Directory::new();
        let mut s = d.open();
        run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
        drop(s);
        let path = d.0.join("active/store.db");
        let original_marker = fs::read(d.0.join("initialized")).unwrap();
        match damage {
            "truncate" => fs::write(&path, []).unwrap(),
            "empty_sqlite" => {
                fs::remove_file(&path).unwrap();
                let conn = rusqlite::Connection::open(&path).unwrap();
                conn.execute_batch("PRAGMA user_version=0; VACUUM").unwrap();
            }
            "missing" => fs::remove_file(&path).unwrap(),
            "foreign_instance" => {
                let conn = d.db();
                conn.execute_batch("UPDATE store_metadata SET instance='replacement'")
                    .unwrap();
            }
            _ => unreachable!(),
        }
        let before = fs::read(&path).ok();
        assert!(
            matches!(
                SqliteStore::open(&d.0, "alice", Limits::default()),
                Err(StoreError::RecoveryRequired
                    | StoreError::Corrupt
                    | StoreError::UnsupportedSchema)
            ),
            "{damage}"
        );
        assert_eq!(
            fs::read(&path).ok(),
            before,
            "{damage}: fault bytes must remain unchanged"
        );
        assert_eq!(fs::read(d.0.join("initialized")).unwrap(), original_marker);
        quarantine(&d.0, "lost").unwrap();
        let mut rebuilt = rebuild(&d.0, "alice", Limits::default()).unwrap();
        assert!(snapshot(&mut rebuilt).recovery_required);
        assert_eq!(fs::read(d.0.join("quarantine-lost/store.db")).ok(), before);
    }
}
#[test]
fn interrupted_first_initialization_is_resumed_only_with_supported_committed_schema() {
    // A crash after schema commit but before marker publication must keep the same instance/data.
    let d = Directory::new();
    let mut s = d.open();
    let identity = s.fence().clone();
    run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
    drop(s);
    fs::remove_file(d.0.join("initialized")).unwrap();
    let mut s = d.open();
    assert_eq!(s.fence(), &identity);
    assert!(
        matches!(run(&mut s,2,Action::Pending{after:None,limit:1}),Ok(Response::Pending(PendingPage{ref items,..})) if items==&vec![pending(1)])
    );
    drop(s);
    // A missing/partial database in an existing directory is ambiguous and must fail closed.
    for bytes in [None, Some(Vec::new()), Some(vec![0; 32])] {
        let d = Directory::new();
        #[cfg(windows)]
        newim_store_windows::prepare_root(&d.0).unwrap();
        fs::create_dir_all(d.0.join("active")).unwrap();
        #[cfg(not(windows))]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&d.0, fs::Permissions::from_mode(0o700)).unwrap();
        }
        if let Some(data) = &bytes {
            fs::write(d.0.join("active/store.db"), data).unwrap();
        }
        assert!(matches!(
            SqliteStore::open(&d.0, "alice", Limits::default()),
            Err(StoreError::RecoveryRequired)
        ));
        assert_eq!(fs::read(d.0.join("active/store.db")).ok(), bytes);
        assert!(!d.0.join("initialized").exists());
        quarantine(&d.0, "incomplete-create").unwrap();
        assert!(matches!(
            rebuild(&d.0, "alice", Limits::default()),
            Err(StoreError::RecoveryRequired)
        ));
        assert!(!d.0.join("active").exists());
        assert_eq!(
            fs::read(d.0.join("quarantine-incomplete-create/store.db")).ok(),
            bytes
        );
    }
}
#[test]
fn interrupted_marker_and_rebuild_preserve_all_incident_evidence() {
    let d = Directory::new();
    drop(d.open());
    let marker = fs::read(d.0.join("initialized")).unwrap();
    fs::write(d.0.join("active/initialized.next"), &marker).unwrap();
    fs::remove_file(d.0.join("initialized")).unwrap();
    drop(d.open());
    assert_eq!(fs::read(d.0.join("initialized")).unwrap(), marker);
    assert!(!d.0.join("active/initialized.next").exists());
    quarantine(&d.0, "first-attempt").unwrap();
    let first = fs::read(d.0.join("quarantine-first-attempt/store.db")).unwrap();
    fs::create_dir(d.0.join("active")).unwrap();
    fs::write(d.0.join("active/store.db"), []).unwrap();
    assert!(matches!(
        rebuild(&d.0, "alice", Limits::default()),
        Err(StoreError::RecoveryRequired)
    ));
    assert!(matches!(
        SqliteStore::open(&d.0, "alice", Limits::default()),
        Err(StoreError::RecoveryRequired)
    ));
    quarantine(&d.0, "second-attempt").unwrap();
    let mut s = rebuild(&d.0, "alice", Limits::default()).unwrap();
    assert!(snapshot(&mut s).recovery_required);
    assert_eq!(
        fs::read(d.0.join("quarantine-first-attempt/store.db")).unwrap(),
        first
    );
    assert_eq!(
        fs::read(d.0.join("quarantine-second-attempt/store.db")).unwrap(),
        Vec::<u8>::new()
    );
    drop(s);
    quarantine(&d.0, "wrong-account").unwrap();
    assert!(matches!(
        rebuild(&d.0, "bob", Limits::default()),
        Err(StoreError::StaleGeneration)
    ));
}
#[test]
fn legacy_initialized_marker_upgrade_requires_supported_database() {
    let d = Directory::new();
    let s = d.open();
    let instance = s.fence().instance.clone();
    drop(s);
    fs::write(d.0.join("initialized"), b"NewIM LocalStore v1\n").unwrap();
    let s = d.open();
    assert_eq!(s.fence().instance, instance);
    drop(s);
    assert!(
        String::from_utf8(fs::read(d.0.join("initialized")).unwrap())
            .unwrap()
            .contains(&instance)
    );
    fs::write(d.0.join("initialized"), b"NewIM LocalStore v1\n").unwrap();
    fs::write(d.0.join("active/store.db"), []).unwrap();
    assert!(matches!(
        SqliteStore::open(&d.0, "alice", Limits::default()),
        Err(StoreError::RecoveryRequired)
    ));
}

#[test]
fn legacy_or_lost_binding_rebuild_checks_original_quarantine_account() {
    for marker in ["legacy", "lost"] {
        let d = Directory::new();
        let mut s = d.open();
        run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
        drop(s);
        if marker == "legacy" {
            fs::write(d.0.join("initialized"), b"NewIM LocalStore v1\n").unwrap();
        } else {
            fs::remove_file(d.0.join("initialized")).unwrap();
        }
        quarantine(&d.0, "account-check").unwrap();
        let before = fs::read(d.0.join("quarantine-account-check/store.db")).unwrap();
        let marker_before = fs::read(d.0.join("initialized")).ok();
        assert!(matches!(
            rebuild(&d.0, "bob", Limits::default()),
            Err(StoreError::StaleGeneration)
        ));
        assert!(!d.0.join("active").exists());
        assert_eq!(fs::read(d.0.join("initialized")).ok(), marker_before);
        assert!(d.0.join("RECOVERY").exists());
        let mut s = rebuild(&d.0, "alice", Limits::default()).unwrap();
        assert_eq!(s.fence().account, "alice");
        assert!(snapshot(&mut s).recovery_required);
        drop(s);
        drop(d.open());
        assert_eq!(
            fs::read(d.0.join("quarantine-account-check/store.db")).unwrap(),
            before
        );
        assert_eq!(
            salvage_pending(&d.0, "account-check", "alice", None, 64)
                .unwrap()
                .items,
            vec![pending(1)]
        );
    }
}
#[test]
fn unbound_unreadable_quarantine_identity_fails_before_active_creation() {
    for damage in ["zero", "header", "future_schema", "metadata"] {
        let d = Directory::new();
        let mut s = d.open();
        run(&mut s, 1, Action::Enqueue(pending(1))).unwrap();
        drop(s);
        fs::write(d.0.join("initialized"), b"NewIM LocalStore v1\n").unwrap();
        match damage {
            "zero" => fs::write(d.0.join("active/store.db"), []).unwrap(),
            "header" => {
                let mut data = fs::read(d.0.join("active/store.db")).unwrap();
                data[..16].fill(33);
                fs::write(d.0.join("active/store.db"), data).unwrap();
            }
            "future_schema" => d.db().execute_batch("PRAGMA user_version=99").unwrap(),
            "metadata" => d.db().execute_batch("DROP TABLE store_metadata").unwrap(),
            _ => unreachable!(),
        }
        quarantine(&d.0, "unreadable").unwrap();
        let before = fs::read(d.0.join("quarantine-unreadable/store.db")).unwrap();
        let marker = fs::read(d.0.join("initialized")).unwrap();
        for account in ["alice", "bob"] {
            assert!(
                matches!(
                    rebuild(&d.0, account, Limits::default()),
                    Err(StoreError::RecoveryRequired)
                ),
                "{damage}"
            );
            assert!(!d.0.join("active").exists());
        }
        assert_eq!(
            fs::read(d.0.join("quarantine-unreadable/store.db")).unwrap(),
            before
        );
        assert_eq!(fs::read(d.0.join("initialized")).unwrap(), marker);
    }
}

fn corrupt_message_read(action: Action, update: &str) {
    let d = Directory::new();
    let mut store = d.open();
    run(&mut store, 1, batch(0, vec![msg(1)])).unwrap();
    drop(store);

    let conn = d.db();
    conn.execute(update, []).unwrap();
    drop(conn);

    let mut store = d.open();
    assert_eq!(run(&mut store, 2, action), Err(StoreError::Corrupt));
    assert_eq!(
        run(&mut store, 3, Action::Metrics),
        Err(StoreError::RecoveryRequired)
    );
}

#[test]
fn corrupt_message_page_fails_closed() {
    corrupt_message_read(
        Action::Messages {
            conversation: "room".into(),
            after: None,
            limit: 64,
        },
        "UPDATE messages SET sender_id='', message_type='' WHERE server_id='s1'",
    );
}

#[test]
fn corrupt_message_lookup_fails_closed() {
    corrupt_message_read(
        Action::Lookup {
            server_id: "s1".into(),
        },
        "UPDATE messages SET sender_id='', message_type='' WHERE server_id='s1'",
    );
}

#[test]
fn corrupt_message_existing_apply_fails_closed() {
    corrupt_message_read(
        batch(1, vec![msg(1)]),
        "UPDATE messages SET message_type='' WHERE server_id='s1'",
    );
}

#[test]
fn corrupt_message_decode_fails_closed() {
    corrupt_message_read(
        Action::Lookup {
            server_id: "s1".into(),
        },
        "UPDATE messages SET sequence='not-an-integer' WHERE server_id='s1'",
    );
}

#[test]
fn corrupt_message_invalid_utf8_lookup_fails_closed() {
    corrupt_message_read(
        Action::Lookup {
            server_id: "s1".into(),
        },
        "UPDATE messages SET sender_id=CAST(X'80' AS TEXT) WHERE server_id='s1'",
    );
}

#[test]
fn corrupt_message_invalid_utf8_existing_apply_fails_closed() {
    corrupt_message_read(
        batch(1, vec![msg(1)]),
        "UPDATE messages SET message_type=CAST(X'80' AS TEXT) WHERE server_id='s1'",
    );
}
