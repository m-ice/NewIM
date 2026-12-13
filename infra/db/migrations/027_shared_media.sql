-- Only the information needed to authorize and verify a download survives.
CREATE TABLE newim.im_shared_media (
  media_key newim.identifier PRIMARY KEY,
  conversation_id newim.identifier NOT NULL,
  server_msg_id newim.identifier NOT NULL,
  size_bytes bigint NOT NULL CHECK (size_bytes BETWEEN 1 AND 104857600),
  sha256 bytea NOT NULL CHECK (octet_length(sha256) = 32),
  FOREIGN KEY (conversation_id, server_msg_id)
    REFERENCES newim.im_messages (conversation_id, server_msg_id)
);
