-- Tables are created by models.AutoMigrate before this migration, including new installations.
CREATE UNIQUE INDEX IF NOT EXISTS acq_prospect_source ON crm_acquisition_prospect (tenant_id,source,source_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_target_plan_subject ON crm_acquisition_target (tenant_id,plan_id,prospect_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_contact_relation ON crm_acquisition_contact_link (tenant_id,prospect_id,contact_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_event_request ON crm_acquisition_event (tenant_id,actor_id,kind,request_key) WHERE request_key <> '' AND deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_order_attribution ON crm_acquisition_event (tenant_id,order_id) WHERE kind='order_linked' AND reversed=false AND deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_one_tenant_job ON crm_acquisition_job (tenant_id) WHERE status='running' AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS acq_endpoint_intent ON crm_acquisition_event (tenant_id,endpoint_key,channel,purpose,id DESC) WHERE kind='permission' AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS acq_target_owner ON crm_acquisition_target (tenant_id,owner_user_id,id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS acq_event_target ON crm_acquisition_event (tenant_id,target_id,id DESC) WHERE deleted_at IS NULL;
