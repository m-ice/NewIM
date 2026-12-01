//! Wire types for the authenticated friend endpoints.

use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

use crate::{Error, Object, decimal, field, id, object, scan, version};

pub const MAX_PAGE_ITEMS: usize = 10;
pub const MAX_RESPONSE_BYTES: usize = 480 * 1024;
const MAX_TEXT_BYTES: usize = 512;

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Decision {
    Accept,
    Reject,
}

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Direction {
    Incoming,
    Outgoing,
}

#[derive(Deserialize)]
#[serde(
    tag = "operation",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
pub enum Request {
    Apply {
        request_id: String,
        peer_id: String,
        message: Option<String>,
    },
    Respond {
        applicant_id: String,
        request_id: String,
        decision: Decision,
    },
    ListApplications {
        direction: Direction,
        after_applicant_id: Option<String>,
        after_request_id: Option<String>,
        limit: Option<usize>,
    },
    List {
        after_peer_id: Option<String>,
        limit: Option<usize>,
        #[serde(default)]
        exclude_blocked: bool,
    },
    Remark {
        peer_id: String,
        remark: String,
    },
    Remove {
        peer_id: String,
    },
    Changes {
        after_revision: String,
        limit: Option<usize>,
    },
}

fn text(value: &str, maximum: usize) -> bool {
    value.len() <= maximum && !value.as_bytes().contains(&0)
}

fn revision(value: &str) -> Option<i64> {
    if !decimal(value) {
        return None;
    }
    value.parse().ok()
}

fn limit(value: Option<usize>) -> Result<usize, Error> {
    let value = value.unwrap_or(MAX_PAGE_ITEMS);
    if !(1..=MAX_PAGE_ITEMS).contains(&value) {
        return Err(Error::InvalidMessage);
    }
    Ok(value)
}

impl Request {
    pub fn operation(&self) -> &'static str {
        match self {
            Self::Apply { .. } => "apply",
            Self::Respond { .. } => "respond",
            Self::ListApplications { .. } => "list_applications",
            Self::List { .. } => "list",
            Self::Remark { .. } => "remark",
            Self::Remove { .. } => "remove",
            Self::Changes { .. } => "changes",
        }
    }

    pub fn writes(&self) -> bool {
        matches!(
            self,
            Self::Apply { .. } | Self::Respond { .. } | Self::Remark { .. } | Self::Remove { .. }
        )
    }

    pub fn encode(&self) -> Result<(&'static str, String), Error> {
        let (path, body) = match self {
            Self::Apply {
                request_id,
                peer_id,
                message,
            } if id(request_id)
                && id(peer_id)
                && message
                    .as_deref()
                    .is_none_or(|value| text(value, MAX_TEXT_BYTES)) =>
            {
                (
                    "/api/v1/friends/applications",
                    json!({
                        "requestId": request_id, "peerId": peer_id, "message": message.as_deref().unwrap_or("")
                    }),
                )
            }
            Self::Respond {
                applicant_id,
                request_id,
                decision,
            } if id(applicant_id) && id(request_id) => (
                "/api/v1/friends/applications/respond",
                json!({"applicantId": applicant_id, "requestId": request_id, "decision": decision}),
            ),
            Self::ListApplications {
                direction,
                after_applicant_id,
                after_request_id,
                limit: size,
            } if after_applicant_id.is_some() == after_request_id.is_some()
                && after_applicant_id.as_deref().is_none_or(id)
                && after_request_id.as_deref().is_none_or(id) =>
            {
                (
                    "/api/v1/friends/applications/list",
                    json!({
                        "direction": direction, "afterApplicantId": after_applicant_id.as_deref().unwrap_or(""),
                        "afterRequestId": after_request_id.as_deref().unwrap_or(""), "limit": limit(*size)?
                    }),
                )
            }
            Self::List {
                after_peer_id,
                limit: size,
                exclude_blocked,
            } if after_peer_id.as_deref().is_none_or(id) => (
                "/api/v1/friends/list",
                json!({
                    "afterPeerId": after_peer_id.as_deref().unwrap_or(""),
                    "limit": limit(*size)?, "excludeBlocked": exclude_blocked
                }),
            ),
            Self::Remark { peer_id, remark } if id(peer_id) && text(remark, MAX_TEXT_BYTES) => (
                "/api/v1/friends/remark",
                json!({"peerId": peer_id, "remark": remark}),
            ),
            Self::Remove { peer_id } if id(peer_id) => {
                ("/api/v1/friends/remove", json!({"peerId": peer_id}))
            }
            Self::Changes {
                after_revision,
                limit: size,
            } if revision(after_revision).is_some() => (
                "/api/v1/friends/changes",
                json!({"afterRevision": after_revision, "limit": limit(*size)?}),
            ),
            _ => return Err(Error::InvalidMessage),
        };
        Ok((
            path,
            serde_json::to_string(&body).map_err(|_| Error::InvalidJson)?,
        ))
    }

    pub fn decode_result(&self, account: &str, input: &[u8]) -> Result<Value, Error> {
        scan::check_with_limits(input, MAX_RESPONSE_BYTES, crate::MAX_DEPTH)?;
        let fields = object(std::str::from_utf8(input).map_err(|_| Error::InvalidJson)?)?;
        if version(&fields, "version")? != 1 {
            return Err(Error::UnsupportedVersion);
        }
        match self {
            Self::Apply {
                request_id,
                peer_id,
                ..
            } => {
                let application: Application = read(&fields, "application")?;
                if !application.valid()
                    || application.request_id != *request_id
                    || application.applicant_id != account
                    || application.recipient_id != *peer_id
                {
                    return Err(Error::InvalidMessage);
                }
                Ok(json!({"application": application}))
            }
            Self::Respond {
                applicant_id,
                request_id,
                decision,
            } => {
                let application: Application = read(&fields, "application")?;
                let expected = match decision {
                    Decision::Accept => State::Accepted,
                    Decision::Reject => State::Rejected,
                };
                if !application.valid()
                    || application.request_id != *request_id
                    || application.applicant_id != *applicant_id
                    || application.recipient_id != account
                    || application.state != expected
                {
                    return Err(Error::InvalidMessage);
                }
                Ok(json!({"application": application}))
            }
            Self::ListApplications {
                direction,
                after_applicant_id,
                after_request_id,
                limit: size,
            } => {
                let page: Page<Application> = read(&fields, "page")?;
                page.validate(limit(*size)?)?;
                let mut previous = (
                    after_applicant_id.as_deref().unwrap_or(""),
                    after_request_id.as_deref().unwrap_or(""),
                );
                for item in &page.items {
                    let key = (item.applicant_id.as_str(), item.request_id.as_str());
                    let owner = match direction {
                        Direction::Incoming => &item.recipient_id,
                        Direction::Outgoing => &item.applicant_id,
                    };
                    if owner != account || !item.valid() || key <= previous {
                        return Err(Error::InvalidMessage);
                    }
                    previous = key;
                }
                Ok(json!({"page": page}))
            }
            Self::List {
                after_peer_id,
                limit: size,
                ..
            } => {
                let page: Page<Edge> = read(&fields, "page")?;
                page.validate(limit(*size)?)?;
                let mut previous = after_peer_id.as_deref().unwrap_or("");
                for item in &page.items {
                    let key = item.profile.user_id.as_str();
                    if !item.valid(account) || key <= previous {
                        return Err(Error::InvalidMessage);
                    }
                    previous = key;
                }
                Ok(json!({"page": page}))
            }
            Self::Remark { peer_id, remark } => {
                let edge: Edge = read(&fields, "friend")?;
                if !edge.valid(account)
                    || edge.profile.user_id != *peer_id
                    || edge.remark != *remark
                {
                    return Err(Error::InvalidMessage);
                }
                Ok(json!({"friend": edge}))
            }
            Self::Remove { .. } => {
                let removed: bool = read(&fields, "removed")?;
                Ok(json!({"removed": removed}))
            }
            Self::Changes {
                after_revision,
                limit: size,
            } => {
                let page: Page<Change> = read(&fields, "page")?;
                let head = page.validate(limit(*size)?)?;
                let mut applied = revision(after_revision).ok_or(Error::InvalidMessage)?;
                for item in &page.items {
                    applied = applied.checked_add(1).ok_or(Error::InvalidMessage)?;
                    if revision(&item.revision) != Some(applied) || !item.valid(account) {
                        return Err(Error::InvalidMessage);
                    }
                }
                if (page.has_more && applied >= head) || (!page.has_more && applied != head) {
                    return Err(Error::InvalidMessage);
                }
                Ok(json!({"page": page}))
            }
        }
    }
}

fn read<T: DeserializeOwned>(fields: &Object, name: &str) -> Result<T, Error> {
    serde_json::from_str(field(fields, name)?.get()).map_err(|_| Error::InvalidMessage)
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Page<T> {
    items: Vec<T>,
    latest_revision: String,
    has_more: bool,
}

impl<T> Page<T> {
    fn validate(&self, limit: usize) -> Result<i64, Error> {
        if self.items.len() > limit || (self.has_more && self.items.len() != limit) {
            return Err(Error::InvalidMessage);
        }
        revision(&self.latest_revision).ok_or(Error::InvalidMessage)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum State {
    Pending,
    Accepted,
    Rejected,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Application {
    request_id: String,
    applicant_id: String,
    recipient_id: String,
    message: String,
    state: State,
}

impl Application {
    fn valid(&self) -> bool {
        id(&self.request_id)
            && id(&self.applicant_id)
            && id(&self.recipient_id)
            && self.applicant_id != self.recipient_id
            && text(&self.message, MAX_TEXT_BYTES)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Profile {
    user_id: String,
    nickname: String,
    face_url: String,
    ex: String,
}

#[derive(Deserialize, Serialize)]
struct Edge {
    profile: Profile,
    remark: String,
}

impl Edge {
    fn valid(&self, account: &str) -> bool {
        let profile = &self.profile;
        id(&profile.user_id)
            && profile.user_id != account
            && text(&profile.nickname, 128)
            && text(&profile.face_url, 2048)
            && text(&profile.ex, 4096)
            && text(&self.remark, MAX_TEXT_BYTES)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum ChangeKind {
    ApplicationChanged,
    FriendUpserted,
    FriendRemoved,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Change {
    revision: String,
    kind: ChangeKind,
    peer_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    application: Option<Application>,
    #[serde(skip_serializing_if = "Option::is_none")]
    friend: Option<Edge>,
}

impl Change {
    fn valid(&self, account: &str) -> bool {
        if !id(&self.peer_id) || self.peer_id == account {
            return false;
        }
        match (&self.kind, &self.application, &self.friend) {
            (ChangeKind::ApplicationChanged, Some(application), None) => {
                application.valid()
                    && ((application.applicant_id == account
                        && application.recipient_id == self.peer_id)
                        || (application.recipient_id == account
                            && application.applicant_id == self.peer_id))
            }
            (ChangeKind::FriendUpserted, None, Some(edge)) => {
                edge.valid(account) && edge.profile.user_id == self.peer_id
            }
            (ChangeKind::FriendRemoved, None, None) => true,
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(value: Value) -> Request {
        serde_json::from_value(value).expect("valid test command")
    }

    #[test]
    fn each_operation_has_a_fixed_path() {
        let requests = [
            (
                json!({"operation":"apply","requestId":"one","peerId":"bob"}),
                "/api/v1/friends/applications",
            ),
            (
                json!({"operation":"respond","requestId":"one","applicantId":"bob","decision":"reject"}),
                "/api/v1/friends/applications/respond",
            ),
            (
                json!({"operation":"list_applications","direction":"incoming"}),
                "/api/v1/friends/applications/list",
            ),
            (
                json!({"operation":"list","limit":1}),
                "/api/v1/friends/list",
            ),
            (
                json!({"operation":"remark","peerId":"bob","remark":""}),
                "/api/v1/friends/remark",
            ),
            (
                json!({"operation":"remove","peerId":"bob"}),
                "/api/v1/friends/remove",
            ),
            (
                json!({"operation":"changes","afterRevision":"9223372036854775807"}),
                "/api/v1/friends/changes",
            ),
        ];
        for (request_json, expected) in requests {
            assert_eq!(request(request_json).encode().unwrap().0, expected);
        }
    }

    #[test]
    fn rejects_partial_cursor_and_noncanonical_revisions() {
        let invalid = [
            json!({"operation":"apply","requestId":"id","peerId":"../unexpected"}),
            json!({"operation":"remark","peerId":"bob","remark":"字".repeat(171)}),
            json!({"operation":"list","limit":MAX_PAGE_ITEMS + 1}),
            json!({"operation":"list_applications","direction":"incoming","afterApplicantId":"bob"}),
            json!({"operation":"changes","afterRevision":"00"}),
            json!({"operation":"changes","afterRevision":"9223372036854775808"}),
        ];
        for value in invalid {
            assert_eq!(request(value).encode(), Err(Error::InvalidMessage));
        }
        assert!(
            serde_json::from_value::<Request>(json!({
                "operation":"list","url":"/api/v1/elsewhere"
            }))
            .is_err()
        );
    }

    #[test]
    fn results_bind_to_the_account_and_contiguous_revisions() {
        let apply = request(json!({"operation":"apply","peerId":"bob","requestId":"request_1"}));
        let other = br#"{"version":1,"application":{"requestId":"request_1","applicantId":"eve","recipientId":"bob","message":"","state":"pending"}}"#;
        assert_eq!(
            apply.decode_result("alice", other),
            Err(Error::InvalidMessage)
        );
        let changes = request(json!({"operation":"changes","afterRevision":"5","limit":1}));
        let wrong = br#"{"version":1,"page":{"items":[{"revision":"7","kind":"friend_removed","peerId":"bob"}],"latestRevision":"7","hasMore":false}}"#;
        assert_eq!(
            changes.decode_result("alice", wrong),
            Err(Error::InvalidMessage)
        );
        let first = br#"{"version":1,"page":{"items":[{"revision":"6","kind":"friend_removed","peerId":"bob"}],"latestRevision":"7","hasMore":true}}"#;
        assert_eq!(
            changes.decode_result("alice", first).unwrap()["page"]["items"][0]["revision"],
            "6"
        );
    }

    #[test]
    fn friend_lists_reject_rows_at_or_before_the_current_cursor() {
        let list = request(json!({"operation":"list", "afterPeerId":"bob"}));
        let edge =
            |id| json!({"profile":{"userId":id,"nickname":"","faceUrl":"","ex":""},"remark":""});
        for items in [
            vec![edge("amy")],
            vec![edge("carol"), edge("carol")],
            vec![edge("dan"), edge("carol")],
        ] {
            let body = serde_json::to_vec(&json!({"version":1,
                "page":{"items":items,"latestRevision":"3","hasMore":false}}))
            .unwrap();
            assert_eq!(
                list.decode_result("alice", &body),
                Err(Error::InvalidMessage)
            );
        }

        let apps = request(
            json!({"operation":"list_applications","direction":"incoming",
                                  "afterApplicantId":"bob","afterRequestId":"two"}),
        );
        let app = |id| {
            json!({"requestId":id,"applicantId":"bob","recipientId":"alice",
                              "message":"","state":"pending"})
        };
        for items in [
            vec![app("one")],
            vec![app("yes"), app("yes")],
            vec![app("yes"), app("why")],
        ] {
            let body = serde_json::to_vec(&json!({"version":1,
                "page":{"items":items,"latestRevision":"3","hasMore":false}}))
            .unwrap();
            assert_eq!(
                apps.decode_result("alice", &body),
                Err(Error::InvalidMessage)
            );
        }
    }

    #[test]
    fn ten_maximally_escaped_profiles_fit_the_existing_response_bound() {
        let fields = (0..MAX_PAGE_ITEMS)
            .map(|index| {
                json!({
                    "profile":{"userId":format!("friend_{index}"), "nickname":"\u{1}".repeat(128),
                               "faceUrl":"\u{1}".repeat(2048),"ex":"\u{1}".repeat(4096)},
                    "remark":"\u{1}".repeat(512),
                })
            })
            .collect::<Vec<_>>();
        let body = serde_json::to_vec(&json!({"version":1,
            "page":{"items":fields,"latestRevision":"10","hasMore":false}}))
        .unwrap();
        assert!(body.len() < MAX_RESPONSE_BYTES);
        let request = request(json!({"operation":"list"}));
        assert_eq!(
            request.decode_result("alice", &body).unwrap()["page"]["items"]
                .as_array()
                .unwrap()
                .len(),
            MAX_PAGE_ITEMS
        );
    }
}
