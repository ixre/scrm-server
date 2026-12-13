ALTER TABLE crm_followup ADD COLUMN IF NOT EXISTS stage_after bigint NOT NULL DEFAULT 0;
ALTER TABLE crm_signin ALTER COLUMN customer_id DROP NOT NULL;
ALTER TABLE crm_signin ADD COLUMN IF NOT EXISTS visit_kind text, ADD COLUMN IF NOT EXISTS stage_after bigint NOT NULL DEFAULT 0;
CREATE TABLE IF NOT EXISTS crm_visit_receipt (tenant_id bigint,user_id bigint,request_id text,record_id bigint NOT NULL,digest text NOT NULL,PRIMARY KEY(tenant_id,user_id,request_id));
CREATE TABLE IF NOT EXISTS crm_visit_photo (id bigint PRIMARY KEY,tenant_id bigint NOT NULL,signin_id bigint NOT NULL,content bytea NOT NULL);
