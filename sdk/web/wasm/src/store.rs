use newim_native::SessionStore;
use newim_sdk_core::store::{
    Completion, Fence, FriendCacheItem, FriendCachePage, FriendCacheStore, FriendCacheTarget,
    FriendCollection, FriendKey, LocalStore, PendingMutation, PendingMutationStore, PendingReceipt,
    PendingRemoval, Request, StoreError,
};
use newim_web_sqlite::SqliteStore;
use std::cell::Cell;

pub(crate) struct BrowserStore {
    pub(crate) sqlite: SqliteStore,
    error: Cell<Option<StoreError>>,
}

impl BrowserStore {
    pub(crate) fn open(fence: Fence, snapshot: &[u8]) -> Result<(Self, Option<u64>), StoreError> {
        let (sqlite, revision) = SqliteStore::open_browser(fence, snapshot)?;
        Ok((
            Self {
                sqlite,
                error: Cell::new(None),
            },
            revision,
        ))
    }

    fn observe<T>(&self, result: &Result<T, StoreError>) {
        if let Err(error) = result {
            self.error.set(Some(*error));
        }
    }

    pub(crate) fn take_error(&self) -> Option<StoreError> {
        self.error.take()
    }
}

impl SessionStore for BrowserStore {
    fn last_operation_id(&self) -> Result<u64, StoreError> {
        self.sqlite.last_operation_id()
    }

    fn execute(&mut self, request: Request) -> Completion {
        let completion = self.sqlite.execute(request);
        self.observe(&completion.result);
        completion
    }
}

impl LocalStore for BrowserStore {
    fn submit(&mut self, request: Request) -> Result<(), StoreError> {
        let result = self.sqlite.submit(request);
        self.observe(&result);
        result
    }

    fn take_completion(&mut self) -> Option<Completion> {
        let completion = self.sqlite.take_completion()?;
        self.observe(&completion.result);
        Some(completion)
    }
}

impl PendingMutationStore for BrowserStore {
    fn current_fence(&self) -> &Fence {
        self.sqlite.fence()
    }

    fn update_pending(&mut self, mutation: PendingMutation) -> Result<PendingReceipt, StoreError> {
        let result = self.sqlite.update_pending(mutation);
        self.observe(&result);
        result
    }

    fn remove_pending(&mut self, removal: PendingRemoval) -> Result<PendingReceipt, StoreError> {
        let result = self.sqlite.remove_pending(removal);
        self.observe(&result);
        result
    }
}

impl FriendCacheStore for BrowserStore {
    fn friend_revision(&mut self, fence: &Fence) -> Result<Option<i64>, StoreError> {
        let result = self.sqlite.friend_revision(fence);
        self.observe(&result);
        result
    }

    fn begin_friend_snapshot(&mut self, fence: &Fence, anchor: i64) -> Result<(), StoreError> {
        let result = self.sqlite.begin_friend_snapshot(fence, anchor);
        self.observe(&result);
        result
    }

    fn stage_friend_page(
        &mut self,
        fence: &Fence,
        items: &[FriendCacheItem],
    ) -> Result<(), StoreError> {
        let result = self.sqlite.stage_friend_page(fence, items);
        self.observe(&result);
        result
    }

    fn apply_friend_changes(
        &mut self,
        fence: &Fence,
        target: FriendCacheTarget,
        after: i64,
        changes: &[FriendCacheItem],
    ) -> Result<i64, StoreError> {
        let result = self
            .sqlite
            .apply_friend_changes(fence, target, after, changes);
        self.observe(&result);
        result
    }

    fn list_cached_friends(
        &mut self,
        fence: &Fence,
        collection: FriendCollection,
        after: Option<&FriendKey>,
        limit: usize,
    ) -> Result<FriendCachePage, StoreError> {
        let result = self
            .sqlite
            .list_cached_friends(fence, collection, after, limit);
        self.observe(&result);
        result
    }
}
