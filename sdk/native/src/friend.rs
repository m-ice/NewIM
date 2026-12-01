use crate::{
    Result, Status,
    client::{Client, Work},
};
use newim_protocol::{conversation_sync::decode_error_code, friend};
use newim_sdk_core::connection::Ticket;
use serde_json::json;

pub(crate) struct PendingFriend {
    request_id: String,
    request: friend::Request,
}

impl PendingFriend {
    pub(crate) fn interruption_code(&self) -> &'static str {
        if self.request.writes() {
            "FRIEND_WRITE_UNCONFIRMED"
        } else {
            "FRIEND_UNAVAILABLE"
        }
    }
}

impl Client {
    pub(crate) fn start_friend(
        &mut self,
        request_id: String,
        request: friend::Request,
    ) -> Result<()> {
        if !(1..=128).contains(&request_id.len())
            || !request_id
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        {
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
        if status == 401 {
            self.fail_friend(pending, "AUTH_INVALID_TOKEN")?;
            return self.network_response(ticket, status);
        }
        if (400..500).contains(&status) {
            let code = decode_error_code(body.as_bytes())
                .unwrap_or_else(|_| pending.interruption_code().to_owned());
            return self.fail_friend(pending, &code);
        }
        if status != 200 {
            return self.fail_friend(pending, pending.interruption_code());
        }
        let Ok(result) = pending
            .request
            .decode_result(&self.store.fence().account, body.as_bytes())
        else {
            return self.fail_friend(pending, pending.interruption_code());
        };
        self.emit(
            json!({"type":"friend_result", "requestId":pending.request_id,
                         "operation":pending.request.operation(), "result":result}),
        )
    }

    pub(crate) fn fail_friend(&mut self, pending: &PendingFriend, code: &str) -> Result<()> {
        self.emit(
            json!({"type":"friend_failed", "requestId":pending.request_id,
                         "operation":pending.request.operation(), "code":code}),
        )
    }
}
