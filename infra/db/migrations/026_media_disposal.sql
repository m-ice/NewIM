CREATE TABLE newim.im_media_disposals (
  media_key newim.identifier PRIMARY KEY,
  user_id newim.identifier NOT NULL,
  request_id newim.identifier NOT NULL,
  cleared_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(cleared_at)),
  FOREIGN KEY (user_id, request_id) REFERENCES newim.im_account_cancellations (user_id, request_id)
);
