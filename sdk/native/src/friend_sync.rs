use crate::{Result, SessionStore, Status, client::Client, friend::valid_request_id};
use newim_protocol::friend::{Direction, Request};
use newim_sdk_core::store::{
    Blob, Fence, FriendCacheItem, FriendCacheTarget, FriendCollection, FriendKey,
    MAX_FRIEND_CACHE_PAGE,
};
use serde_json::{Value, json};

#[derive(Clone)]
enum SnapshotStep {
    List(FriendCollection, Option<FriendKey>),
    CatchUp,
}

#[derive(Clone)]
pub(crate) struct FriendBootstrap {
    next: SnapshotStep,
    floor: i64,
    after: i64,
}

pub(crate) enum FriendSyncStep {
    Anchor,
    Bootstrap(FriendBootstrap),
    Delta(i64),
}

impl FriendSyncStep {
    fn request(&self, limit: Option<usize>) -> Request {
        match self {
            Self::Anchor => changes(0, Some(1)),
            Self::Delta(after) => changes(*after, limit),
            Self::Bootstrap(bootstrap) => match &bootstrap.next {
                SnapshotStep::List(FriendCollection::Friends, after) => Request::List {
                    after_peer_id: after.as_ref().map(|key| key.id.clone()),
                    limit,
                    exclude_blocked: false,
                },
                SnapshotStep::List(collection, after) => Request::ListApplications {
                    direction: if *collection == FriendCollection::Incoming {
                        Direction::Incoming
                    } else {
                        Direction::Outgoing
                    },
                    after_applicant_id: after.as_ref().map(|key| key.id.clone()),
                    after_request_id: after.as_ref().map(|key| key.request_id.clone()),
                    limit,
                },
                SnapshotStep::CatchUp => changes(bootstrap.after, limit),
            },
        }
    }
}

fn changes(after: i64, limit: Option<usize>) -> Request {
    Request::Changes {
        after_revision: after.to_string(),
        limit,
    }
}

fn field<'a>(object: &'a Value, key: &str) -> Result<&'a str> {
    object[key].as_str().ok_or(Status::InternalFailure)
}

fn revision(object: &Value, key: &str) -> Result<i64> {
    field(object, key)?
        .parse()
        .map_err(|_| Status::InternalFailure)
}

fn cache_item(collection: FriendCollection, at: i64, value: &Value) -> Result<FriendCacheItem> {
    let key = if collection == FriendCollection::Friends {
        FriendKey {
            id: field(&value["profile"], "userId")?.into(),
            request_id: String::new(),
        }
    } else {
        FriendKey {
            id: field(value, "applicantId")?.into(),
            request_id: field(value, "requestId")?.into(),
        }
    };
    let payload = serde_json::to_vec(value).map_err(|_| Status::InternalFailure)?;
    Ok(FriendCacheItem {
        collection,
        key,
        revision: at,
        payload: Some(Blob(payload)),
    })
}

fn cache_changes(account: &str, items: &[Value]) -> Result<Vec<FriendCacheItem>> {
    items
        .iter()
        .map(|item| {
            let at = revision(item, "revision")?;
            match field(item, "kind")? {
                "friend_upserted" => cache_item(FriendCollection::Friends, at, &item["friend"]),
                "friend_removed" => Ok(FriendCacheItem {
                    collection: FriendCollection::Friends,
                    key: FriendKey {
                        id: field(item, "peerId")?.into(),
                        request_id: String::new(),
                    },
                    revision: at,
                    payload: None,
                }),
                "application_changed" => {
                    let application = &item["application"];
                    let collection = if field(application, "applicantId")? == account {
                        FriendCollection::Outgoing
                    } else {
                        FriendCollection::Incoming
                    };
                    cache_item(collection, at, application)
                }
                _ => Err(Status::InternalFailure),
            }
        })
        .collect()
}

fn next_list(collection: FriendCollection, tail: Option<FriendKey>) -> SnapshotStep {
    if tail.is_some() {
        return SnapshotStep::List(collection, tail);
    }
    match collection {
        FriendCollection::Friends => SnapshotStep::List(FriendCollection::Incoming, None),
        FriendCollection::Incoming => SnapshotStep::List(FriendCollection::Outgoing, None),
        FriendCollection::Outgoing => SnapshotStep::CatchUp,
    }
}

impl<S: SessionStore> Client<S> {
    pub(crate) fn start_friend_sync(
        &mut self,
        request_id: String,
        refresh: bool,
        limit: Option<usize>,
    ) -> Result<()> {
        if !valid_request_id(&request_id)
            || limit.is_some_and(|n| !(1..=MAX_FRIEND_CACHE_PAGE).contains(&n))
        {
            return Err(Status::InvalidInput);
        }
        self.authorize_local_read()?;
        let fence = self.store.current_fence().clone();
        let step = if refresh {
            FriendSyncStep::Anchor
        } else if let Some(bootstrap) = &self.friend_bootstrap {
            FriendSyncStep::Bootstrap(bootstrap.clone())
        } else {
            self.store
                .friend_revision(&fence)?
                .map_or(FriendSyncStep::Anchor, FriendSyncStep::Delta)
        };
        self.start_friend_request(request_id, step.request(limit), Some(step))
    }

    pub(crate) fn commit_friend_page(
        &mut self,
        fence: &Fence,
        step: &FriendSyncStep,
        result: &Value,
    ) -> Result<(Option<i64>, bool)> {
        let page = &result["page"];
        let head = revision(page, "latestRevision")?;
        let entries = page["items"].as_array().ok_or(Status::InternalFailure)?;
        let more = page["hasMore"].as_bool().ok_or(Status::InternalFailure)?;
        match step {
            FriendSyncStep::Anchor => {
                let published = self.store.friend_revision(fence)?;
                self.store.begin_friend_snapshot(fence, head)?;
                self.friend_bootstrap = Some(FriendBootstrap {
                    floor: head,
                    after: head,
                    next: SnapshotStep::List(FriendCollection::Friends, None),
                });
                Ok((published, true))
            }
            FriendSyncStep::Delta(after) => {
                let changes = cache_changes(&fence.account, entries)?;
                let end = self.store.apply_friend_changes(
                    fence,
                    FriendCacheTarget::Published,
                    *after,
                    &changes,
                )?;
                Ok((Some(end), more))
            }
            FriendSyncStep::Bootstrap(bootstrap) => {
                self.commit_friend_bootstrap(fence, bootstrap, head, entries, more)
            }
        }
    }

    fn commit_friend_bootstrap(
        &mut self,
        fence: &Fence,
        bootstrap: &FriendBootstrap,
        head: i64,
        entries: &[Value],
        more: bool,
    ) -> Result<(Option<i64>, bool)> {
        if head < bootstrap.floor {
            return Err(Status::InvalidInput);
        }
        let mut next = bootstrap.clone();
        next.floor = head;
        let published = self.store.friend_revision(fence)?;
        match &bootstrap.next {
            SnapshotStep::List(collection, _) => {
                let rows = entries
                    .iter()
                    .map(|entry| cache_item(*collection, head, entry))
                    .collect::<Result<Vec<_>>>()?;
                let tail = if more {
                    Some(rows.last().ok_or(Status::InternalFailure)?.key.clone())
                } else {
                    None
                };
                next.next = next_list(*collection, tail);
                self.store.stage_friend_page(fence, &rows)?;
            }
            SnapshotStep::CatchUp => {
                let changes = cache_changes(&fence.account, entries)?;
                let target = if more {
                    FriendCacheTarget::Staging
                } else {
                    FriendCacheTarget::PublishStaging
                };
                next.after =
                    self.store
                        .apply_friend_changes(fence, target, bootstrap.after, &changes)?;
                if !more {
                    self.friend_bootstrap = None;
                    return Ok((Some(next.after), false));
                }
            }
        }
        self.friend_bootstrap = Some(next);
        Ok((published, true))
    }

    pub(crate) fn list_cached_friends(
        &mut self,
        request_id: &str,
        collection: &str,
        after_id: Option<String>,
        after_request_id: Option<String>,
        limit: usize,
    ) -> Result<()> {
        let kind = match collection {
            "friends" => FriendCollection::Friends,
            "incoming" => FriendCollection::Incoming,
            "outgoing" => FriendCollection::Outgoing,
            _ => return Err(Status::InvalidInput),
        };
        if !valid_request_id(request_id)
            || !(1..=MAX_FRIEND_CACHE_PAGE).contains(&limit)
            || (after_id.is_none() && after_request_id.is_some())
        {
            return Err(Status::InvalidInput);
        }
        self.authorize_local_read()?;
        let after = after_id.map(|id| FriendKey {
            id,
            request_id: after_request_id.unwrap_or_default(),
        });
        let fence = self.store.current_fence().clone();
        let page = self
            .store
            .list_cached_friends(&fence, kind, after.as_ref(), limit)?;
        let items = page
            .items
            .iter()
            .map(|blob| {
                serde_json::from_slice::<Value>(&blob.0).map_err(|_| Status::StoreUnavailable)
            })
            .collect::<Result<Vec<_>>>()?;
        let next = page.next.map(|key| {
            if key.request_id.is_empty() {
                json!({"id": key.id})
            } else {
                json!({"id": key.id, "requestId": key.request_id})
            }
        });
        self.emit(
            json!({"type":"cached_friends","requestId":request_id,"collection":collection,
            "revision":page.revision.map(|r| r.to_string()),"items":items,"next":next}),
        )
    }
}
