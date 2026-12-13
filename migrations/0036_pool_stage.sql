ALTER TABLE crm_customer ADD COLUMN IF NOT EXISTS stage bigint NOT NULL DEFAULT 1,
 ADD COLUMN IF NOT EXISTS last_follow_at timestamptz;
ALTER TABLE crm_pool_rule ADD COLUMN IF NOT EXISTS stage_days jsonb;
CREATE TABLE IF NOT EXISTS crm_pool_member(
 tenant_id bigint NOT NULL,user_id bigint NOT NULL,level bigint,parent_id bigint,
 private_limit bigint,protect_limit bigint,lock_limit bigint,PRIMARY KEY(tenant_id,user_id));
