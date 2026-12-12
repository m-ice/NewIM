use crate::{MAX_EVENT_BYTES, Result, SessionStore, Status, client::Client};
use newim_sdk_core::store::*;
use serde_json::{
    json,
    value::{RawValue, to_raw_value},
};

#[derive(serde::Serialize)]
#[serde(tag = "type", rename = "conversations")]
struct Conversations<'a> {
    items: &'a [Box<RawValue>],
    next: Option<&'a str>,
}

fn directory_cursor(conversation_id: String, pinned: bool, pinned_first: bool) -> String {
    if pinned_first {
        PinnedFirstCursor {
            pinned,
            conversation_id,
        }
        .encode()
    } else {
        conversation_id
    }
}

fn sequence(value: &str) -> Result<i64> {
    let parsed = value.parse::<i64>().map_err(|_| Status::InvalidInput)?;
    if parsed < 0 || parsed.to_string() != value {
        return Err(Status::InvalidInput);
    }
    Ok(parsed)
}

impl<S: SessionStore> Client<S> {
    pub(crate) fn authorize_local_read(&self) -> Result<()> {
        if self
            .last_context
            .as_ref()
            .is_some_and(|context| self.connection.accepts_ack(context, self.now_ms))
        {
            Ok(())
        } else {
            Err(Status::Busy)
        }
    }

    pub(crate) fn list_messages(
        &mut self,
        conversation: &str,
        after: Option<&str>,
        limit: usize,
    ) -> Result<()> {
        self.authorize_local_read()?;
        if !self.message_snapshot(conversation, &[])?.visible {
            return Err(Status::InvalidInput);
        }
        let after = after.map(sequence).transpose()?;
        let Response::Messages(page) = self.read(Action::Messages {
            conversation: conversation.to_owned(),
            after,
            limit,
        })?
        else {
            return Err(Status::InternalFailure);
        };
        let mut items = Vec::with_capacity(page.items.len());
        for message in page.items {
            let payload = message
                .payload
                .map(|blob| String::from_utf8(blob.0))
                .transpose()
                .map_err(|_| Status::StoreUnavailable)?;
            items.push(json!({
                "serverMsgId":message.server_id,"clientMsgId":message.client_id,"senderId":message.sender_id,
                "conversationSeq":message.sequence.to_string(),"serverTime":message.server_time.to_string(),
                "messageType":message.message_type,"schemaVersion":message.schema_version,"payload":payload
            }));
        }
        self.emit(json!({"type":"messages","conversationId":conversation,
                        "items":items,"next":page.next.map(|seq| seq.to_string())}))
    }

    pub(crate) fn list_conversations(
        &mut self,
        after: Option<String>,
        limit: usize,
        pinned_first: bool,
    ) -> Result<()> {
        self.authorize_local_read()?;
        let query = if pinned_first {
            let after = after
                .as_deref()
                .map(|token| PinnedFirstCursor::decode(token).ok_or(Status::InvalidInput))
                .transpose()?;
            ConversationSyncQuery::PublishedPinnedFirst { after, limit }
        } else {
            ConversationSyncQuery::Published { after, limit }
        };
        let mut page = self.directory_snapshot(query)?;
        let mut items = Vec::with_capacity(page.items.len());
        let mut next = None;
        let mut item_bytes = 0;
        let mut envelope = Vec::new();
        let mut rows = page.items.into_iter().peekable();
        while let Some(item) = rows.next() {
            let ConversationSyncChange::Upsert(summary) = item.change else {
                return Err(Status::InternalFailure);
            };
            let pinned = summary.settings.as_ref().is_some_and(|value| value.pinned);
            let settings = summary.settings.map(|value| {
                json!({
                    "version":value.version.to_string(),"pinned":value.pinned,"muted":value.muted,
                    "draft":value.draft,"clearThroughSeq":value.clear_through_seq.to_string(),
                })
            });
            let entry = to_raw_value(&json!({
                "conversationId":item.conversation_id,
                "latestSeq":summary.latest_conversation_seq.to_string(),
                "latestServerMsgId":summary.latest_server_msg_id,
                "lastReadSeq":summary.last_read_seq.map(|seq| seq.to_string()),
                "unreadCount":summary.unread.map(|unread| unread.count.to_string()),
                "settings":settings,
            }))
            .map_err(|_| Status::InternalFailure)?;

            let cursor = if rows.peek().is_none() {
                page.next.take()
            } else {
                Some(directory_cursor(item.conversation_id, pinned, pinned_first))
            };
            // Count the escaped draft and the cursor that would end this page.
            envelope.clear();
            serde_json::to_writer(
                &mut envelope,
                &Conversations {
                    items: &[],
                    next: cursor.as_deref(),
                },
            )
            .map_err(|_| Status::InternalFailure)?;
            item_bytes += entry.get().len() + usize::from(!items.is_empty());
            if item_bytes + envelope.len() > MAX_EVENT_BYTES {
                if items.is_empty() {
                    return Err(Status::InternalFailure);
                }
                break;
            }
            items.push(entry);
            next = cursor;
        }
        self.emit(Conversations {
            items: &items,
            next: next.as_deref(),
        })
    }
}
