use crate::{
    Result, SessionStore, Status,
    client::{Client, Work},
    friend_sync::FriendSyncStep,
};
use newim_protocol::{conversation_sync::decode_error_code, friend};
use newim_sdk_core::connection::Ticket;
use serde_json::json;

pub(crate) struct PendingFriend {
    request_id: String,
    request: friend::Request,
    sync: Option<FriendSyncStep>,
}

fn known_failure(status: u16, code: &str) -> bool {
    matches!(
        (status, code),
        (400, "FRIEND_INVALID_INPUT")
            | (401, "AUTH_INVALID_TOKEN")
            | (404, "FRIEND_NOT_FOUND" | "HTTP_NOT_FOUND")
            | (405, "HTTP_METHOD_NOT_ALLOWED")
            | (
                409,
                "FRIEND_APPLICATION_PENDING" | "FRIEND_APPLICATION_CONFLICT"
            )
            | (413, "HTTP_BODY_TOO_LARGE")
            | (415, "HTTP_UNSUPPORTED_MEDIA_TYPE")
            | (429, "FRIEND_RATE_LIMITED")
    )
}

impl PendingFriend {
    fn operation(&self) -> &'static str {
        if self.sync.is_some() {
            "sync"
        } else {
            self.request.operation()
        }
    }

    pub(crate) fn interruption_code(&self) -> &'static str {
        if self.request.writes() {
            "FRIEND_WRITE_UNCONFIRMED"
        } else {
            "FRIEND_UNAVAILABLE"
        }
    }
}

pub(crate) fn valid_request_id(request_id: &str) -> bool {
    (1..=128).contains(&request_id.len())
        && request_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
}

impl<S: SessionStore> Client<S> {
    pub(crate) fn start_friend(
        &mut self,
        request_id: String,
        request: friend::Request,
    ) -> Result<()> {
        self.start_friend_request(request_id, request, None)
    }

    pub(crate) fn start_friend_request(
        &mut self,
        request_id: String,
        request: friend::Request,
        sync: Option<FriendSyncStep>,
    ) -> Result<()> {
        if !valid_request_id(&request_id) {
            return Err(Status::InvalidInput);
        }
        let (path, body) = request.encode().map_err(|_| Status::InvalidInput)?;
        let context = self.connection.send_context().ok_or(Status::Busy)?;
        if self
            .requests
            .values()
            .any(|work| matches!(work, Work::Friend(..)))
        {
            return Err(Status::Busy);
        }
        let ticket = Ticket {
            fence: context.fence,
            connection_generation: context.connection_generation,
        };
        self.start_http(
            Work::Friend(
                ticket,
                PendingFriend {
                    request_id,
                    request,
                    sync,
                },
            ),
            path,
            body,
        )
    }

    pub(crate) fn friend_response(
        &mut self,
        ticket: &Ticket,
        pending: &PendingFriend,
        status: u16,
        body: &str,
    ) -> Result<()> {
        if status != 200 {
            let code = (400..500)
                .contains(&status)
                .then(|| decode_error_code(body.as_bytes()).ok())
                .flatten()
                .filter(|code| known_failure(status, code));
            self.fail_friend(
                pending,
                code.as_deref()
                    .unwrap_or_else(|| pending.interruption_code()),
            )?;
            if status == 401 {
                return self.network_response(ticket, status);
            }
            return Ok(());
        }
        let Ok(result) = pending
            .request
            .decode_result(&self.store.current_fence().account, body.as_bytes())
        else {
            return self.fail_friend(pending, pending.interruption_code());
        };
        if let Some(step) = &pending.sync {
            return match self.commit_friend_page(&ticket.fence, step, &result) {
                Ok((revision, has_more)) => self.emit(json!({
                    "type":"friends_synced", "requestId":pending.request_id,
                    "revision":revision.map(|r| r.to_string()), "hasMore":has_more,
                })),
                Err(_) => self.fail_friend(pending, "FRIEND_CACHE_UNAVAILABLE"),
            };
        }
        self.emit(
            json!({"type":"friend_result", "requestId":pending.request_id,
                         "operation":pending.operation(), "result":result}),
        )
    }

    pub(crate) fn fail_friend(&mut self, pending: &PendingFriend, code: &str) -> Result<()> {
        self.emit(
            json!({"type":"friend_failed", "requestId":pending.request_id,
                         "operation":pending.operation(), "code":code}),
        )
    }
}
