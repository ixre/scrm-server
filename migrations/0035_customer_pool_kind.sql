ALTER TABLE crm_customer ADD COLUMN IF NOT EXISTS pool_kind varchar(16) NOT NULL DEFAULT 'legacy';
