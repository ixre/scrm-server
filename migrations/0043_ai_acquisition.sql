-- Post-baseline acquisition schema. Also supports AutoMigration=false.
-- Keep existing acquisition data when upgrading an installation that synced models.

CREATE TABLE IF NOT EXISTS crm_acquisition_contact (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    creator_user_id bigint NOT NULL,
    name character varying(128),
    phone character varying(64),
    endpoint_type character varying(32),
    customer_id bigint,
    verified_at timestamp with time zone,
    basis character varying(512)
);

CREATE TABLE IF NOT EXISTS crm_acquisition_contact_link (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    prospect_id bigint NOT NULL,
    contact_id bigint NOT NULL,
    role character varying(16),
    verified_at timestamp with time zone
);

CREATE TABLE IF NOT EXISTS crm_acquisition_event (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    actor_id bigint NOT NULL,
    plan_id bigint,
    target_id bigint,
    contact_id bigint,
    kind character varying(64) NOT NULL,
    request_key character varying(128),
    input_hash character varying(64),
    payload jsonb,
    occurred_at timestamp with time zone,
    endpoint_key character varying(64),
    channel character varying(16),
    purpose character varying(32),
    permission_status character varying(16),
    related_event_id bigint,
    order_id bigint,
    amount_fen bigint,
    reversed boolean
);

CREATE TABLE IF NOT EXISTS crm_acquisition_job (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    plan_id bigint NOT NULL,
    user_id bigint NOT NULL,
    kind character varying(16),
    status character varying(16) NOT NULL,
    input jsonb,
    result jsonb,
    error character varying(512),
    lease_token character varying(64),
    lease_until timestamp with time zone,
    cancel_requested boolean,
    reserved_fen bigint,
    cost_fen bigint,
    cost_known boolean,
    call_started_at timestamp with time zone,
    reserved_candidates bigint,
    call_started boolean
);

CREATE TABLE IF NOT EXISTS crm_acquisition_plan (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    creator_user_id bigint NOT NULL,
    name character varying(128) NOT NULL,
    purpose character varying(32) NOT NULL,
    city character varying(64),
    district character varying(128),
    category character varying(128),
    product character varying(4000),
    "limit" bigint,
    budget_fen bigint
);

CREATE TABLE IF NOT EXISTS crm_acquisition_prospect (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    source character varying(64) NOT NULL,
    source_id character varying(128) NOT NULL,
    entity_kind character varying(32),
    name character varying(255),
    address character varying(512),
    city character varying(64),
    category character varying(128),
    operating_status character varying(16),
    endpoints jsonb,
    evidence jsonb
);

CREATE TABLE IF NOT EXISTS crm_acquisition_target (
    id bigint PRIMARY KEY,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    plan_id bigint NOT NULL,
    prospect_id bigint NOT NULL,
    contact_id bigint,
    purpose character varying(32) NOT NULL,
    owner_user_id bigint,
    status character varying(16) NOT NULL,
    lead_id bigint,
    customer_id bigint,
    canonical_target_id bigint,
    analysis jsonb,
    analysis_key character varying(64),
    appointment_id bigint,
    appointment_at timestamp with time zone,
    appointment_status character varying(16)
);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_contact_link_tenant_id ON crm_acquisition_contact_link USING btree (tenant_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_contact_tenant_id ON crm_acquisition_contact USING btree (tenant_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_event_endpoint_key ON crm_acquisition_event USING btree (endpoint_key);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_event_occurred_at ON crm_acquisition_event USING btree (occurred_at);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_event_tenant_id ON crm_acquisition_event USING btree (tenant_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_job_status ON crm_acquisition_job USING btree (status);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_job_tenant_id ON crm_acquisition_job USING btree (tenant_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_plan_tenant_id ON crm_acquisition_plan USING btree (tenant_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_prospect_tenant_id ON crm_acquisition_prospect USING btree (tenant_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_target_plan_id ON crm_acquisition_target USING btree (plan_id);

CREATE INDEX IF NOT EXISTS idx_crm_acquisition_target_tenant_id ON crm_acquisition_target USING btree (tenant_id);

CREATE UNIQUE INDEX IF NOT EXISTS acq_prospect_source ON crm_acquisition_prospect (tenant_id,source,source_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_target_plan_subject ON crm_acquisition_target (tenant_id,plan_id,prospect_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_contact_relation ON crm_acquisition_contact_link (tenant_id,prospect_id,contact_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_event_request ON crm_acquisition_event (tenant_id,actor_id,kind,request_key) WHERE request_key <> '' AND deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_order_attribution ON crm_acquisition_event (tenant_id,order_id) WHERE kind='order_linked' AND reversed=false AND deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS acq_one_tenant_job ON crm_acquisition_job (tenant_id) WHERE status='running' AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS acq_endpoint_intent ON crm_acquisition_event (tenant_id,endpoint_key,channel,purpose,id DESC) WHERE kind='permission' AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS acq_target_owner ON crm_acquisition_target (tenant_id,owner_user_id,id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS acq_event_target ON crm_acquisition_event (tenant_id,target_id,id DESC) WHERE deleted_at IS NULL;
