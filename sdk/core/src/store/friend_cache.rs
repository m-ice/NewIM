use super::{Blob, Fence, MAX_VALUE_BYTES, StoreError, validation::valid_identity};

pub const MAX_FRIEND_CACHE_PAGE: usize = 10;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FriendCollection {
    Friends,
    Incoming,
    Outgoing,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FriendKey {
    pub id: String,
    pub request_id: String,
}

impl FriendKey {
    pub fn valid(&self, collection: FriendCollection) -> bool {
        valid_identity(&self.id)
            && match collection {
                FriendCollection::Friends => self.request_id.is_empty(),
                _ => valid_identity(&self.request_id),
            }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FriendCacheItem {
    pub collection: FriendCollection,
    pub key: FriendKey,
    pub revision: i64,
    /// None 删除好友项 / None removes a friend entry.
    pub payload: Option<Blob>,
}

impl FriendCacheItem {
    pub fn valid(&self, account: &str) -> bool {
        self.key.valid(self.collection)
            && (self.key.id == account) == (self.collection == FriendCollection::Outgoing)
            && self.revision >= 0
            && self
                .payload
                .as_ref()
                .map_or(self.collection == FriendCollection::Friends, |payload| {
                    (1..=MAX_VALUE_BYTES).contains(&payload.0.len())
                })
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FriendCacheTarget {
    Published,
    Staging,
    PublishStaging,
}

#[derive(Debug)]
pub struct FriendCachePage {
    pub revision: Option<i64>,
    pub items: Vec<Blob>,
    pub next: Option<FriendKey>,
}

/// 好友视图与修订一并提交 / Commit friend views and checkpoints together.
pub trait FriendCacheStore {
    fn friend_revision(&mut self, fence: &Fence) -> Result<Option<i64>, StoreError>;
    fn begin_friend_snapshot(&mut self, fence: &Fence, anchor: i64) -> Result<(), StoreError>;
    fn stage_friend_page(
        &mut self,
        fence: &Fence,
        items: &[FriendCacheItem],
    ) -> Result<(), StoreError>;
    fn apply_friend_changes(
        &mut self,
        fence: &Fence,
        target: FriendCacheTarget,
        after: i64,
        changes: &[FriendCacheItem],
    ) -> Result<i64, StoreError>;
    fn list_cached_friends(
        &mut self,
        fence: &Fence,
        collection: FriendCollection,
        after: Option<&FriendKey>,
        limit: usize,
    ) -> Result<FriendCachePage, StoreError>;
}
