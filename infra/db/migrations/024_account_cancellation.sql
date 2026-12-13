CREATE TABLE newim.im_account_cancellations (
  user_id newim.identifier NOT NULL REFERENCES newim.im_users (user_id),
  request_id newim.identifier NOT NULL,
  requested_at timestamptz NOT NULL CHECK (isfinite(requested_at)),
  withdrawn_at timestamptz CHECK (isfinite(withdrawn_at)
    AND withdrawn_at >= requested_at AND withdrawn_at < requested_at + interval '720 hours'),
  PRIMARY KEY (user_id, request_id)
);

CREATE UNIQUE INDEX im_account_cancellations_active_idx
  ON newim.im_account_cancellations (user_id) WHERE withdrawn_at IS NULL;

ALTER TABLE newim.im_session_revocation_events
  DROP CONSTRAINT im_session_revocation_events_reason_check,
  ADD CONSTRAINT im_session_revocation_events_reason_check
    CHECK (reason IN ('device_limit','password_changed','signed_out_all','account_blocked','account_cancellation'));
