CREATE TABLE newim.im_retention_rules (
  category text COLLATE "C" PRIMARY KEY
    CHECK (category IN ('message','media','recall_audit','report_evidence')),
  retention_seconds bigint NOT NULL CHECK (retention_seconds BETWEEN 1 AND 9223372036)
);

CREATE TABLE newim.im_retention_holds (
  user_id newim.identifier NOT NULL REFERENCES newim.im_users (user_id),
  hold_id newim.identifier NOT NULL,
  category text COLLATE "C" NOT NULL
    CHECK (category IN ('all','message','media','recall_audit','report_evidence')),
  PRIMARY KEY (user_id, hold_id)
);

CREATE TABLE newim.im_account_private_cleanup (
  user_id newim.identifier NOT NULL,
  request_id newim.identifier NOT NULL,
  cleared_at timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(cleared_at)),
  PRIMARY KEY (user_id, request_id),
  FOREIGN KEY (user_id, request_id) REFERENCES newim.im_account_cancellations (user_id, request_id)
);
