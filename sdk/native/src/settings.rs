use crate::{Result, SessionStore, Status, client::Work, codec};
use newim_protocol::conversation_sync::{
    SettingsPatch, decode_error_code, decode_settings_reply, settings_path,
};
use newim_sdk_core::connection::{Event, Ticket};
use serde_json::json;

pub(crate) struct SettingsRequest {
    pub(crate) request_id: String,
    pub(crate) conversation_id: String,
    pub(crate) write: bool,
}

impl SettingsRequest {
    pub(crate) fn interruption_code(&self) -> &'static str {
        if self.write {
            "SYNC_SETTINGS_UNCONFIRMED"
        } else {
            "SYNC_SETTINGS_UNAVAILABLE"
        }
    }
}

fn settings_rejected(status: u16, code: &str) -> bool {
    matches!(
        (status, code),
        (400, "SYNC_INVALID_INPUT")
            | (403, "SYNC_FORBIDDEN")
            | (404, "SYNC_CONVERSATION_NOT_FOUND" | "HTTP_NOT_FOUND")
            | (405, "HTTP_METHOD_NOT_ALLOWED")
            | (
                409,
                "SYNC_ACCOUNT_STATE_CONFLICT" | "SYNC_CONVERSATION_DELETED"
            )
            | (413, "HTTP_BODY_TOO_LARGE")
            | (415, "HTTP_UNSUPPORTED_MEDIA_TYPE")
            | (429, "SYNC_RATE_LIMITED")
    )
}

impl<S: SessionStore> crate::Session<S> {
    pub(crate) fn request_settings(
        &mut self,
        request: SettingsRequest,
        patch: Option<SettingsPatch<'_>>,
    ) -> Result<()> {
        let path = settings_path(&request.conversation_id).map_err(|_| Status::InvalidInput)?;
        let (method, body) = match patch {
            Some(patch) => (
                "PATCH",
                codec::utf8(patch.encode().map_err(|_| Status::InvalidInput)?)?,
            ),
            None => ("GET", String::new()),
        };
        self.authorize_local_read()?;
        let context = self.connection.send_context().ok_or(Status::Busy)?;
        let ticket = Ticket {
            fence: context.fence,
            connection_generation: context.connection_generation,
        };
        if self
            .requests
            .values()
            .any(|work| matches!(work, Work::Settings(..)))
        {
            return Err(Status::Busy);
        }
        self.start_http_request(Work::Settings(ticket, request), method, &path, body)
    }

    pub(crate) fn settings_response(
        &mut self,
        ticket: &Ticket,
        request: &SettingsRequest,
        status: u16,
        body: &str,
    ) -> Result<()> {
        if status == 401 {
            let code = if request.write {
                request.interruption_code()
            } else {
                "AUTH_INVALID_TOKEN"
            };
            self.fail_settings(request, code)?;
            return self.network_response(ticket, status);
        }
        if status != 200 {
            let code = (400..500)
                .contains(&status)
                .then(|| decode_error_code(body.as_bytes()).ok())
                .flatten()
                .filter(|code| settings_rejected(status, code));
            return self.fail_settings(
                request,
                code.as_deref()
                    .unwrap_or_else(|| request.interruption_code()),
            );
        }
        let Ok(reply) = decode_settings_reply(body.as_bytes()) else {
            return self.fail_settings(request, request.interruption_code());
        };
        if request.write && reply.deleted {
            return self.fail_settings(request, request.interruption_code());
        }
        let settings = reply.settings;
        self.emit(json!({
            "type": "conversation_settings",
            "requestId": request.request_id, "conversationId": request.conversation_id,
            "settings": {
                "version": settings.version.to_string(), "pinned": settings.pinned,
                "muted": settings.muted, "draft": settings.draft,
                "clearThroughSeq": settings.clear_through_seq.to_string(), "deleted": reply.deleted,
            },
        }))?;
        if request.write {
            self.update(Event::RefreshDirectory)?;
        }
        Ok(())
    }

    pub(crate) fn fail_settings(&mut self, request: &SettingsRequest, code: &str) -> Result<()> {
        self.emit(json!({
            "type": "conversation_settings_failed",
            "requestId": request.request_id, "conversationId": request.conversation_id,
            "code": code,
        }))
    }
}
