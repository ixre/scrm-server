CREATE TABLE IF NOT EXISTS crm_deal_target(tenant_id bigint,user_id bigint,month varchar(7),target bigint NOT NULL,PRIMARY KEY(tenant_id,user_id,month));
