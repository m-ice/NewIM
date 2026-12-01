mod common;
use common::Directory;
use newim_sdk_core::store::*;
use newim_store_sqlite::{Limits, SqliteStore};

fn item(id: &str, revision: i64, body: Option<&str>) -> FriendCacheItem {
    FriendCacheItem {
        collection: FriendCollection::Friends,
        key: FriendKey {
            id: id.into(),
            request_id: String::new(),
        },
        revision,
        payload: body.map(|body| Blob(body.as_bytes().to_vec())),
    }
}

fn page(store: &mut SqliteStore, limit: usize, after: Option<&FriendKey>) -> FriendCachePage {
    let fence = store.fence().clone();
    store
        .list_cached_friends(&fence, FriendCollection::Friends, after, limit)
        .unwrap()
}

#[test]
fn stages_replays_and_publishes_at_the_processed_revision() {
    let dir = Directory::new();
    let mut store = dir.open();
    let fence = store.fence().clone();
    store.begin_friend_snapshot(&fence, 6).unwrap();
    store
        .stage_friend_page(
            &fence,
            &[
                item("bob", 9, Some("restored")),
                item("dora", 8, Some("initial")),
            ],
        )
        .unwrap();
    assert!(page(&mut store, 10, None).items.is_empty());
    assert_eq!(store.friend_revision(&fence).unwrap(), None);

    store
        .apply_friend_changes(
            &fence,
            FriendCacheTarget::Staging,
            6,
            &[item("bob", 7, None)],
        )
        .unwrap();
    assert!(page(&mut store, 10, None).items.is_empty());
    store
        .apply_friend_changes(
            &fence,
            FriendCacheTarget::PublishStaging,
            7,
            &[
                item("carol", 8, Some("new")),
                item("bob", 9, Some("older snapshot")),
                item("dora", 10, None),
            ],
        )
        .unwrap();
    drop(store);

    let mut reopened = dir.open();
    let first = page(&mut reopened, 1, None);
    assert_eq!(first.revision, Some(10));
    assert_eq!(first.items, vec![Blob(b"restored".to_vec())]);
    let second = page(&mut reopened, 1, first.next.as_ref());
    assert_eq!(second.items, vec![Blob(b"new".to_vec())]);
    assert!(second.next.is_none());
}

#[test]
fn failed_page_and_incomplete_refresh_preserve_published_data_after_reopen() {
    let dir = Directory::new();
    let limits = Limits {
        records: 1,
        ..Limits::default()
    };
    let mut store = SqliteStore::open(&dir.0, "alice", limits).unwrap();
    let fence = store.fence().clone();
    store.begin_friend_snapshot(&fence, 1).unwrap();
    store
        .stage_friend_page(&fence, &[item("bob", 1, Some("old"))])
        .unwrap();
    store
        .apply_friend_changes(&fence, FriendCacheTarget::PublishStaging, 1, &[])
        .unwrap();
    let failed = [
        item("bob", 2, Some("changed")),
        item("carol", 3, Some("extra")),
    ];
    assert_eq!(
        store.apply_friend_changes(&fence, FriendCacheTarget::Published, 1, &failed),
        Err(StoreError::CapacityExceeded)
    );
    assert_eq!(
        store.apply_friend_changes(
            &fence,
            FriendCacheTarget::Published,
            1,
            &[item("bob", 3, None)]
        ),
        Err(StoreError::InvalidInput)
    );
    store.begin_friend_snapshot(&fence, 4).unwrap();
    store
        .stage_friend_page(&fence, &[item("dora", 4, Some("staged"))])
        .unwrap();
    drop(store);

    let mut reopened = SqliteStore::open(&dir.0, "alice", limits).unwrap();
    let published = page(&mut reopened, 10, None);
    assert_eq!(published.revision, Some(1));
    assert_eq!(published.items, vec![Blob(b"old".to_vec())]);
    let fence = reopened.fence().clone();
    assert_eq!(
        reopened.apply_friend_changes(&fence, FriendCacheTarget::Published, 2, &[]),
        Err(StoreError::StaleRevision)
    );
    reopened
        .apply_friend_changes(
            &fence,
            FriendCacheTarget::Published,
            1,
            &[item("bob", 2, None)],
        )
        .unwrap();
    assert!(page(&mut reopened, 10, None).items.is_empty());
    assert_eq!(reopened.friend_revision(&fence).unwrap(), Some(2));
}

#[test]
fn newer_published_changes_fence_an_older_staging_view() {
    let dir = Directory::new();
    let mut store = dir.open();
    let fence = store.fence().clone();
    store.begin_friend_snapshot(&fence, 1).unwrap();
    store
        .apply_friend_changes(&fence, FriendCacheTarget::PublishStaging, 1, &[])
        .unwrap();
    store.begin_friend_snapshot(&fence, 1).unwrap();
    store
        .apply_friend_changes(
            &fence,
            FriendCacheTarget::Published,
            1,
            &[item("bob", 2, Some("new"))],
        )
        .unwrap();
    assert_eq!(
        store.apply_friend_changes(&fence, FriendCacheTarget::PublishStaging, 1, &[]),
        Err(StoreError::StaleRevision)
    );
    let view = page(&mut store, 10, None);
    assert_eq!(view.revision, Some(2));
    assert_eq!(view.items, vec![Blob(b"new".to_vec())]);
}

#[test]
fn staging_cannot_publish_rows_beyond_its_revision() {
    let dir = Directory::new();
    let mut store = dir.open();
    let fence = store.fence().clone();
    store.begin_friend_snapshot(&fence, 5).unwrap();
    store
        .stage_friend_page(&fence, &[item("bob", 5, Some("published"))])
        .unwrap();
    store
        .apply_friend_changes(&fence, FriendCacheTarget::PublishStaging, 5, &[])
        .unwrap();
    store.begin_friend_snapshot(&fence, 6).unwrap();
    store
        .stage_friend_page(&fence, &[item("carol", 9, Some("future"))])
        .unwrap();
    assert_eq!(
        store.apply_friend_changes(&fence, FriendCacheTarget::PublishStaging, 6, &[]),
        Err(StoreError::StaleRevision),
    );
    let view = page(&mut store, 10, None);
    assert_eq!(view.revision, Some(5));
    assert_eq!(view.items, vec![Blob(b"published".to_vec())]);
}

#[test]
fn friend_cache_crash_child() {
    let Some(root) = std::env::var_os("NEWIM_FRIEND_CACHE_CRASH_ROOT") else {
        return;
    };
    let root = std::path::PathBuf::from(root);
    let mut store = SqliteStore::open(&root, "alice", Limits::default()).unwrap();
    let fence = store.fence().clone();
    store.begin_friend_snapshot(&fence, 5).unwrap();
    store
        .stage_friend_page(&fence, &[item("bob", 5, Some("published"))])
        .unwrap();
    store
        .apply_friend_changes(&fence, FriendCacheTarget::PublishStaging, 5, &[])
        .unwrap();
    store.begin_friend_snapshot(&fence, 6).unwrap();
    store
        .stage_friend_page(&fence, &[item("carol", 6, Some("staged"))])
        .unwrap();
    std::fs::write(root.join("friend-cache-ready"), b"published-and-staged").unwrap();
    loop {
        std::thread::park();
    }
}

#[test]
fn killed_friend_cache_writer_preserves_the_published_checkpoint() {
    use std::{
        process::{Command, Stdio},
        time::{Duration, Instant},
    };
    let dir = Directory::new();
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "friend_cache_crash_child"])
        .env("NEWIM_FRIEND_CACHE_CRASH_ROOT", &dir.0)
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !dir.0.join("friend-cache-ready").exists() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("friend cache child timed out");
        }
        assert!(
            child.try_wait().unwrap().is_none(),
            "friend cache child exited before staging"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
    child.kill().unwrap();
    assert!(!child.wait().unwrap().success());

    let mut store = dir.open();
    let view = page(&mut store, 10, None);
    assert_eq!(view.revision, Some(5));
    assert_eq!(view.items, vec![Blob(b"published".to_vec())]);
    let fence = store.fence().clone();
    store
        .apply_friend_changes(
            &fence,
            FriendCacheTarget::Published,
            5,
            &[item("bob", 6, None)],
        )
        .unwrap();
    assert_eq!(store.friend_revision(&fence).unwrap(), Some(6));
    assert!(page(&mut store, 10, None).items.is_empty());
}

#[test]
fn account_and_generation_fences_prevent_access() {
    let first = Directory::new();
    let second = Directory::new();
    let mut alice = first.open();
    let mut bob = SqliteStore::open(&second.0, "bob", Limits::default()).unwrap();
    let old = alice.fence().clone();
    assert_eq!(bob.friend_revision(&old), Err(StoreError::StaleGeneration));
    common::run(&mut alice, 1, Action::AdvanceGeneration).unwrap();
    assert_eq!(
        alice.begin_friend_snapshot(&old, 0),
        Err(StoreError::StaleGeneration)
    );
    let fence = alice.fence().clone();
    alice.begin_friend_snapshot(&fence, 0).unwrap();
    assert_eq!(
        alice.stage_friend_page(&fence, &[item("alice", 0, Some("same account"))]),
        Err(StoreError::InvalidInput)
    );
    assert!(page(&mut bob, 1, None).items.is_empty());
}
