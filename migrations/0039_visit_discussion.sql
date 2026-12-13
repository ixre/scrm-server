CREATE TABLE IF NOT EXISTS crm_visit_comment (
 id bigint PRIMARY KEY,tenant_id bigint NOT NULL,user_id bigint NOT NULL, recipient_id bigint NOT NULL,
 kind text NOT NULL,record_id bigint NOT NULL,content text NOT NULL,created_at timestamptz,read_at timestamptz);
CREATE INDEX IF NOT EXISTS idx_visit_thread ON crm_visit_comment(tenant_id,kind,record_id);
