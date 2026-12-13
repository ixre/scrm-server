ALTER TABLE crm_pool_member
 ADD COLUMN IF NOT EXISTS city varchar(64) NOT NULL DEFAULT '',
 ADD COLUMN IF NOT EXISTS region varchar(64) NOT NULL DEFAULT '',
 ADD COLUMN IF NOT EXISTS claim_cooldown_hours integer;
ALTER TABLE crm_pool_rule ADD COLUMN IF NOT EXISTS cooldown_hours jsonb;
