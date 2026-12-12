use newim_sdk_core::store::{
    Completion, FriendCacheStore, LocalStore, PendingMutationStore, Request, StoreError,
};

/// 会话线程内的存储操作 / Storage operations executed on the session thread.
pub trait SessionStore: LocalStore + PendingMutationStore + FriendCacheStore {
    /// 当前代次已登记的最大操作序号 / Highest recorded operation in the current generation.
    fn last_operation_id(&self) -> Result<u64, StoreError>;

    /// 在当前存储视图执行原子请求 / Execute an atomic request against the active store view.
    fn execute(&mut self, request: Request) -> Completion;
}

#[cfg(feature = "sqlite")]
impl SessionStore for newim_store_sqlite::SqliteStore {
    fn last_operation_id(&self) -> Result<u64, StoreError> {
        Self::last_operation_id(self)
    }

    fn execute(&mut self, request: Request) -> Completion {
        Self::execute(self, request)
    }
}
