-- Fresh PostgreSQL schema after legacy migrations 0001–0040.
-- The runner supplies schema_migrations and the transaction.
-- Functions refer to tables created later in this snapshot.
SET LOCAL check_function_bodies = off;

CREATE EXTENSION IF NOT EXISTS zhparser;

CREATE EXTENSION IF NOT EXISTS btree_gin;

CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE FUNCTION enforce_legacy_tenant() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    mapped_tenant bigint;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.ext_corp_id IS DISTINCT FROM OLD.ext_corp_id OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id THEN
            RAISE EXCEPTION 'Enterprise and tenant ownership cannot be changed for %', TG_TABLE_NAME USING ERRCODE='23514';
        END IF;
        RETURN NEW;
    END IF;
    SELECT entity_id INTO mapped_tenant FROM channel_link
    WHERE channel='wecom' AND entity_type='tenant' AND deleted_at IS NULL
      AND ext_id=rtrim(NEW.ext_corp_id::text);
    IF mapped_tenant IS NULL THEN
        RAISE EXCEPTION 'Configure a valid WeCom tenant mapping before writing %', TG_TABLE_NAME USING ERRCODE='23514';
    END IF;
    IF NEW.tenant_id IS NOT NULL AND NEW.tenant_id <> mapped_tenant THEN
        RAISE EXCEPTION 'Tenant does not own the enterprise for %', TG_TABLE_NAME USING ERRCODE='23514';
    END IF;
    NEW.tenant_id := mapped_tenant;
    RETURN NEW;
END
$$;

CREATE FUNCTION enforce_plan_quota() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    t tenant%ROWTYPE;
    p plan%ROWTYPE;
    cap integer;
    override_cap integer;
    used bigint;
BEGIN
    IF NEW.deleted_at IS NOT NULL THEN RETURN NEW; END IF;
    IF TG_TABLE_NAME = 'user' THEN
        IF NEW.status <> 1 THEN RETURN NEW; END IF;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.tenant_id IS DISTINCT FROM OLD.tenant_id THEN
            RAISE EXCEPTION '不能修改数据所属租户';
        END IF;
        IF OLD.deleted_at IS NULL THEN
            IF TG_TABLE_NAME <> 'user' THEN RETURN NEW; END IF;
            IF OLD.status = 1 THEN RETURN NEW; END IF;
        END IF;
    END IF;
    SELECT * INTO t FROM tenant WHERE id=NEW.tenant_id AND deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND OR t.status <> 1 THEN RAISE EXCEPTION '企业不存在或已停用'; END IF;
    IF t.expire_at IS NOT NULL AND t.expire_at <= clock_timestamp() THEN
        RAISE EXCEPTION '企业套餐已到期，请先续费';
    END IF;
    SELECT * INTO p FROM plan WHERE code=t.plan AND deleted_at IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION '企业套餐不存在，请联系平台管理员'; END IF;
    IF TG_TABLE_NAME = 'user' THEN cap := p.max_users; override_cap := t.max_users;
    ELSE cap := p.max_customers; override_cap := t.max_customers; END IF;
    IF cap < 0 OR override_cap < 0 THEN RAISE EXCEPTION '套餐配额配置无效'; END IF;
    IF override_cap > 0 AND (cap = 0 OR override_cap < cap) THEN cap := override_cap; END IF;
    IF cap = 0 THEN RETURN NEW; END IF;
    -- An INSERT ... ON CONFLICT targeting an already occupied slot is not growth.
    IF TG_OP = 'INSERT' THEN
        IF TG_TABLE_NAME = 'user' THEN
            IF EXISTS (SELECT 1 FROM "user" WHERE id=NEW.id AND tenant_id=NEW.tenant_id AND deleted_at IS NULL AND status=1) THEN RETURN NEW; END IF;
        ELSE
            IF EXISTS (SELECT 1 FROM crm_customer WHERE id=NEW.id AND tenant_id=NEW.tenant_id AND deleted_at IS NULL) THEN RETURN NEW; END IF;
        END IF;
    END IF;
    IF TG_TABLE_NAME = 'user' THEN
        SELECT count(*) INTO used FROM "user" WHERE tenant_id=NEW.tenant_id AND deleted_at IS NULL AND status=1;
    ELSE
        SELECT count(*) INTO used FROM crm_customer WHERE tenant_id=NEW.tenant_id AND deleted_at IS NULL;
    END IF;
    IF used >= cap THEN
        IF TG_TABLE_NAME = 'user' THEN RAISE EXCEPTION '当前套餐用户数已达上限(%)，请升级套餐或停用多余账号', cap;
        ELSE RAISE EXCEPTION '当前套餐客户数已达上限(%)，请升级套餐或删除多余客户', cap; END IF;
    END IF;
    RETURN NEW;
END
$$;

CREATE FUNCTION invalidate_account_sessions() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.password IS DISTINCT FROM OLD.password OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at THEN
        NEW.auth_version := OLD.auth_version + 1;
    ELSIF NEW.auth_version < OLD.auth_version THEN
        RAISE EXCEPTION 'session version cannot decrease';
    END IF;
    IF TG_TABLE_NAME = 'user' THEN
        IF NEW.role_id IS DISTINCT FROM OLD.role_id AND NEW.auth_version=OLD.auth_version THEN NEW.auth_version := OLD.auth_version + 1; END IF;
    END IF;
    RETURN NEW;
END
$$;

CREATE FUNCTION invalidate_staff_sessions() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status OR NEW.role_id IS DISTINCT FROM OLD.role_id
       OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at THEN
        NEW.auth_version := OLD.auth_version + 1;
    ELSIF NEW.auth_version < OLD.auth_version THEN
        RAISE EXCEPTION 'session version cannot decrease';
    END IF;
    RETURN NEW;
END
$$;

CREATE FUNCTION protect_mapped_tenant() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP='UPDATE' AND NEW.id IS NOT DISTINCT FROM OLD.id THEN RETURN NEW; END IF;
    IF EXISTS (SELECT 1 FROM channel_link WHERE tenant_id=OLD.id AND channel='wecom' AND entity_type='tenant' AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Tenant has a WeCom enterprise mapping and cannot be physically deleted' USING ERRCODE='23514';
    END IF;
    IF TG_OP='DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END
$$;

CREATE FUNCTION protect_wecom_tenant_mapping() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP <> 'INSERT' THEN
        IF OLD.channel='wecom' AND OLD.entity_type='tenant' AND OLD.deleted_at IS NULL THEN
            IF TG_OP='DELETE' THEN
                RAISE EXCEPTION 'WeCom enterprise ownership cannot be deleted' USING ERRCODE='23514';
            END IF;
            IF NEW.channel IS DISTINCT FROM OLD.channel OR NEW.entity_type IS DISTINCT FROM OLD.entity_type
               OR NEW.ext_id IS DISTINCT FROM OLD.ext_id OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
               OR NEW.entity_id IS DISTINCT FROM OLD.entity_id OR NEW.deleted_at IS NOT NULL THEN
                RAISE EXCEPTION 'WeCom enterprise ownership cannot be reassigned or removed' USING ERRCODE='23514';
            END IF;
        END IF;
    END IF;
    IF TG_OP='DELETE' THEN RETURN OLD; END IF;
    IF NEW.channel='wecom' AND NEW.entity_type='tenant' AND NEW.deleted_at IS NULL THEN
        IF NEW.ext_id IS NULL OR btrim(NEW.ext_id)='' OR NEW.ext_id <> btrim(NEW.ext_id)
           OR COALESCE(NEW.ext_corp_id,'') NOT IN ('',NEW.ext_id)
           OR NEW.tenant_id IS DISTINCT FROM NEW.entity_id OR NEW.entity_id IS NULL THEN
            RAISE EXCEPTION 'Invalid WeCom tenant mapping' USING ERRCODE='23514';
        END IF;
        PERFORM id FROM tenant WHERE id=NEW.entity_id FOR KEY SHARE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'WeCom mapping tenant does not exist' USING ERRCODE='23514';
        END IF;
    END IF;
    RETURN NEW;
END
$$;

CREATE TEXT SEARCH CONFIGURATION chinese (
    PARSER = zhparser );

ALTER TEXT SEARCH CONFIGURATION chinese
    ADD MAPPING FOR a WITH simple;

ALTER TEXT SEARCH CONFIGURATION chinese
    ADD MAPPING FOR e WITH simple;

ALTER TEXT SEARCH CONFIGURATION chinese
    ADD MAPPING FOR i WITH simple;

ALTER TEXT SEARCH CONFIGURATION chinese
    ADD MAPPING FOR l WITH simple;

ALTER TEXT SEARCH CONFIGURATION chinese
    ADD MAPPING FOR n WITH simple;

ALTER TEXT SEARCH CONFIGURATION chinese
    ADD MAPPING FOR v WITH simple;

CREATE TABLE channel_link (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    channel character varying(32),
    entity_type character varying(32),
    entity_id bigint,
    ext_id character varying(128),
    ext_corp_id character varying(128)
);

COMMENT ON COLUMN channel_link.id IS '''ID''';

COMMENT ON COLUMN channel_link.created_at IS '''创建时间''';

COMMENT ON COLUMN channel_link.updated_at IS '''更新时间''';

COMMENT ON COLUMN channel_link.deleted_at IS '''删除时间''';

COMMENT ON COLUMN channel_link.tenant_id IS '本地租户ID';

COMMENT ON COLUMN channel_link.channel IS '渠道标识,如 wecom';

COMMENT ON COLUMN channel_link.entity_type IS '实体类型 tenant/user/customer';

COMMENT ON COLUMN channel_link.entity_id IS '本地实体主键';

COMMENT ON COLUMN channel_link.ext_id IS '渠道外部ID(如企微 external_userid)';

COMMENT ON COLUMN channel_link.ext_corp_id IS '渠道外部企业ID(如企微 corp_id)';

CREATE TABLE chat_msg (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    msg_id character(128),
    action character(8),
    "from" character(64),
    to_list jsonb,
    room_id character(128),
    msg_time bigint,
    msg_type character varying(64),
    content_text text,
    seq bigint,
    session_id character(128),
    session_type character(64),
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN chat_msg.id IS '''ID''';

COMMENT ON COLUMN chat_msg.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN chat_msg.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN chat_msg.msg_id IS '外部消息ID';

COMMENT ON COLUMN chat_msg.action IS '消息动作，目前有send(发送消息)/recall(撤回消息)/switch(切换企业日志)三种类型';

COMMENT ON COLUMN chat_msg."from" IS '消息发送方id。同一企业内容为userid，非相同企业为external_userid。消息如果是机器人发出，也为external_userid';

COMMENT ON COLUMN chat_msg.to_list IS '消息接收方列表';

COMMENT ON COLUMN chat_msg.room_id IS '群聊消息的群id。如果是单聊则为空';

COMMENT ON COLUMN chat_msg.msg_time IS '消息发送时间戳，utc时间，ms单位。';

COMMENT ON COLUMN chat_msg.msg_type IS '文本消息为：text';

COMMENT ON COLUMN chat_msg.content_text IS '聊天的文本内容';

COMMENT ON COLUMN chat_msg.seq IS '消息的seq值，标识消息的序号。再次拉取需要带上上次回包中最大的seq。Uint64类型，范围0-pow(2,64)-1';

COMMENT ON COLUMN chat_msg.session_id IS '消息的会话ID,相同收发方的会话ID相同';

COMMENT ON COLUMN chat_msg.session_type IS '会话类型';

CREATE TABLE chat_msg_content (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    chat_msg_id bigint,
    content_type text,
    content text,
    file_url text,
    file_name text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN chat_msg_content.id IS '''ID''';

COMMENT ON COLUMN chat_msg_content.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN chat_msg_content.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN chat_msg_content.chat_msg_id IS '内部消息ID';

COMMENT ON COLUMN chat_msg_content.content_type IS '消息类型';

COMMENT ON COLUMN chat_msg_content.content IS ' 非文字类型的消息内容';

COMMENT ON COLUMN chat_msg_content.file_url IS ' 文件下载地址';

COMMENT ON COLUMN chat_msg_content.file_name IS ' 文件名';

COMMENT ON COLUMN chat_msg_content.created_at IS '''创建时间''';

COMMENT ON COLUMN chat_msg_content.updated_at IS '''更新时间''';

COMMENT ON COLUMN chat_msg_content.deleted_at IS '''删除时间''';

CREATE TABLE contact_way (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name character varying(255),
    config_id text,
    group_id bigint,
    qr_code text,
    remark text,
    skip_verify bigint DEFAULT 1,
    state text,
    add_customer_count bigint DEFAULT 0,
    auto_reply_type bigint DEFAULT 1,
    auto_reply jsonb,
    customer_desc text,
    customer_desc_enable bigint,
    customer_remark text,
    customer_remark_enable bigint,
    daily_add_customer_limit_enable bigint,
    daily_add_customer_limit bigint,
    schedule_enable bigint,
    staff_control_enable bigint,
    auto_tag_enable bigint,
    customer_tag_ext_ids jsonb,
    auto_skip_verify_enable bigint DEFAULT 1,
    skip_verify_start_time time(3) without time zone,
    skip_verify_end_time time(3) without time zone,
    ext_staff_ids jsonb,
    nickname_block_enable bigint,
    nickname_block_list jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN contact_way.id IS '''ID''';

COMMENT ON COLUMN contact_way.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN contact_way.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN contact_way.name IS '''渠道码名称''';

COMMENT ON COLUMN contact_way.config_id IS '渠道码配置ID';

COMMENT ON COLUMN contact_way.group_id IS '活码分组ID';

COMMENT ON COLUMN contact_way.qr_code IS '联系二维码的URL';

COMMENT ON COLUMN contact_way.remark IS '渠道码的备注信息';

COMMENT ON COLUMN contact_way.skip_verify IS '外部客户添加时是否无需验证，假布尔类型';

COMMENT ON COLUMN contact_way.state IS '企业自定义的state参数';

COMMENT ON COLUMN contact_way.add_customer_count IS '扫码添加人次';

COMMENT ON COLUMN contact_way.auto_reply_type IS '''欢迎语类型：1，渠道欢迎语；2, 渠道默认欢迎语；3，不送欢迎语；''';

COMMENT ON COLUMN contact_way.auto_reply IS '欢迎语策略';

COMMENT ON COLUMN contact_way.customer_desc IS '客户描述';

COMMENT ON COLUMN contact_way.customer_desc_enable IS '是否开启客户描述';

COMMENT ON COLUMN contact_way.customer_remark IS '客户备注';

COMMENT ON COLUMN contact_way.customer_remark_enable IS '是否开启客户备注';

COMMENT ON COLUMN contact_way.daily_add_customer_limit_enable IS '是否开启员工每日添加上限';

COMMENT ON COLUMN contact_way.daily_add_customer_limit IS '员工每日添加上限';

COMMENT ON COLUMN contact_way.schedule_enable IS '是否开启工作日调度';

COMMENT ON COLUMN contact_way.staff_control_enable IS '是否开启员工自行上下线';

COMMENT ON COLUMN contact_way.auto_tag_enable IS '''是否自动打标签''';

COMMENT ON COLUMN contact_way.customer_tag_ext_ids IS '''自动打标签绑定的标签ExtID数组''';

COMMENT ON COLUMN contact_way.auto_skip_verify_enable IS '是否开启自动通过好友时段控制';

COMMENT ON COLUMN contact_way.skip_verify_start_time IS '自动通过好友开启时刻';

COMMENT ON COLUMN contact_way.skip_verify_end_time IS '自动通过好友结束时刻';

COMMENT ON COLUMN contact_way.ext_staff_ids IS '''实时关联的外部员工ID''';

COMMENT ON COLUMN contact_way.nickname_block_enable IS '是否开启客户昵称屏蔽欢迎语';

COMMENT ON COLUMN contact_way.nickname_block_list IS '''客户昵称屏蔽欢迎语列表''';

COMMENT ON COLUMN contact_way.created_at IS '''创建时间''';

COMMENT ON COLUMN contact_way.updated_at IS '''更新时间''';

COMMENT ON COLUMN contact_way.deleted_at IS '''删除时间''';

COMMENT ON COLUMN contact_way.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE contact_way_backup_staff (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    contact_way_id bigint,
    add_customer_count bigint DEFAULT 0,
    daily_add_customer_count bigint DEFAULT 0,
    daily_add_customer_limit bigint,
    ext_staff_id text,
    name character varying(255),
    avatar_url character varying(128),
    online bigint DEFAULT 1,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN contact_way_backup_staff.id IS '''ID''';

COMMENT ON COLUMN contact_way_backup_staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN contact_way_backup_staff.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN contact_way_backup_staff.contact_way_id IS '''渠道码ID''';

COMMENT ON COLUMN contact_way_backup_staff.add_customer_count IS '''员工累计添加客户计数''';

COMMENT ON COLUMN contact_way_backup_staff.daily_add_customer_count IS '''员工每日添加客户计数''';

COMMENT ON COLUMN contact_way_backup_staff.daily_add_customer_limit IS '''员工每日添加客户上限''';

COMMENT ON COLUMN contact_way_backup_staff.ext_staff_id IS '''外部员工ID''';

COMMENT ON COLUMN contact_way_backup_staff.name IS '员工名';

COMMENT ON COLUMN contact_way_backup_staff.avatar_url IS '头像地址';

COMMENT ON COLUMN contact_way_backup_staff.online IS '''员工是否在线''';

COMMENT ON COLUMN contact_way_backup_staff.created_at IS '''创建时间''';

COMMENT ON COLUMN contact_way_backup_staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN contact_way_backup_staff.deleted_at IS '''删除时间''';

CREATE TABLE contact_way_group (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name text,
    sort_weight bigint DEFAULT 1000,
    count bigint,
    is_default bigint DEFAULT 2,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN contact_way_group.id IS '''ID''';

COMMENT ON COLUMN contact_way_group.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN contact_way_group.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN contact_way_group.name IS '''分组名称''';

COMMENT ON COLUMN contact_way_group.sort_weight IS '''分组排序权重''';

COMMENT ON COLUMN contact_way_group.count IS '''该分组渠道码数量''';

COMMENT ON COLUMN contact_way_group.is_default IS '''是否为默认分组，1：是；2：否''';

COMMENT ON COLUMN contact_way_group.created_at IS '''创建时间''';

COMMENT ON COLUMN contact_way_group.updated_at IS '''更新时间''';

COMMENT ON COLUMN contact_way_group.deleted_at IS '''删除时间''';

CREATE TABLE contact_way_schedule (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    contact_way_id bigint,
    daily_add_customer_limit bigint,
    weekdays jsonb,
    start_time time(3) without time zone,
    end_time time(3) without time zone,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN contact_way_schedule.id IS '''ID''';

COMMENT ON COLUMN contact_way_schedule.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN contact_way_schedule.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN contact_way_schedule.contact_way_id IS '''渠道码ID''';

COMMENT ON COLUMN contact_way_schedule.daily_add_customer_limit IS '''员工每日添加客户上限''';

COMMENT ON COLUMN contact_way_schedule.weekdays IS '''工作日''';

COMMENT ON COLUMN contact_way_schedule.start_time IS '开始时间';

COMMENT ON COLUMN contact_way_schedule.end_time IS '结束时间';

COMMENT ON COLUMN contact_way_schedule.created_at IS '''创建时间''';

COMMENT ON COLUMN contact_way_schedule.updated_at IS '''更新时间''';

COMMENT ON COLUMN contact_way_schedule.deleted_at IS '''删除时间''';

CREATE TABLE contact_way_schedule_staff (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    contact_way_id bigint,
    contact_way_schedule_id bigint DEFAULT '0'::bigint,
    add_customer_count bigint DEFAULT 0,
    daily_add_customer_count bigint DEFAULT 0,
    daily_add_customer_limit bigint,
    ext_staff_id text,
    name character varying(255),
    avatar_url character varying(128),
    online bigint DEFAULT 1,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN contact_way_schedule_staff.id IS '''ID''';

COMMENT ON COLUMN contact_way_schedule_staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN contact_way_schedule_staff.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN contact_way_schedule_staff.contact_way_id IS '''渠道码ID''';

COMMENT ON COLUMN contact_way_schedule_staff.contact_way_schedule_id IS '''调度设置ID''';

COMMENT ON COLUMN contact_way_schedule_staff.add_customer_count IS '''员工累计添加客户计数''';

COMMENT ON COLUMN contact_way_schedule_staff.daily_add_customer_count IS '''员工每日添加客户计数''';

COMMENT ON COLUMN contact_way_schedule_staff.daily_add_customer_limit IS '''员工每日添加客户上限''';

COMMENT ON COLUMN contact_way_schedule_staff.ext_staff_id IS '''外部员工ID''';

COMMENT ON COLUMN contact_way_schedule_staff.name IS '员工名';

COMMENT ON COLUMN contact_way_schedule_staff.avatar_url IS '头像地址';

COMMENT ON COLUMN contact_way_schedule_staff.online IS '''员工是否在线''';

COMMENT ON COLUMN contact_way_schedule_staff.created_at IS '''创建时间''';

COMMENT ON COLUMN contact_way_schedule_staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN contact_way_schedule_staff.deleted_at IS '''删除时间''';

CREATE TABLE contact_way_staff (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    contact_way_id bigint,
    add_customer_count bigint DEFAULT 0,
    daily_add_customer_count bigint DEFAULT 0,
    daily_add_customer_limit bigint,
    ext_staff_id text,
    name character varying(255),
    avatar_url character varying(128),
    online bigint DEFAULT 1,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN contact_way_staff.id IS '''ID''';

COMMENT ON COLUMN contact_way_staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN contact_way_staff.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN contact_way_staff.contact_way_id IS '''渠道码ID''';

COMMENT ON COLUMN contact_way_staff.add_customer_count IS '''员工累计添加客户计数''';

COMMENT ON COLUMN contact_way_staff.daily_add_customer_count IS '''员工每日添加客户计数''';

COMMENT ON COLUMN contact_way_staff.daily_add_customer_limit IS '''员工每日添加客户上限''';

COMMENT ON COLUMN contact_way_staff.ext_staff_id IS '''外部员工ID''';

COMMENT ON COLUMN contact_way_staff.name IS '员工名';

COMMENT ON COLUMN contact_way_staff.avatar_url IS '头像地址';

COMMENT ON COLUMN contact_way_staff.online IS '''员工是否在线''';

COMMENT ON COLUMN contact_way_staff.created_at IS '''创建时间''';

COMMENT ON COLUMN contact_way_staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN contact_way_staff.deleted_at IS '''删除时间''';

CREATE TABLE corp_setting (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    is_material_used smallint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN corp_setting.id IS '''ID''';

COMMENT ON COLUMN corp_setting.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN corp_setting.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN corp_setting.created_at IS '''创建时间''';

COMMENT ON COLUMN corp_setting.updated_at IS '''更新时间''';

COMMENT ON COLUMN corp_setting.deleted_at IS '''删除时间''';

CREATE TABLE crm_account (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    type character varying(32),
    balance numeric(16,2) DEFAULT 0,
    number character varying(64),
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_account.id IS '''ID''';

COMMENT ON COLUMN crm_account.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_account.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_account.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_account.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_account.name IS '账户名称';

COMMENT ON COLUMN crm_account.type IS '账户类型 cash/bank/alipay/wechat/other';

COMMENT ON COLUMN crm_account.balance IS '余额';

COMMENT ON COLUMN crm_account.number IS '账号';

COMMENT ON COLUMN crm_account.status IS 'active/disabled';

COMMENT ON COLUMN crm_account.remark IS '备注';

CREATE TABLE crm_activity (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    owner_user_id bigint,
    name character varying(128),
    activity_type character varying(32),
    status character varying(32),
    channel character varying(32),
    channels jsonb,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    cost numeric(16,2) DEFAULT 0,
    reach_count bigint DEFAULT 0,
    participate_count bigint DEFAULT 0,
    conversion_count bigint DEFAULT 0,
    reward_desc text,
    remark character varying(1024)
);

COMMENT ON COLUMN crm_activity.id IS '''ID''';

COMMENT ON COLUMN crm_activity.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_activity.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_activity.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_activity.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_activity.owner_user_id IS '创建人用户ID';

COMMENT ON COLUMN crm_activity.name IS '活动名称';

COMMENT ON COLUMN crm_activity.activity_type IS '活动类型 coupon/lottery/seckill/h5/group_buy/bargain/full_reduction/red_packet/sign_in/other';

COMMENT ON COLUMN crm_activity.status IS 'draft/active/ended/off';

COMMENT ON COLUMN crm_activity.channel IS '主渠道(派生自Channels[0]) wecom/xiaohongshu/general';

COMMENT ON COLUMN crm_activity.channels IS '投放渠道多选(wecom/xiaohongshu/general)';

COMMENT ON COLUMN crm_activity.start_at IS '开始时间';

COMMENT ON COLUMN crm_activity.end_at IS '结束时间';

COMMENT ON COLUMN crm_activity.cost IS '活动预算/成本';

COMMENT ON COLUMN crm_activity.reach_count IS '触达数';

COMMENT ON COLUMN crm_activity.participate_count IS '参与数';

COMMENT ON COLUMN crm_activity.conversion_count IS '转化数(拉新客户)';

COMMENT ON COLUMN crm_activity.reward_desc IS '奖品/优惠说明';

COMMENT ON COLUMN crm_activity.remark IS '备注';

CREATE TABLE crm_activity_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    customer_id bigint,
    channel character varying(32),
    record_type character varying(32),
    happened_at timestamp with time zone,
    remark character varying(512),
    operator_user_id bigint
);

COMMENT ON COLUMN crm_activity_record.id IS '''ID''';

COMMENT ON COLUMN crm_activity_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_activity_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_activity_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_activity_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_activity_record.activity_id IS '关联活动ID';

COMMENT ON COLUMN crm_activity_record.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_activity_record.channel IS '参与渠道';

COMMENT ON COLUMN crm_activity_record.record_type IS '触达档位 reached/participated/converted';

COMMENT ON COLUMN crm_activity_record.happened_at IS '参与时间';

COMMENT ON COLUMN crm_activity_record.remark IS '备注';

COMMENT ON COLUMN crm_activity_record.operator_user_id IS '录入人用户ID';

CREATE TABLE crm_aftersales (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    order_id bigint,
    customer_id bigint,
    type character varying(32),
    reason text,
    amount numeric(16,2),
    status character varying(16) DEFAULT 'pending'::character varying,
    handler_id bigint,
    result text,
    done_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_aftersales.id IS '''ID''';

COMMENT ON COLUMN crm_aftersales.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_aftersales.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_aftersales.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_aftersales.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_aftersales.no IS '售后单号';

COMMENT ON COLUMN crm_aftersales.order_id IS '关联订单ID';

COMMENT ON COLUMN crm_aftersales.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_aftersales.type IS '售后类型 refund/return/exchange/repair';

COMMENT ON COLUMN crm_aftersales.reason IS '售后原因';

COMMENT ON COLUMN crm_aftersales.amount IS '涉及金额';

COMMENT ON COLUMN crm_aftersales.status IS 'pending/processing/done/rejected';

COMMENT ON COLUMN crm_aftersales.handler_id IS '处理人';

COMMENT ON COLUMN crm_aftersales.result IS '处理结果';

COMMENT ON COLUMN crm_aftersales.done_at IS '完成时间';

COMMENT ON COLUMN crm_aftersales.remark IS '备注';

CREATE TABLE crm_aftersales_comment (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    aftersales_id bigint,
    user_id bigint,
    content text
);

COMMENT ON COLUMN crm_aftersales_comment.id IS '''ID''';

COMMENT ON COLUMN crm_aftersales_comment.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_aftersales_comment.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_aftersales_comment.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_aftersales_comment.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_aftersales_comment.aftersales_id IS '售后单ID';

COMMENT ON COLUMN crm_aftersales_comment.user_id IS '评论人';

COMMENT ON COLUMN crm_aftersales_comment.content IS '评论内容';

CREATE TABLE crm_aftersales_type (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    sort bigint DEFAULT 0,
    status boolean DEFAULT true
);

COMMENT ON COLUMN crm_aftersales_type.id IS '''ID''';

COMMENT ON COLUMN crm_aftersales_type.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_aftersales_type.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_aftersales_type.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_aftersales_type.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_aftersales_type.name IS '类型名称';

COMMENT ON COLUMN crm_aftersales_type.sort IS '排序';

COMMENT ON COLUMN crm_aftersales_type.status IS '是否启用';

CREATE TABLE crm_ai_analysis (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    type character varying(32),
    summary text,
    details jsonb,
    score numeric(8,2),
    status character varying(16) DEFAULT 'completed'::character varying,
    call_record_id bigint,
    staff_id bigint,
    analysis_at timestamp with time zone,
    model_version character varying(32)
);

COMMENT ON COLUMN crm_ai_analysis.id IS '''ID''';

COMMENT ON COLUMN crm_ai_analysis.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_ai_analysis.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_ai_analysis.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_ai_analysis.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_ai_analysis.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_ai_analysis.type IS '分析类型 customer_profile/call_analysis/objection/pain_point/emotion/keyword';

COMMENT ON COLUMN crm_ai_analysis.summary IS '分析摘要';

COMMENT ON COLUMN crm_ai_analysis.details IS '详细分析结果JSON';

COMMENT ON COLUMN crm_ai_analysis.score IS '评分';

COMMENT ON COLUMN crm_ai_analysis.status IS 'pending/completed/failed';

COMMENT ON COLUMN crm_ai_analysis.call_record_id IS '关联通话记录ID';

COMMENT ON COLUMN crm_ai_analysis.staff_id IS '关联员工ID';

COMMENT ON COLUMN crm_ai_analysis.analysis_at IS '分析时间';

COMMENT ON COLUMN crm_ai_analysis.model_version IS '模型版本';

CREATE TABLE crm_allocation_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    customer_name character varying(128),
    rule_id bigint,
    rule_name character varying(128),
    source character varying(32),
    target_user_id character varying(64),
    outcome character varying(32),
    reason character varying(512)
);

COMMENT ON COLUMN crm_allocation_log.id IS '''ID''';

COMMENT ON COLUMN crm_allocation_log.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_allocation_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_allocation_log.deleted_at IS '''删除时间''';

CREATE TABLE crm_approval_flow (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    biz_type character varying(32),
    name character varying(128),
    nodes jsonb,
    is_enabled boolean DEFAULT true
);

COMMENT ON COLUMN crm_approval_flow.id IS '''ID''';

COMMENT ON COLUMN crm_approval_flow.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_approval_flow.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_approval_flow.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_approval_flow.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_approval_flow.biz_type IS '业务类型 contract/quote/receivables/expense';

COMMENT ON COLUMN crm_approval_flow.name IS '审批流名称';

COMMENT ON COLUMN crm_approval_flow.nodes IS '审批节点JSON[{name,approver_type,approver_ids}]';

COMMENT ON COLUMN crm_approval_flow.is_enabled IS '是否启用';

CREATE TABLE crm_approval_instance (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    flow_id bigint,
    biz_type character varying(32),
    biz_id bigint,
    applicant_id bigint,
    current_node bigint,
    status character varying(16) DEFAULT 'pending'::character varying
);

COMMENT ON COLUMN crm_approval_instance.id IS '''ID''';

COMMENT ON COLUMN crm_approval_instance.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_approval_instance.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_approval_instance.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_approval_instance.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_approval_instance.flow_id IS '审批流ID';

COMMENT ON COLUMN crm_approval_instance.biz_type IS '业务类型';

COMMENT ON COLUMN crm_approval_instance.biz_id IS '业务单据ID';

COMMENT ON COLUMN crm_approval_instance.applicant_id IS '申请人';

COMMENT ON COLUMN crm_approval_instance.current_node IS '当前节点序号';

COMMENT ON COLUMN crm_approval_instance.status IS 'pending(审批中)/approved(通过)/rejected(驳回)/void(已撤回)';

CREATE TABLE crm_approval_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    instance_id bigint,
    node_index bigint,
    approver_id bigint,
    action character varying(16),
    comment character varying(512)
);

COMMENT ON COLUMN crm_approval_record.id IS '''ID''';

COMMENT ON COLUMN crm_approval_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_approval_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_approval_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_approval_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_approval_record.instance_id IS '审批实例ID';

COMMENT ON COLUMN crm_approval_record.node_index IS '节点序号';

COMMENT ON COLUMN crm_approval_record.approver_id IS '审批人';

COMMENT ON COLUMN crm_approval_record.action IS '动作 approve/reject/void';

COMMENT ON COLUMN crm_approval_record.comment IS '审批意见';

CREATE TABLE crm_attendance (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    type character varying(16),
    clock_at timestamp with time zone,
    latitude numeric(10,7),
    longitude numeric(10,7),
    address character varying(255),
    remark character varying(512)
);

COMMENT ON COLUMN crm_attendance.id IS '''ID''';

COMMENT ON COLUMN crm_attendance.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_attendance.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_attendance.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_attendance.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_attendance.user_id IS '员工ID';

COMMENT ON COLUMN crm_attendance.type IS '类型 signin(签到)/signout(签退)/out(外勤)';

COMMENT ON COLUMN crm_attendance.clock_at IS '打卡时间';

COMMENT ON COLUMN crm_attendance.latitude IS '纬度';

COMMENT ON COLUMN crm_attendance.longitude IS '经度';

COMMENT ON COLUMN crm_attendance.address IS '打卡地址';

COMMENT ON COLUMN crm_attendance.remark IS '备注';

CREATE TABLE crm_auto_allocation (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    entity_type character varying(32),
    name character varying(128),
    conditions jsonb,
    strategy character varying(32),
    target_ids jsonb,
    is_enabled boolean DEFAULT true,
    priority bigint,
    execution_enabled boolean DEFAULT false NOT NULL,
    sources jsonb,
    last_target_id character varying(64)
);

COMMENT ON COLUMN crm_auto_allocation.id IS '''ID''';

COMMENT ON COLUMN crm_auto_allocation.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_auto_allocation.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_auto_allocation.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_auto_allocation.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_auto_allocation.entity_type IS '实体类型 customer/lead';

COMMENT ON COLUMN crm_auto_allocation.name IS '规则名称';

COMMENT ON COLUMN crm_auto_allocation.conditions IS '条件JSON';

COMMENT ON COLUMN crm_auto_allocation.strategy IS '分配策略 round_robin/weighted/random';

COMMENT ON COLUMN crm_auto_allocation.target_ids IS '目标用户ID列表';

COMMENT ON COLUMN crm_auto_allocation.is_enabled IS '是否启用';

COMMENT ON COLUMN crm_auto_allocation.priority IS '优先级';

COMMENT ON COLUMN crm_auto_allocation.execution_enabled IS '明确启用新获客执行';

COMMENT ON COLUMN crm_auto_allocation.sources IS '新获客来源匹配';

COMMENT ON COLUMN crm_auto_allocation.last_target_id IS '上次轮询接收人';

CREATE TABLE crm_auto_tag_rule (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    channel character varying(32),
    trigger_type character varying(32),
    trigger_cond character varying(255),
    tag_name character varying(64),
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_auto_tag_rule.id IS '''ID''';

COMMENT ON COLUMN crm_auto_tag_rule.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_auto_tag_rule.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_auto_tag_rule.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_auto_tag_rule.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_auto_tag_rule.name IS '规则名称';

COMMENT ON COLUMN crm_auto_tag_rule.channel IS '渠道标识';

COMMENT ON COLUMN crm_auto_tag_rule.trigger_type IS '触发类型 interaction_count/order_amount/has_followup';

COMMENT ON COLUMN crm_auto_tag_rule.trigger_cond IS '触发条件(如>=3或>=1000)';

COMMENT ON COLUMN crm_auto_tag_rule.tag_name IS '要打的标签名';

COMMENT ON COLUMN crm_auto_tag_rule.status IS 'active/disabled';

COMMENT ON COLUMN crm_auto_tag_rule.remark IS '备注';

CREATE TABLE crm_bargain (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    product_name character varying(255),
    original_price numeric(16,2),
    floor_price numeric(16,2),
    max_helpers bigint,
    per_cut_min numeric(16,2),
    per_cut_max numeric(16,2),
    time_limit bigint,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_bargain.id IS '''ID''';

COMMENT ON COLUMN crm_bargain.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_bargain.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_bargain.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_bargain.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_bargain.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_bargain.name IS '砍价活动名称';

COMMENT ON COLUMN crm_bargain.product_name IS '商品名称';

COMMENT ON COLUMN crm_bargain.original_price IS '原价';

COMMENT ON COLUMN crm_bargain.floor_price IS '底价(砍到最低)';

COMMENT ON COLUMN crm_bargain.max_helpers IS '最多帮砍人数';

COMMENT ON COLUMN crm_bargain.per_cut_min IS '每人最少砍金额';

COMMENT ON COLUMN crm_bargain.per_cut_max IS '每人最多砍金额';

COMMENT ON COLUMN crm_bargain.time_limit IS '砍价时限(小时)';

COMMENT ON COLUMN crm_bargain.start_at IS '开始时间';

COMMENT ON COLUMN crm_bargain.end_at IS '结束时间';

COMMENT ON COLUMN crm_bargain.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_bargain.remark IS '备注';

CREATE TABLE crm_bargain_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    bargain_id bigint,
    customer_id bigint,
    current_price numeric(16,2),
    helper_ids jsonb,
    helper_cnt bigint DEFAULT 0,
    status character varying(16) DEFAULT 'active'::character varying,
    expire_at timestamp with time zone
);

COMMENT ON COLUMN crm_bargain_record.id IS '''ID''';

COMMENT ON COLUMN crm_bargain_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_bargain_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_bargain_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_bargain_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_bargain_record.bargain_id IS '砍价活动ID';

COMMENT ON COLUMN crm_bargain_record.customer_id IS '发起人客户ID';

COMMENT ON COLUMN crm_bargain_record.current_price IS '当前价格';

COMMENT ON COLUMN crm_bargain_record.helper_ids IS '帮砍客户ID列表';

COMMENT ON COLUMN crm_bargain_record.helper_cnt IS '帮砍人数';

COMMENT ON COLUMN crm_bargain_record.status IS 'active/success(砍到底价)/expired/purchased';

COMMENT ON COLUMN crm_bargain_record.expire_at IS '截止时间';

CREATE TABLE crm_batch_op (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    op_type character varying(32),
    entity_type character varying(32),
    entity_ids jsonb,
    status character varying(16) DEFAULT 'done'::character varying,
    success_count bigint,
    fail_count bigint,
    operator_id bigint,
    remark character varying(512)
);

COMMENT ON COLUMN crm_batch_op.id IS '''ID''';

COMMENT ON COLUMN crm_batch_op.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_batch_op.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_batch_op.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_batch_op.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_batch_op.op_type IS '操作类型 change/seas/lock/blacklist/edit_field';

COMMENT ON COLUMN crm_batch_op.entity_type IS '实体类型';

COMMENT ON COLUMN crm_batch_op.entity_ids IS '实体ID列表';

COMMENT ON COLUMN crm_batch_op.status IS 'pending/done/failed';

COMMENT ON COLUMN crm_batch_op.success_count IS '成功数';

COMMENT ON COLUMN crm_batch_op.fail_count IS '失败数';

COMMENT ON COLUMN crm_batch_op.operator_id IS '操作人';

COMMENT ON COLUMN crm_batch_op.remark IS '备注';

CREATE TABLE crm_call_list (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    customer_id bigint,
    contact_name character varying(128),
    phone character varying(32),
    status character varying(16) DEFAULT 'pending'::character varying,
    dialed_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_call_list.id IS '''ID''';

COMMENT ON COLUMN crm_call_list.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_call_list.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_call_list.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_call_list.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_call_list.user_id IS '分配的员工ID';

COMMENT ON COLUMN crm_call_list.customer_id IS '关联客户ID(可空)';

COMMENT ON COLUMN crm_call_list.contact_name IS '联系人名';

COMMENT ON COLUMN crm_call_list.phone IS '电话号码';

COMMENT ON COLUMN crm_call_list.status IS 'pending/dialed/skipped';

COMMENT ON COLUMN crm_call_list.dialed_at IS '拨打时间';

COMMENT ON COLUMN crm_call_list.remark IS '备注';

CREATE TABLE crm_call_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    customer_id bigint,
    contact_id bigint,
    direction character varying(16),
    phone character varying(32),
    duration bigint,
    start_at timestamp with time zone,
    recording_url character varying(512),
    status character varying(16),
    remark character varying(512)
);

COMMENT ON COLUMN crm_call_record.id IS '''ID''';

COMMENT ON COLUMN crm_call_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_call_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_call_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_call_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_call_record.user_id IS '呼叫人';

COMMENT ON COLUMN crm_call_record.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_call_record.contact_id IS '关联联系人ID';

COMMENT ON COLUMN crm_call_record.direction IS '方向 outbound/inbound';

COMMENT ON COLUMN crm_call_record.phone IS '对方号码';

COMMENT ON COLUMN crm_call_record.duration IS '通话时长(秒)';

COMMENT ON COLUMN crm_call_record.start_at IS '通话开始时间';

COMMENT ON COLUMN crm_call_record.recording_url IS '录音URL';

COMMENT ON COLUMN crm_call_record.status IS '状态 connected/no_answer/failed/busy';

COMMENT ON COLUMN crm_call_record.remark IS '备注';

CREATE TABLE crm_care_template (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    type character varying(32),
    content text,
    advance_days bigint DEFAULT 0,
    enabled boolean DEFAULT true
);

COMMENT ON COLUMN crm_care_template.id IS '''ID''';

COMMENT ON COLUMN crm_care_template.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_care_template.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_care_template.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_care_template.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_care_template.name IS '模板名称';

COMMENT ON COLUMN crm_care_template.type IS '关怀类型 birthday/festival/renew/custom';

COMMENT ON COLUMN crm_care_template.content IS '关怀内容/话术';

COMMENT ON COLUMN crm_care_template.advance_days IS '提前几天提醒,0=当天';

COMMENT ON COLUMN crm_care_template.enabled IS '是否启用';

CREATE TABLE crm_channel_config (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    channel character varying(32),
    corp_id character varying(64),
    name character varying(128),
    contact_secret text,
    customer_secret text,
    main_agent_id bigint,
    main_agent_secret text,
    callback_token character varying(256),
    callback_aes_key text,
    callback_url character varying(255),
    enabled smallint DEFAULT 1,
    remark character varying(512),
    msg_arch_enabled bigint DEFAULT 2,
    msg_arch_secret text,
    msg_arch_private_keys text,
    auth_mode text DEFAULT 'self_build'::text,
    suite_id text,
    permanent_code text,
    auth_status text,
    authorized_at bigint,
    xhs_app_secret text,
    gzh_app_id character varying(64),
    gzh_app_secret text,
    douyin_app_id character varying(64),
    douyin_app_secret text
);

COMMENT ON COLUMN crm_channel_config.id IS '''ID''';

COMMENT ON COLUMN crm_channel_config.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_channel_config.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_channel_config.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_channel_config.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_channel_config.channel IS '渠道标识 wecom/xiaohongshu';

COMMENT ON COLUMN crm_channel_config.corp_id IS '渠道外部账号ID(企微corp_id/小红书app_id,全局唯一)';

COMMENT ON COLUMN crm_channel_config.name IS '企业/应用名称';

COMMENT ON COLUMN crm_channel_config.contact_secret IS '通讯录secret(加密)';

COMMENT ON COLUMN crm_channel_config.customer_secret IS '客户联系secret(加密)';

COMMENT ON COLUMN crm_channel_config.main_agent_id IS '主应用AgentID';

COMMENT ON COLUMN crm_channel_config.main_agent_secret IS '主应用secret(加密)';

COMMENT ON COLUMN crm_channel_config.callback_token IS '回调Token(加密)';

COMMENT ON COLUMN crm_channel_config.callback_aes_key IS '回调AesKey(加密)';

COMMENT ON COLUMN crm_channel_config.callback_url IS '回调URL(展示)';

COMMENT ON COLUMN crm_channel_config.enabled IS '1-启用 2-停用';

COMMENT ON COLUMN crm_channel_config.remark IS '备注';

COMMENT ON COLUMN crm_channel_config.xhs_app_secret IS '小红书AppSecret(加密)';

COMMENT ON COLUMN crm_channel_config.gzh_app_id IS '公众号AppID(与corp_id相同,冗余便于识别)';

COMMENT ON COLUMN crm_channel_config.gzh_app_secret IS '公众号AppSecret(加密)';

COMMENT ON COLUMN crm_channel_config.douyin_app_id IS '抖音应用AppID(与corp_id相同)';

COMMENT ON COLUMN crm_channel_config.douyin_app_secret IS '抖音应用AppSecret(加密)';

CREATE TABLE crm_channel_interaction (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    channel character varying(32),
    action_type character varying(32),
    content text,
    happened_at timestamp with time zone,
    ext_ref character varying(255),
    event_key character varying(64) DEFAULT ''::character varying NOT NULL
);

COMMENT ON COLUMN crm_channel_interaction.id IS '''ID''';

COMMENT ON COLUMN crm_channel_interaction.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_channel_interaction.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_channel_interaction.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_channel_interaction.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_channel_interaction.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_channel_interaction.channel IS '渠道标识';

COMMENT ON COLUMN crm_channel_interaction.action_type IS '互动类型 lead/comment/dm/other';

COMMENT ON COLUMN crm_channel_interaction.content IS '互动内容';

COMMENT ON COLUMN crm_channel_interaction.happened_at IS '互动发生时间';

COMMENT ON COLUMN crm_channel_interaction.ext_ref IS '渠道侧引用(笔记ID/会话ID等)';

COMMENT ON COLUMN crm_channel_interaction.event_key IS '渠道事件去重摘要';

CREATE TABLE crm_channel_tag (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    channel character varying(32),
    name character varying(64),
    category character varying(64),
    sort bigint DEFAULT 0
);

COMMENT ON COLUMN crm_channel_tag.id IS '''ID''';

COMMENT ON COLUMN crm_channel_tag.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_channel_tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_channel_tag.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_channel_tag.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_channel_tag.channel IS '渠道标识';

COMMENT ON COLUMN crm_channel_tag.name IS '标签名';

COMMENT ON COLUMN crm_channel_tag.category IS '标签分类/分组';

COMMENT ON COLUMN crm_channel_tag.sort IS '排序';

CREATE TABLE crm_channel_task (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    from_channel character varying(32),
    to_channel character varying(32),
    action character varying(32),
    status character varying(16) DEFAULT 'pending'::character varying,
    assign_user_id bigint,
    remark character varying(512),
    due_at timestamp with time zone,
    handled_at timestamp with time zone,
    handled_by bigint,
    resolution character varying(512),
    version bigint DEFAULT 1 NOT NULL,
    dedup_key character varying(160) DEFAULT ''::character varying NOT NULL
);

COMMENT ON COLUMN crm_channel_task.id IS '''ID''';

COMMENT ON COLUMN crm_channel_task.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_channel_task.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_channel_task.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_channel_task.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_channel_task.customer_id IS '客户ID';

COMMENT ON COLUMN crm_channel_task.from_channel IS '来源渠道';

COMMENT ON COLUMN crm_channel_task.to_channel IS '目标渠道';

COMMENT ON COLUMN crm_channel_task.action IS '动作类型 add_wecom/call_back';

COMMENT ON COLUMN crm_channel_task.status IS 'pending/timeout/done/skipped';

COMMENT ON COLUMN crm_channel_task.assign_user_id IS '分配给哪个销售';

COMMENT ON COLUMN crm_channel_task.remark IS '备注';

COMMENT ON COLUMN crm_channel_task.due_at IS '处理截止时间';

COMMENT ON COLUMN crm_channel_task.handled_at IS '最后处理时间';

COMMENT ON COLUMN crm_channel_task.handled_by IS '最后处理人';

COMMENT ON COLUMN crm_channel_task.resolution IS '处理结果或跳过原因';

COMMENT ON COLUMN crm_channel_task.version IS '并发版本';

COMMENT ON COLUMN crm_channel_task.dedup_key IS '来源任务去重标识';

CREATE TABLE crm_channel_task_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL,
    task_id bigint NOT NULL,
    actor_id bigint,
    action character varying(32) NOT NULL,
    from_status character varying(16),
    to_status character varying(16),
    from_user_id bigint,
    to_user_id bigint,
    note character varying(512)
);

COMMENT ON COLUMN crm_channel_task_log.id IS '''ID''';

COMMENT ON COLUMN crm_channel_task_log.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_channel_task_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_channel_task_log.deleted_at IS '''删除时间''';

CREATE TABLE crm_consume (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    order_id bigint,
    amount numeric(16,2),
    type character varying(32),
    consumed_at timestamp with time zone,
    status character varying(16) DEFAULT 'normal'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_consume.id IS '''ID''';

COMMENT ON COLUMN crm_consume.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_consume.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_consume.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_consume.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_consume.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_consume.order_id IS '关联订单ID(可空)';

COMMENT ON COLUMN crm_consume.amount IS '消费金额';

COMMENT ON COLUMN crm_consume.type IS '消费类型 purchase/renewal/upgrade/service';

COMMENT ON COLUMN crm_consume.consumed_at IS '消费时间';

COMMENT ON COLUMN crm_consume.status IS 'normal(正常)/revoked(已撤销)';

COMMENT ON COLUMN crm_consume.remark IS '备注';

CREATE TABLE crm_contact (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    name character varying(64),
    title character varying(64),
    phone character varying(32),
    email character varying(128),
    wechat character varying(64),
    is_primary boolean DEFAULT false,
    is_decision_maker boolean DEFAULT false,
    remark character varying(512),
    department character varying(128),
    address character varying(255),
    province character varying(32),
    city character varying(32),
    district character varying(32),
    birthday character varying(32),
    gender smallint DEFAULT 0
);

COMMENT ON COLUMN crm_contact.id IS '''ID''';

COMMENT ON COLUMN crm_contact.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_contact.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_contact.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_contact.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_contact.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_contact.name IS '姓名';

COMMENT ON COLUMN crm_contact.title IS '职位';

COMMENT ON COLUMN crm_contact.phone IS '电话';

COMMENT ON COLUMN crm_contact.email IS '邮箱';

COMMENT ON COLUMN crm_contact.wechat IS '微信号';

COMMENT ON COLUMN crm_contact.is_primary IS '是否主联系人';

COMMENT ON COLUMN crm_contact.is_decision_maker IS '是否决策人';

COMMENT ON COLUMN crm_contact.remark IS '备注';

COMMENT ON COLUMN crm_contact.department IS '所属部门';

COMMENT ON COLUMN crm_contact.address IS '详细地址';

COMMENT ON COLUMN crm_contact.province IS '省';

COMMENT ON COLUMN crm_contact.city IS '市';

COMMENT ON COLUMN crm_contact.district IS '区/县';

COMMENT ON COLUMN crm_contact.birthday IS '生日(支持YYYY-MM-DD或MM-DD)';

COMMENT ON COLUMN crm_contact.gender IS '0-未知 1-男 2-女';

CREATE TABLE crm_coupon (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    coupon_type character varying(32),
    face_value numeric(16,2),
    threshold numeric(16,2) DEFAULT 0,
    total_count bigint DEFAULT 0,
    issued_count bigint DEFAULT 0,
    used_count bigint DEFAULT 0,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_coupon.id IS '''ID''';

COMMENT ON COLUMN crm_coupon.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_coupon.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_coupon.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_coupon.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_coupon.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_coupon.name IS '券名称';

COMMENT ON COLUMN crm_coupon.coupon_type IS '类型 discount(折扣)/cash(满减)/gift(兑换)';

COMMENT ON COLUMN crm_coupon.face_value IS '面值(折扣=折扣率如0.8,满减=减免金额)';

COMMENT ON COLUMN crm_coupon.threshold IS '使用门槛(满X元可用)';

COMMENT ON COLUMN crm_coupon.total_count IS '发放总量(0=不限)';

COMMENT ON COLUMN crm_coupon.issued_count IS '已发放数';

COMMENT ON COLUMN crm_coupon.used_count IS '已核销数';

COMMENT ON COLUMN crm_coupon.start_at IS '生效时间';

COMMENT ON COLUMN crm_coupon.end_at IS '失效时间';

COMMENT ON COLUMN crm_coupon.status IS 'active/disabled';

COMMENT ON COLUMN crm_coupon.remark IS '备注';

CREATE TABLE crm_coupon_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    coupon_id bigint,
    customer_id bigint,
    code character varying(64),
    status character varying(16) DEFAULT 'issued'::character varying,
    issued_at timestamp with time zone,
    used_at timestamp with time zone,
    order_id bigint,
    remark character varying(512)
);

COMMENT ON COLUMN crm_coupon_record.id IS '''ID''';

COMMENT ON COLUMN crm_coupon_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_coupon_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_coupon_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_coupon_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_coupon_record.coupon_id IS '优惠券ID';

COMMENT ON COLUMN crm_coupon_record.customer_id IS '客户ID';

COMMENT ON COLUMN crm_coupon_record.code IS '券码(唯一)';

COMMENT ON COLUMN crm_coupon_record.status IS 'issued/used/expired';

COMMENT ON COLUMN crm_coupon_record.issued_at IS '发放时间';

COMMENT ON COLUMN crm_coupon_record.used_at IS '核销时间';

COMMENT ON COLUMN crm_coupon_record.order_id IS '核销关联订单ID(可空)';

COMMENT ON COLUMN crm_coupon_record.remark IS '备注';

CREATE TABLE crm_customer (
    profile jsonb,
    stage bigint DEFAULT 1 NOT NULL,
    last_follow_at timestamp with time zone,
    pool_kind character varying(16) DEFAULT 'legacy'::character varying NOT NULL,
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    mobile character varying(32),
    email character varying(128),
    company character varying(255),
    industry character varying(64),
    "position" character varying(64),
    gender smallint DEFAULT 0,
    birthday character varying(32),
    level smallint DEFAULT 0,
    address character varying(255),
    province character varying(32),
    city character varying(32),
    district character varying(32),
    source character varying(32),
    owner_user_id bigint,
    next_followup_at timestamp with time zone,
    remark character varying(1024),
    tags jsonb,
    ext_customer_id character varying(128),
    ext_corp_id character varying(128),
    add_way bigint DEFAULT 0,
    account_type character varying(32),
    out_flow_status smallint DEFAULT 0,
    channel_tags jsonb,
    pool_status smallint DEFAULT 0,
    pool_at timestamp with time zone,
    prev_owner_user_id character varying(64),
    claimed_at timestamp with time zone,
    score bigint DEFAULT 0,
    score_updated_at timestamp with time zone,
    is_locked boolean DEFAULT false,
    lock_reason character varying(256),
    lock_at timestamp with time zone,
    is_blacklist boolean DEFAULT false,
    blacklist_reason character varying(256),
    blacklist_at timestamp with time zone,
    is_key boolean DEFAULT false,
    shared_staff_ids jsonb,
    reassign_status smallint DEFAULT 0,
    reassign_from bigint
);

COMMENT ON COLUMN crm_customer.id IS '''ID''';

COMMENT ON COLUMN crm_customer.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_customer.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_customer.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_customer.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_customer.name IS '客户名称';

COMMENT ON COLUMN crm_customer.mobile IS '手机号';

COMMENT ON COLUMN crm_customer.email IS '邮箱';

COMMENT ON COLUMN crm_customer.company IS '公司名称';

COMMENT ON COLUMN crm_customer.industry IS '所属行业';

COMMENT ON COLUMN crm_customer."position" IS '职位';

COMMENT ON COLUMN crm_customer.gender IS '0-未知 1-男 2-女';

COMMENT ON COLUMN crm_customer.birthday IS '生日(支持YYYY-MM-DD或MM-DD)';

COMMENT ON COLUMN crm_customer.level IS '客户等级 0-未知 1-潜在 2-普通 3-重要 4-重点 5-VIP';

COMMENT ON COLUMN crm_customer.address IS '详细地址';

COMMENT ON COLUMN crm_customer.province IS '省';

COMMENT ON COLUMN crm_customer.city IS '市';

COMMENT ON COLUMN crm_customer.district IS '区/县';

COMMENT ON COLUMN crm_customer.source IS '来源渠道 wecom/xiaohongshu/manual/import/web_form';

COMMENT ON COLUMN crm_customer.owner_user_id IS '归属销售用户ID';

COMMENT ON COLUMN crm_customer.next_followup_at IS '下次跟进时间';

COMMENT ON COLUMN crm_customer.remark IS '备注';

COMMENT ON COLUMN crm_customer.tags IS '客户标签(内部标签ID数组)';

COMMENT ON COLUMN crm_customer.ext_customer_id IS '渠道用户ID快照(企微external_userid/小红书user_id)';

COMMENT ON COLUMN crm_customer.ext_corp_id IS '渠道账号ID(企微corp_id / 小红书企业号)';

COMMENT ON COLUMN crm_customer.add_way IS '渠道内添加/承接方式(wecom 0-9/201/202；xiaohongshu 0-4)';

COMMENT ON COLUMN crm_customer.account_type IS '账号类型 微信/企业微信/小红书';

COMMENT ON COLUMN crm_customer.out_flow_status IS '流失状态 0-正常 1-已流失';

COMMENT ON COLUMN crm_customer.channel_tags IS '渠道标签快照(标签名数组)';

COMMENT ON COLUMN crm_customer.pool_status IS '公海状态 0-非公海 1-公海待认领';

COMMENT ON COLUMN crm_customer.pool_at IS '进入公海时间';

COMMENT ON COLUMN crm_customer.prev_owner_user_id IS '上一个归属销售用户ID(公海前负责人)';

COMMENT ON COLUMN crm_customer.claimed_at IS '最近一次认领时间(用于保护期判断)';

COMMENT ON COLUMN crm_customer.score IS '客户评分(0-100,自动计算)';

COMMENT ON COLUMN crm_customer.score_updated_at IS '评分更新时间';

COMMENT ON COLUMN crm_customer.is_locked IS '是否锁定(锁客防公海回收)';

COMMENT ON COLUMN crm_customer.lock_reason IS '锁定原因';

COMMENT ON COLUMN crm_customer.lock_at IS '锁定时间';

COMMENT ON COLUMN crm_customer.is_blacklist IS '是否黑名单';

COMMENT ON COLUMN crm_customer.blacklist_reason IS '拉黑原因';

COMMENT ON COLUMN crm_customer.blacklist_at IS '拉黑时间';

COMMENT ON COLUMN crm_customer.is_key IS '是否重点客户';

COMMENT ON COLUMN crm_customer.shared_staff_ids IS '共享可见人用户ID列表';

COMMENT ON COLUMN crm_customer.reassign_status IS '再分配状态 0-正常 1-待确认接收';

COMMENT ON COLUMN crm_customer.reassign_from IS '转出人用户ID(再分配时)';

CREATE TABLE crm_customer_loss (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    customer_name character varying(128),
    user_id bigint,
    loss_type character varying(32),
    days bigint,
    status character varying(16) DEFAULT 'pending'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_customer_loss.id IS '''ID''';

COMMENT ON COLUMN crm_customer_loss.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_customer_loss.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_customer_loss.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_customer_loss.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_customer_loss.customer_id IS '客户ID';

COMMENT ON COLUMN crm_customer_loss.customer_name IS '客户名(快照)';

COMMENT ON COLUMN crm_customer_loss.user_id IS '原归属销售ID';

COMMENT ON COLUMN crm_customer_loss.loss_type IS 'deleted(被删)/unfollowed(长期未跟进)/churned(流失)';

COMMENT ON COLUMN crm_customer_loss.days IS '未跟进天数(loss_type=unfollowed时)';

COMMENT ON COLUMN crm_customer_loss.status IS 'pending/handled';

COMMENT ON COLUMN crm_customer_loss.remark IS '备注';

CREATE TABLE crm_customer_segment (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    description character varying(512),
    conditions text,
    is_dynamic boolean DEFAULT false,
    creator_id bigint
);

COMMENT ON COLUMN crm_customer_segment.id IS '''ID''';

COMMENT ON COLUMN crm_customer_segment.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_customer_segment.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_customer_segment.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_customer_segment.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_customer_segment.name IS '分群名称';

COMMENT ON COLUMN crm_customer_segment.description IS '描述';

COMMENT ON COLUMN crm_customer_segment.conditions IS '筛选条件JSON';

COMMENT ON COLUMN crm_customer_segment.is_dynamic IS '是否动态分群';

COMMENT ON COLUMN crm_customer_segment.creator_id IS '创建人ID';

CREATE TABLE crm_customer_setting (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    max_customers bigint DEFAULT 0,
    max_locked bigint DEFAULT 0,
    lock_days bigint DEFAULT 0
);

COMMENT ON COLUMN crm_customer_setting.id IS '''ID''';

COMMENT ON COLUMN crm_customer_setting.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_customer_setting.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_customer_setting.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_customer_setting.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_customer_setting.max_customers IS '每人客户上限(0=不限)';

COMMENT ON COLUMN crm_customer_setting.max_locked IS '每人锁定客户上限';

COMMENT ON COLUMN crm_customer_setting.lock_days IS '锁定期天数';

CREATE TABLE crm_customer_tag (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(64),
    tag_group character varying(64),
    color character varying(16) DEFAULT 'arcoblue'::character varying,
    sort bigint DEFAULT 0,
    enabled boolean DEFAULT true
);

COMMENT ON COLUMN crm_customer_tag.id IS '''ID''';

COMMENT ON COLUMN crm_customer_tag.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_customer_tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_customer_tag.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_customer_tag.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_customer_tag.name IS '标签名称';

COMMENT ON COLUMN crm_customer_tag.tag_group IS '标签分组';

COMMENT ON COLUMN crm_customer_tag.color IS '标签颜色';

COMMENT ON COLUMN crm_customer_tag.sort IS '排序(越小越靠前)';

COMMENT ON COLUMN crm_customer_tag.enabled IS '是否启用';

CREATE TABLE crm_deal_target (
    tenant_id bigint NOT NULL,
    user_id bigint NOT NULL,
    month character varying(7) NOT NULL,
    target bigint NOT NULL
);

CREATE TABLE crm_field_def (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    entity_type character varying(32),
    field_key character varying(64),
    field_label character varying(64),
    field_type character varying(32),
    options jsonb,
    is_required boolean DEFAULT false,
    is_searchable boolean DEFAULT false,
    default_value character varying(512),
    sort bigint,
    status character varying(16) DEFAULT 'active'::character varying
);

COMMENT ON COLUMN crm_field_def.id IS '''ID''';

COMMENT ON COLUMN crm_field_def.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_field_def.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_field_def.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_field_def.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_field_def.entity_type IS '实体类型 customer/lead/opportunity/order';

COMMENT ON COLUMN crm_field_def.field_key IS '字段标识';

COMMENT ON COLUMN crm_field_def.field_label IS '字段名称';

COMMENT ON COLUMN crm_field_def.field_type IS '字段类型 text/number/select/multiselect/date/datetime/textarea/file';

COMMENT ON COLUMN crm_field_def.options IS '选项列表(select/multiselect用)';

COMMENT ON COLUMN crm_field_def.is_required IS '是否必填';

COMMENT ON COLUMN crm_field_def.is_searchable IS '是否可搜索';

COMMENT ON COLUMN crm_field_def.default_value IS '默认值';

COMMENT ON COLUMN crm_field_def.sort IS '排序';

COMMENT ON COLUMN crm_field_def.status IS 'active/disabled';

CREATE TABLE crm_field_value (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    entity_type character varying(32),
    entity_id bigint,
    field_key character varying(64),
    value text
);

COMMENT ON COLUMN crm_field_value.id IS '''ID''';

COMMENT ON COLUMN crm_field_value.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_field_value.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_field_value.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_field_value.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_field_value.entity_type IS '实体类型';

COMMENT ON COLUMN crm_field_value.entity_id IS '实体ID';

COMMENT ON COLUMN crm_field_value.field_key IS '字段标识';

COMMENT ON COLUMN crm_field_value.value IS '字段值';

CREATE TABLE crm_finance_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    type character varying(16),
    category character varying(64),
    account_id bigint,
    to_account_id bigint,
    amount numeric(16,2),
    occur_date timestamp with time zone,
    order_id bigint,
    customer_id bigint,
    status character varying(16) DEFAULT 'confirmed'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_finance_record.id IS '''ID''';

COMMENT ON COLUMN crm_finance_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_finance_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_finance_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_finance_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_finance_record.type IS '类型 income/expense/transfer';

COMMENT ON COLUMN crm_finance_record.category IS '收支类别';

COMMENT ON COLUMN crm_finance_record.account_id IS '关联账户ID';

COMMENT ON COLUMN crm_finance_record.to_account_id IS '转入账户(转账用)';

COMMENT ON COLUMN crm_finance_record.amount IS '金额';

COMMENT ON COLUMN crm_finance_record.occur_date IS '发生日期';

COMMENT ON COLUMN crm_finance_record.order_id IS '关联合同(可空)';

COMMENT ON COLUMN crm_finance_record.customer_id IS '关联客户(可空)';

COMMENT ON COLUMN crm_finance_record.status IS 'pending/confirmed/void';

COMMENT ON COLUMN crm_finance_record.remark IS '备注';

CREATE TABLE crm_fission (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    reward_type character varying(32),
    reward_threshold bigint DEFAULT 1,
    max_reward_per_user bigint DEFAULT 1,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_fission.id IS '''ID''';

COMMENT ON COLUMN crm_fission.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_fission.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_fission.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_fission.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_fission.activity_id IS '关联活动ID';

COMMENT ON COLUMN crm_fission.name IS '裂变活动名称';

COMMENT ON COLUMN crm_fission.reward_type IS '奖励类型 coupon/cash/gift';

COMMENT ON COLUMN crm_fission.reward_threshold IS '邀请几人触发奖励';

COMMENT ON COLUMN crm_fission.max_reward_per_user IS '每人最多奖励次数';

COMMENT ON COLUMN crm_fission.status IS 'active/disabled';

COMMENT ON COLUMN crm_fission.remark IS '备注';

CREATE TABLE crm_fission_invite (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    fission_id bigint,
    inviter_customer_id bigint,
    invitee_customer_id bigint,
    reward_triggered boolean,
    remark character varying(512)
);

COMMENT ON COLUMN crm_fission_invite.id IS '''ID''';

COMMENT ON COLUMN crm_fission_invite.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_fission_invite.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_fission_invite.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_fission_invite.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_fission_invite.fission_id IS '裂变活动ID';

COMMENT ON COLUMN crm_fission_invite.inviter_customer_id IS '邀请人客户ID';

COMMENT ON COLUMN crm_fission_invite.invitee_customer_id IS '被邀请人客户ID';

COMMENT ON COLUMN crm_fission_invite.reward_triggered IS '是否已触发奖励';

COMMENT ON COLUMN crm_fission_invite.remark IS '备注';

CREATE TABLE crm_followup (
    stage_after bigint DEFAULT 0 NOT NULL,
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    lead_id bigint,
    opportunity_id bigint,
    user_id bigint,
    type character varying(32),
    content text,
    next_followup_at timestamp with time zone,
    contact_id bigint,
    duration bigint,
    result character varying(32),
    next_action character varying(512),
    location character varying(255)
);

COMMENT ON COLUMN crm_followup.id IS '''ID''';

COMMENT ON COLUMN crm_followup.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_followup.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_followup.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_followup.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_followup.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_followup.lead_id IS '关联线索ID(可空)';

COMMENT ON COLUMN crm_followup.opportunity_id IS '关联商机ID(可空)';

COMMENT ON COLUMN crm_followup.user_id IS '跟进人用户ID';

COMMENT ON COLUMN crm_followup.type IS 'call/visit/message/meeting/other';

COMMENT ON COLUMN crm_followup.content IS '跟进内容';

COMMENT ON COLUMN crm_followup.next_followup_at IS '下次跟进时间';

COMMENT ON COLUMN crm_followup.contact_id IS '关联联系人ID(可空)';

COMMENT ON COLUMN crm_followup.duration IS '跟进时长(分钟)';

COMMENT ON COLUMN crm_followup.result IS '跟进结果 positive/neutral/negative';

COMMENT ON COLUMN crm_followup.next_action IS '下一步行动';

COMMENT ON COLUMN crm_followup.location IS '签到位置(拜访时)';

CREATE TABLE crm_followup_comment (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    followup_id bigint,
    user_id bigint,
    content text
);

COMMENT ON COLUMN crm_followup_comment.id IS '''ID''';

COMMENT ON COLUMN crm_followup_comment.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_followup_comment.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_followup_comment.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_followup_comment.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_followup_comment.followup_id IS '跟进记录ID';

COMMENT ON COLUMN crm_followup_comment.user_id IS '评论人';

COMMENT ON COLUMN crm_followup_comment.content IS '评论内容';

CREATE TABLE crm_full_reduction (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    rule_type character varying(16),
    rules jsonb,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_full_reduction.id IS '''ID''';

COMMENT ON COLUMN crm_full_reduction.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_full_reduction.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_full_reduction.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_full_reduction.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_full_reduction.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_full_reduction.name IS '活动名称';

COMMENT ON COLUMN crm_full_reduction.rule_type IS 'full_amount(满额)/full_count(满件)';

COMMENT ON COLUMN crm_full_reduction.rules IS '阶梯规则JSON[{threshold,discount}]';

COMMENT ON COLUMN crm_full_reduction.start_at IS '开始时间';

COMMENT ON COLUMN crm_full_reduction.end_at IS '结束时间';

COMMENT ON COLUMN crm_full_reduction.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_full_reduction.remark IS '备注';

CREATE TABLE crm_fund_transfer (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    from_account bigint,
    to_account bigint,
    amount numeric(16,2),
    occur_date timestamp with time zone,
    remark character varying(512),
    status character varying(16) DEFAULT 'draft'::character varying
);

COMMENT ON COLUMN crm_fund_transfer.id IS '''ID''';

COMMENT ON COLUMN crm_fund_transfer.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_fund_transfer.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_fund_transfer.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_fund_transfer.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_fund_transfer.no IS '单号';

COMMENT ON COLUMN crm_fund_transfer.from_account IS '转出账户ID';

COMMENT ON COLUMN crm_fund_transfer.to_account IS '转入账户ID';

COMMENT ON COLUMN crm_fund_transfer.amount IS '转账金额';

COMMENT ON COLUMN crm_fund_transfer.occur_date IS '发生日期';

COMMENT ON COLUMN crm_fund_transfer.remark IS '备注';

COMMENT ON COLUMN crm_fund_transfer.status IS 'draft/confirmed/cancelled';

CREATE TABLE crm_group_buy (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    product_name character varying(255),
    original_price numeric(16,2),
    group_price numeric(16,2),
    group_size bigint,
    time_limit bigint,
    max_groups bigint DEFAULT 0,
    opened_groups bigint DEFAULT 0,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_group_buy.id IS '''ID''';

COMMENT ON COLUMN crm_group_buy.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_group_buy.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_group_buy.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_group_buy.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_group_buy.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_group_buy.name IS '拼团活动名称';

COMMENT ON COLUMN crm_group_buy.product_name IS '商品名称';

COMMENT ON COLUMN crm_group_buy.original_price IS '原价';

COMMENT ON COLUMN crm_group_buy.group_price IS '拼团价';

COMMENT ON COLUMN crm_group_buy.group_size IS '成团人数';

COMMENT ON COLUMN crm_group_buy.time_limit IS '成团时限(小时)';

COMMENT ON COLUMN crm_group_buy.max_groups IS '最大开团数(0=不限)';

COMMENT ON COLUMN crm_group_buy.opened_groups IS '已开团数';

COMMENT ON COLUMN crm_group_buy.start_at IS '开始时间';

COMMENT ON COLUMN crm_group_buy.end_at IS '结束时间';

COMMENT ON COLUMN crm_group_buy.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_group_buy.remark IS '备注';

CREATE TABLE crm_group_buy_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    group_buy_id bigint,
    leader_id bigint,
    member_ids jsonb,
    current_size bigint DEFAULT 1,
    status character varying(16) DEFAULT 'open'::character varying,
    expire_at timestamp with time zone,
    success_at timestamp with time zone
);

COMMENT ON COLUMN crm_group_buy_record.id IS '''ID''';

COMMENT ON COLUMN crm_group_buy_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_group_buy_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_group_buy_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_group_buy_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_group_buy_record.group_buy_id IS '拼团活动ID';

COMMENT ON COLUMN crm_group_buy_record.leader_id IS '团长客户ID';

COMMENT ON COLUMN crm_group_buy_record.member_ids IS '参团客户ID列表';

COMMENT ON COLUMN crm_group_buy_record.current_size IS '当前参团人数';

COMMENT ON COLUMN crm_group_buy_record.status IS 'open(进行中)/success(成团)/failed(超时未成团)';

COMMENT ON COLUMN crm_group_buy_record.expire_at IS '成团截止时间';

COMMENT ON COLUMN crm_group_buy_record.success_at IS '成团时间';

CREATE TABLE crm_group_sop (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    group_ids jsonb,
    trigger_type character varying(32),
    trigger_data text,
    action_type character varying(32),
    action_data text,
    status character varying(16) DEFAULT 'active'::character varying
);

COMMENT ON COLUMN crm_group_sop.id IS '''ID''';

COMMENT ON COLUMN crm_group_sop.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_group_sop.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_group_sop.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_group_sop.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_group_sop.name IS '规则名称';

COMMENT ON COLUMN crm_group_sop.group_ids IS '目标群聊ID列表(空=全部群)';

COMMENT ON COLUMN crm_group_sop.trigger_type IS 'trigger: daily(每日定时)/new_member(新成员入群)/keyword(关键词)';

COMMENT ON COLUMN crm_group_sop.trigger_data IS '触发配置JSON(如每日时间/关键词列表)';

COMMENT ON COLUMN crm_group_sop.action_type IS '动作 send_message(发消息)/send_material(发素材)';

COMMENT ON COLUMN crm_group_sop.action_data IS '动作内容(消息文本/素材ID)';

COMMENT ON COLUMN crm_group_sop.status IS 'active/disabled';

CREATE TABLE crm_group_sop_task (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    rule_id bigint,
    group_id bigint,
    user_id bigint,
    action_type character varying(32),
    action_data text,
    execute_at timestamp with time zone,
    status character varying(16) DEFAULT 'pending'::character varying,
    done_at timestamp with time zone
);

COMMENT ON COLUMN crm_group_sop_task.id IS '''ID''';

COMMENT ON COLUMN crm_group_sop_task.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_group_sop_task.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_group_sop_task.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_group_sop_task.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_group_sop_task.rule_id IS '群SOP规则ID';

COMMENT ON COLUMN crm_group_sop_task.group_id IS '群聊ID';

COMMENT ON COLUMN crm_group_sop_task.user_id IS '执行人(群主)ID';

COMMENT ON COLUMN crm_group_sop_task.action_type IS '动作类型';

COMMENT ON COLUMN crm_group_sop_task.action_data IS '动作内容';

COMMENT ON COLUMN crm_group_sop_task.execute_at IS '应执行时间';

COMMENT ON COLUMN crm_group_sop_task.status IS 'pending/done/skipped';

COMMENT ON COLUMN crm_group_sop_task.done_at IS '实际执行时间';

CREATE TABLE crm_income_category (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    type character varying(16),
    status boolean DEFAULT true
);

COMMENT ON COLUMN crm_income_category.id IS '''ID''';

COMMENT ON COLUMN crm_income_category.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_income_category.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_income_category.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_income_category.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_income_category.name IS '类别名称';

COMMENT ON COLUMN crm_income_category.type IS 'income/expense';

COMMENT ON COLUMN crm_income_category.status IS '是否启用';

CREATE TABLE crm_industry_dict (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    name character varying(64),
    sort bigint DEFAULT 0,
    enabled boolean DEFAULT true
);

COMMENT ON COLUMN crm_industry_dict.id IS '''ID''';

COMMENT ON COLUMN crm_industry_dict.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_industry_dict.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_industry_dict.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_industry_dict.name IS '行业名称';

COMMENT ON COLUMN crm_industry_dict.sort IS '排序(越小越靠前)';

COMMENT ON COLUMN crm_industry_dict.enabled IS '是否启用';

CREATE TABLE crm_inheritance (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    from_user_id bigint,
    to_user_id bigint,
    type character varying(16),
    customer_ids jsonb,
    customer_cnt bigint,
    status character varying(16) DEFAULT 'done'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_inheritance.id IS '''ID''';

COMMENT ON COLUMN crm_inheritance.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_inheritance.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_inheritance.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_inheritance.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_inheritance.from_user_id IS '原归属销售ID';

COMMENT ON COLUMN crm_inheritance.to_user_id IS '新归属销售ID';

COMMENT ON COLUMN crm_inheritance.type IS 'resign(离职继承)/transfer(在职继承)';

COMMENT ON COLUMN crm_inheritance.customer_ids IS '继承的客户ID列表';

COMMENT ON COLUMN crm_inheritance.customer_cnt IS '继承客户数';

COMMENT ON COLUMN crm_inheritance.status IS 'done/failed';

COMMENT ON COLUMN crm_inheritance.remark IS '备注';

CREATE TABLE crm_invoice (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    invoice_no character varying(64),
    order_id bigint,
    customer_id bigint,
    type character varying(16),
    amount numeric(16,2),
    tax_rate numeric(6,4),
    title character varying(255),
    tax_no character varying(64),
    issue_date timestamp with time zone,
    status character varying(16) DEFAULT 'pending'::character varying
);

COMMENT ON COLUMN crm_invoice.id IS '''ID''';

COMMENT ON COLUMN crm_invoice.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_invoice.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_invoice.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_invoice.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_invoice.invoice_no IS '发票号';

COMMENT ON COLUMN crm_invoice.order_id IS '关联合同ID';

COMMENT ON COLUMN crm_invoice.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_invoice.type IS '发票类型 normal/special/electronic';

COMMENT ON COLUMN crm_invoice.amount IS '开票金额';

COMMENT ON COLUMN crm_invoice.tax_rate IS '税率';

COMMENT ON COLUMN crm_invoice.title IS '发票抬头';

COMMENT ON COLUMN crm_invoice.tax_no IS '税号';

COMMENT ON COLUMN crm_invoice.issue_date IS '开票日期';

COMMENT ON COLUMN crm_invoice.status IS 'pending(待开)/issued(已开)/void(已作废)';

CREATE TABLE crm_knowledge (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    knowledge_type_id bigint,
    title character varying(255),
    content text,
    attachments jsonb,
    visibility character varying(16) DEFAULT 'company'::character varying,
    author_id bigint,
    status character varying(16) DEFAULT 'published'::character varying
);

COMMENT ON COLUMN crm_knowledge.id IS '''ID''';

COMMENT ON COLUMN crm_knowledge.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_knowledge.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_knowledge.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_knowledge.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_knowledge.knowledge_type_id IS '知识库分类ID(关联CrmKnowledgeType)';

COMMENT ON COLUMN crm_knowledge.title IS '标题';

COMMENT ON COLUMN crm_knowledge.content IS '内容(富文本)';

COMMENT ON COLUMN crm_knowledge.attachments IS '附件列表';

COMMENT ON COLUMN crm_knowledge.visibility IS '可见范围 company(全公司)/department(部门)/role(角色)/person(指定人)';

COMMENT ON COLUMN crm_knowledge.author_id IS '作者';

COMMENT ON COLUMN crm_knowledge.status IS 'draft/published/archived';

CREATE TABLE crm_knowledge_type (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    sort bigint DEFAULT 0
);

COMMENT ON COLUMN crm_knowledge_type.id IS '''ID''';

COMMENT ON COLUMN crm_knowledge_type.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_knowledge_type.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_knowledge_type.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_knowledge_type.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_knowledge_type.name IS '分类名称';

COMMENT ON COLUMN crm_knowledge_type.sort IS '排序';

CREATE TABLE crm_landing_page (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    title character varying(255),
    slug character varying(64),
    template character varying(32) DEFAULT 'default'::character varying,
    form_fields jsonb,
    submit_count bigint DEFAULT 0,
    status character varying(16) DEFAULT 'active'::character varying
);

COMMENT ON COLUMN crm_landing_page.id IS '''ID''';

COMMENT ON COLUMN crm_landing_page.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_landing_page.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_landing_page.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_landing_page.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_landing_page.activity_id IS '关联活动ID';

COMMENT ON COLUMN crm_landing_page.title IS '落地页标题';

COMMENT ON COLUMN crm_landing_page.slug IS 'URL slug(唯一)';

COMMENT ON COLUMN crm_landing_page.template IS '模板 default/simple/form';

COMMENT ON COLUMN crm_landing_page.form_fields IS '表单字段(name/mobile/company)';

COMMENT ON COLUMN crm_landing_page.submit_count IS '提交数';

COMMENT ON COLUMN crm_landing_page.status IS 'active/disabled';

CREATE TABLE crm_lead (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    owner_user_id bigint,
    title character varying(255),
    company character varying(255),
    name character varying(128),
    mobile character varying(32),
    source character varying(32),
    status character varying(32),
    remark character varying(1024),
    pool_status smallint DEFAULT 0,
    pool_at timestamp with time zone,
    convert_customer_id bigint,
    convert_at timestamp with time zone,
    convert_remark character varying(512),
    email character varying(128),
    "position" character varying(64),
    address character varying(255),
    province character varying(32),
    city character varying(32),
    district character varying(32),
    next_followup_at timestamp with time zone,
    next_action character varying(512)
);

COMMENT ON COLUMN crm_lead.id IS '''ID''';

COMMENT ON COLUMN crm_lead.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_lead.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_lead.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_lead.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_lead.customer_id IS '关联客户ID(可空)';

COMMENT ON COLUMN crm_lead.owner_user_id IS '归属销售用户ID';

COMMENT ON COLUMN crm_lead.title IS '线索标题';

COMMENT ON COLUMN crm_lead.company IS '公司名称';

COMMENT ON COLUMN crm_lead.name IS '联系人姓名';

COMMENT ON COLUMN crm_lead.mobile IS '联系电话';

COMMENT ON COLUMN crm_lead.source IS '线索来源';

COMMENT ON COLUMN crm_lead.status IS 'new/contacted/qualified/lost';

COMMENT ON COLUMN crm_lead.remark IS '备注';

COMMENT ON COLUMN crm_lead.pool_status IS '线索池状态 0-非池 1-池中待领';

COMMENT ON COLUMN crm_lead.pool_at IS '进入线索池时间';

COMMENT ON COLUMN crm_lead.convert_customer_id IS '转化后的客户ID';

COMMENT ON COLUMN crm_lead.convert_at IS '转化时间';

COMMENT ON COLUMN crm_lead.convert_remark IS '转化备注';

COMMENT ON COLUMN crm_lead.email IS '邮箱';

COMMENT ON COLUMN crm_lead."position" IS '职位';

COMMENT ON COLUMN crm_lead.address IS '详细地址';

COMMENT ON COLUMN crm_lead.province IS '省';

COMMENT ON COLUMN crm_lead.city IS '市';

COMMENT ON COLUMN crm_lead.district IS '区/县';

COMMENT ON COLUMN crm_lead.next_followup_at IS '线索下次跟进时间';

COMMENT ON COLUMN crm_lead.next_action IS '线索下一步行动';

CREATE TABLE crm_lead_pool (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    lead_id bigint,
    source character varying(32)
);

COMMENT ON COLUMN crm_lead_pool.id IS '''ID''';

COMMENT ON COLUMN crm_lead_pool.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_lead_pool.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_lead_pool.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_lead_pool.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_lead_pool.lead_id IS '线索ID';

COMMENT ON COLUMN crm_lead_pool.source IS '入池来源 manual/auto';

CREATE TABLE crm_lead_source (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(64),
    sort bigint DEFAULT 0,
    enabled boolean DEFAULT true
);

COMMENT ON COLUMN crm_lead_source.id IS '''ID''';

COMMENT ON COLUMN crm_lead_source.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_lead_source.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_lead_source.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_lead_source.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_lead_source.name IS '来源名称';

COMMENT ON COLUMN crm_lead_source.sort IS '排序(越小越靠前)';

COMMENT ON COLUMN crm_lead_source.enabled IS '是否启用';

CREATE TABLE crm_leave (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    type character varying(32),
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    days numeric(8,2),
    reason character varying(512),
    status character varying(16) DEFAULT 'pending'::character varying
);

COMMENT ON COLUMN crm_leave.id IS '''ID''';

COMMENT ON COLUMN crm_leave.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_leave.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_leave.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_leave.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_leave.user_id IS '员工ID';

COMMENT ON COLUMN crm_leave.type IS '请假类型 sick/personal/annual/other';

COMMENT ON COLUMN crm_leave.start_at IS '开始时间';

COMMENT ON COLUMN crm_leave.end_at IS '结束时间';

COMMENT ON COLUMN crm_leave.days IS '请假天数';

COMMENT ON COLUMN crm_leave.reason IS '请假原因';

COMMENT ON COLUMN crm_leave.status IS 'pending/approved/rejected';

CREATE TABLE crm_lottery (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    prizes jsonb,
    daily_limit bigint DEFAULT 1,
    total_limit bigint DEFAULT 0,
    drawn_count bigint DEFAULT 0,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_lottery.id IS '''ID''';

COMMENT ON COLUMN crm_lottery.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_lottery.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_lottery.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_lottery.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_lottery.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_lottery.name IS '抽奖活动名称';

COMMENT ON COLUMN crm_lottery.prizes IS '奖品配置JSON[{name,type,weight,count,issued}]';

COMMENT ON COLUMN crm_lottery.daily_limit IS '每人每日抽奖次数';

COMMENT ON COLUMN crm_lottery.total_limit IS '总抽奖次数(0=不限)';

COMMENT ON COLUMN crm_lottery.drawn_count IS '已抽次数';

COMMENT ON COLUMN crm_lottery.start_at IS '开始时间';

COMMENT ON COLUMN crm_lottery.end_at IS '结束时间';

COMMENT ON COLUMN crm_lottery.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_lottery.remark IS '备注';

CREATE TABLE crm_lottery_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    lottery_id bigint,
    customer_id bigint,
    prize_name character varying(128),
    prize_type character varying(32),
    is_win boolean,
    drawn_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_lottery_record.id IS '''ID''';

COMMENT ON COLUMN crm_lottery_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_lottery_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_lottery_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_lottery_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_lottery_record.lottery_id IS '抽奖活动ID';

COMMENT ON COLUMN crm_lottery_record.customer_id IS '客户ID';

COMMENT ON COLUMN crm_lottery_record.prize_name IS '奖品名称';

COMMENT ON COLUMN crm_lottery_record.prize_type IS '奖品类型 coupon/cash/gift/thanks';

COMMENT ON COLUMN crm_lottery_record.is_win IS '是否中奖(thanks=未中奖)';

COMMENT ON COLUMN crm_lottery_record.drawn_at IS '抽奖时间';

COMMENT ON COLUMN crm_lottery_record.remark IS '备注';

CREATE TABLE crm_notice (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    title character varying(255),
    content text,
    type character varying(16) DEFAULT 'info'::character varying,
    publish_at timestamp with time zone,
    expire_at timestamp with time zone,
    status character varying(16) DEFAULT 'draft'::character varying
);

COMMENT ON COLUMN crm_notice.id IS '''ID''';

COMMENT ON COLUMN crm_notice.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_notice.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_notice.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_notice.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_notice.title IS '标题';

COMMENT ON COLUMN crm_notice.content IS '内容';

COMMENT ON COLUMN crm_notice.type IS 'info/warning/urgent';

COMMENT ON COLUMN crm_notice.publish_at IS '发布时间';

COMMENT ON COLUMN crm_notice.expire_at IS '过期时间';

COMMENT ON COLUMN crm_notice.status IS 'draft/published/expired';

CREATE TABLE crm_opportunity (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    lead_id bigint,
    owner_user_id bigint,
    stage_id bigint,
    title character varying(255),
    product character varying(128),
    amount numeric(16,2),
    expected_close_date timestamp with time zone,
    status character varying(32),
    remark character varying(1024),
    product_details jsonb,
    probability bigint DEFAULT 0,
    expected_revenue numeric(16,2),
    competitor character varying(255),
    next_step character varying(512),
    lost_reason character varying(512),
    won_reason character varying(512),
    actual_amount numeric(16,2),
    won_at timestamp with time zone,
    lost_at timestamp with time zone
);

COMMENT ON COLUMN crm_opportunity.id IS '''ID''';

COMMENT ON COLUMN crm_opportunity.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_opportunity.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_opportunity.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_opportunity.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_opportunity.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_opportunity.lead_id IS '来源线索ID';

COMMENT ON COLUMN crm_opportunity.owner_user_id IS '归属销售用户ID';

COMMENT ON COLUMN crm_opportunity.stage_id IS '当前阶段ID';

COMMENT ON COLUMN crm_opportunity.title IS '商机名称';

COMMENT ON COLUMN crm_opportunity.product IS '产品/服务';

COMMENT ON COLUMN crm_opportunity.amount IS '预计金额';

COMMENT ON COLUMN crm_opportunity.expected_close_date IS '预计成交日期';

COMMENT ON COLUMN crm_opportunity.status IS 'open/won/lost';

COMMENT ON COLUMN crm_opportunity.remark IS '备注';

COMMENT ON COLUMN crm_opportunity.product_details IS '产品明细JSON数组[{name,spec,qty,price,amount}]';

COMMENT ON COLUMN crm_opportunity.probability IS '成交概率(%)';

COMMENT ON COLUMN crm_opportunity.expected_revenue IS '预计收入';

COMMENT ON COLUMN crm_opportunity.competitor IS '竞争对手';

COMMENT ON COLUMN crm_opportunity.next_step IS '下一步行动';

COMMENT ON COLUMN crm_opportunity.lost_reason IS '输单原因';

COMMENT ON COLUMN crm_opportunity.won_reason IS '赢单原因';

COMMENT ON COLUMN crm_opportunity.actual_amount IS '实际成交金额';

COMMENT ON COLUMN crm_opportunity.won_at IS '赢单时间';

COMMENT ON COLUMN crm_opportunity.lost_at IS '输单时间';

CREATE TABLE crm_order (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    opportunity_id bigint,
    user_id bigint,
    order_no character varying(64),
    title character varying(255),
    amount numeric(16,2),
    paid_amount numeric(16,2) DEFAULT 0,
    status character varying(32),
    pay_status character varying(32),
    signed_at timestamp with time zone,
    coupon_id bigint,
    coupon_amount numeric(16,2) DEFAULT 0,
    remark character varying(1024),
    contract_type character varying(32),
    discount_amount numeric(16,2) DEFAULT 0,
    tax_amount numeric(16,2) DEFAULT 0,
    delivery_date timestamp with time zone,
    effective_date timestamp with time zone,
    expire_date timestamp with time zone,
    revoke_reason character varying(512),
    revoke_at timestamp with time zone,
    project_id bigint,
    workorder_id bigint
);

COMMENT ON COLUMN crm_order.id IS '''ID''';

COMMENT ON COLUMN crm_order.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_order.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_order.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_order.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_order.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_order.opportunity_id IS '来源商机ID';

COMMENT ON COLUMN crm_order.user_id IS '签约销售用户ID';

COMMENT ON COLUMN crm_order.order_no IS '合同/订单号(租户内唯一)';

COMMENT ON COLUMN crm_order.title IS '合同/订单名称';

COMMENT ON COLUMN crm_order.amount IS '合同金额';

COMMENT ON COLUMN crm_order.paid_amount IS '已收金额';

COMMENT ON COLUMN crm_order.status IS 'draft/signed/completed/cancelled';

COMMENT ON COLUMN crm_order.pay_status IS '收款状态 unpaid/partial/paid';

COMMENT ON COLUMN crm_order.signed_at IS '签约时间';

COMMENT ON COLUMN crm_order.coupon_id IS '关联优惠券ID(可空)';

COMMENT ON COLUMN crm_order.coupon_amount IS '优惠券抵扣金额';

COMMENT ON COLUMN crm_order.remark IS '备注';

COMMENT ON COLUMN crm_order.contract_type IS '合同类型';

COMMENT ON COLUMN crm_order.discount_amount IS '折扣金额';

COMMENT ON COLUMN crm_order.tax_amount IS '税额';

COMMENT ON COLUMN crm_order.delivery_date IS '交付日期';

COMMENT ON COLUMN crm_order.effective_date IS '生效日期';

COMMENT ON COLUMN crm_order.expire_date IS '到期日期';

COMMENT ON COLUMN crm_order.revoke_reason IS '作废原因';

COMMENT ON COLUMN crm_order.revoke_at IS '作废时间';

COMMENT ON COLUMN crm_order.project_id IS '关联项目ID(可空)';

COMMENT ON COLUMN crm_order.workorder_id IS '关联工单ID(可空)';

CREATE TABLE crm_order_attachment (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    order_id bigint,
    file_name character varying(255),
    file_url character varying(512),
    file_size bigint,
    file_type character varying(32),
    uploaded_by bigint,
    storage_key character varying(255),
    sha256 character varying(64)
);

COMMENT ON COLUMN crm_order_attachment.id IS '''ID''';

COMMENT ON COLUMN crm_order_attachment.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_order_attachment.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_order_attachment.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_order_attachment.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_order_attachment.order_id IS '关联订单ID';

COMMENT ON COLUMN crm_order_attachment.file_name IS '文件名';

COMMENT ON COLUMN crm_order_attachment.file_url IS '文件URL';

COMMENT ON COLUMN crm_order_attachment.file_size IS '文件大小(字节)';

COMMENT ON COLUMN crm_order_attachment.file_type IS '文件类型';

COMMENT ON COLUMN crm_order_attachment.uploaded_by IS '上传人';

COMMENT ON COLUMN crm_order_attachment.storage_key IS '私有文件存储键';

COMMENT ON COLUMN crm_order_attachment.sha256 IS '文件内容摘要';

CREATE TABLE crm_order_product (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    order_id bigint,
    product_name character varying(255),
    spec character varying(255),
    unit character varying(32),
    qty bigint,
    unit_price numeric(16,2),
    discount numeric(16,2),
    amount numeric(16,2),
    remark character varying(512)
);

COMMENT ON COLUMN crm_order_product.id IS '''ID''';

COMMENT ON COLUMN crm_order_product.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_order_product.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_order_product.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_order_product.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_order_product.order_id IS '关联订单ID';

COMMENT ON COLUMN crm_order_product.product_name IS '产品名称';

COMMENT ON COLUMN crm_order_product.spec IS '规格';

COMMENT ON COLUMN crm_order_product.unit IS '单位';

COMMENT ON COLUMN crm_order_product.qty IS '数量';

COMMENT ON COLUMN crm_order_product.unit_price IS '单价';

COMMENT ON COLUMN crm_order_product.discount IS '折扣';

COMMENT ON COLUMN crm_order_product.amount IS '小计金额';

COMMENT ON COLUMN crm_order_product.remark IS '备注';

CREATE TABLE crm_order_progress (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    order_id bigint,
    node_name character varying(128),
    sort bigint,
    status character varying(16) DEFAULT 'pending'::character varying,
    plan_date timestamp with time zone,
    done_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_order_progress.id IS '''ID''';

COMMENT ON COLUMN crm_order_progress.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_order_progress.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_order_progress.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_order_progress.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_order_progress.order_id IS '关联订单ID';

COMMENT ON COLUMN crm_order_progress.node_name IS '节点名称';

COMMENT ON COLUMN crm_order_progress.sort IS '排序';

COMMENT ON COLUMN crm_order_progress.status IS 'pending(待执行)/doing(执行中)/done(已完成)/skipped(已跳过)';

COMMENT ON COLUMN crm_order_progress.plan_date IS '计划日期';

COMMENT ON COLUMN crm_order_progress.done_at IS '完成日期';

COMMENT ON COLUMN crm_order_progress.remark IS '备注';

CREATE TABLE crm_other_expense (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    category_id bigint,
    account_id bigint,
    amount numeric(16,2),
    occur_date timestamp with time zone,
    customer_id bigint,
    remark character varying(512),
    status character varying(16) DEFAULT 'draft'::character varying
);

COMMENT ON COLUMN crm_other_expense.id IS '''ID''';

COMMENT ON COLUMN crm_other_expense.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_other_expense.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_other_expense.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_other_expense.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_other_expense.no IS '单号';

COMMENT ON COLUMN crm_other_expense.category_id IS '收支类别ID';

COMMENT ON COLUMN crm_other_expense.account_id IS '账户ID';

COMMENT ON COLUMN crm_other_expense.amount IS '金额';

COMMENT ON COLUMN crm_other_expense.occur_date IS '发生日期';

COMMENT ON COLUMN crm_other_expense.customer_id IS '关联客户ID(可空)';

COMMENT ON COLUMN crm_other_expense.remark IS '备注';

COMMENT ON COLUMN crm_other_expense.status IS 'draft/confirmed/cancelled';

CREATE TABLE crm_other_income (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    category_id bigint,
    account_id bigint,
    amount numeric(16,2),
    occur_date timestamp with time zone,
    customer_id bigint,
    remark character varying(512),
    status character varying(16) DEFAULT 'draft'::character varying
);

COMMENT ON COLUMN crm_other_income.id IS '''ID''';

COMMENT ON COLUMN crm_other_income.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_other_income.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_other_income.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_other_income.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_other_income.no IS '单号';

COMMENT ON COLUMN crm_other_income.category_id IS '收支类别ID';

COMMENT ON COLUMN crm_other_income.account_id IS '账户ID';

COMMENT ON COLUMN crm_other_income.amount IS '金额';

COMMENT ON COLUMN crm_other_income.occur_date IS '发生日期';

COMMENT ON COLUMN crm_other_income.customer_id IS '关联客户ID(可空)';

COMMENT ON COLUMN crm_other_income.remark IS '备注';

COMMENT ON COLUMN crm_other_income.status IS 'draft/confirmed/cancelled';

CREATE TABLE crm_pipeline_stage (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(64),
    sort bigint,
    probability bigint DEFAULT 0,
    is_won boolean,
    is_lost boolean,
    color character varying(16) DEFAULT '#1890ff'::character varying,
    description character varying(512)
);

COMMENT ON COLUMN crm_pipeline_stage.id IS '''ID''';

COMMENT ON COLUMN crm_pipeline_stage.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_pipeline_stage.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_pipeline_stage.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_pipeline_stage.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_pipeline_stage.name IS '阶段名称';

COMMENT ON COLUMN crm_pipeline_stage.sort IS '排序';

COMMENT ON COLUMN crm_pipeline_stage.probability IS '成交概率(%)';

COMMENT ON COLUMN crm_pipeline_stage.is_won IS '是否赢单终态';

COMMENT ON COLUMN crm_pipeline_stage.is_lost IS '是否输单终态';

COMMENT ON COLUMN crm_pipeline_stage.color IS '阶段颜色';

COMMENT ON COLUMN crm_pipeline_stage.description IS '阶段描述/退出标准';

CREATE TABLE crm_pool_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    customer_name character varying(128),
    action character varying(16),
    operator_id character varying(64),
    operator_name character varying(64),
    target_user_id character varying(64),
    remark character varying(512)
);

COMMENT ON COLUMN crm_pool_log.id IS '''ID''';

COMMENT ON COLUMN crm_pool_log.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_pool_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_pool_log.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_pool_log.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_pool_log.customer_id IS '客户ID';

COMMENT ON COLUMN crm_pool_log.customer_name IS '客户名称(快照)';

COMMENT ON COLUMN crm_pool_log.action IS 'claim/recycle/assign';

COMMENT ON COLUMN crm_pool_log.operator_id IS '操作人用户ID';

COMMENT ON COLUMN crm_pool_log.operator_name IS '操作人姓名(快照)';

COMMENT ON COLUMN crm_pool_log.target_user_id IS '分配目标用户ID(assign时)';

COMMENT ON COLUMN crm_pool_log.remark IS '备注';

CREATE TABLE crm_pool_member (
    tenant_id bigint NOT NULL,
    user_id bigint NOT NULL,
    level bigint,
    parent_id bigint,
    private_limit bigint,
    protect_limit bigint,
    lock_limit bigint
);

CREATE TABLE crm_pool_rule (
    stage_days jsonb,
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    recycle_days bigint DEFAULT 0,
    no_deal_days bigint DEFAULT 0,
    enabled boolean,
    claim_limit bigint DEFAULT 0,
    claim_cooldown_days bigint DEFAULT 0,
    protect_days bigint DEFAULT 0
);

COMMENT ON COLUMN crm_pool_rule.id IS '''ID''';

COMMENT ON COLUMN crm_pool_rule.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_pool_rule.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_pool_rule.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_pool_rule.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_pool_rule.recycle_days IS '超N天未跟进自动回收,0=不自动回收';

COMMENT ON COLUMN crm_pool_rule.no_deal_days IS '超N天未成单自动回收,0=不自动回收';

COMMENT ON COLUMN crm_pool_rule.enabled IS '是否启用自动回收';

COMMENT ON COLUMN crm_pool_rule.claim_limit IS '每人最多领取公海客户数,0=不限';

COMMENT ON COLUMN crm_pool_rule.claim_cooldown_days IS '前负责人领取冷却天数,0=不限制';

COMMENT ON COLUMN crm_pool_rule.protect_days IS '领取后保护期天数,保护期内不被自动回收,0=不保护';

CREATE TABLE crm_product (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(255),
    category character varying(64),
    category_id bigint,
    spec character varying(255),
    unit character varying(32),
    price numeric(16,2),
    cost numeric(16,2),
    sku character varying(64),
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512),
    product_no character varying(32),
    stock_qty bigint DEFAULT 0,
    min_stock bigint DEFAULT 0
);

COMMENT ON COLUMN crm_product.id IS '''ID''';

COMMENT ON COLUMN crm_product.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_product.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_product.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_product.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_product.name IS '产品名称';

COMMENT ON COLUMN crm_product.category IS '分类(冗余便于展示)';

COMMENT ON COLUMN crm_product.category_id IS '产品分类ID(关联CrmProductCategory)';

COMMENT ON COLUMN crm_product.spec IS '规格';

COMMENT ON COLUMN crm_product.unit IS '单位';

COMMENT ON COLUMN crm_product.price IS '售价';

COMMENT ON COLUMN crm_product.cost IS '成本价';

COMMENT ON COLUMN crm_product.sku IS 'SKU编码';

COMMENT ON COLUMN crm_product.status IS 'active/disabled';

COMMENT ON COLUMN crm_product.remark IS '备注';

COMMENT ON COLUMN crm_product.product_no IS '产品编号';

COMMENT ON COLUMN crm_product.stock_qty IS '库存数量';

COMMENT ON COLUMN crm_product.min_stock IS '最小库存(预警下限)';

CREATE TABLE crm_product_category (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    sort bigint DEFAULT 0,
    status boolean DEFAULT true,
    remark character varying(512)
);

COMMENT ON COLUMN crm_product_category.id IS '''ID''';

COMMENT ON COLUMN crm_product_category.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_product_category.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_product_category.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_product_category.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_product_category.name IS '分类名称';

COMMENT ON COLUMN crm_product_category.sort IS '排序';

COMMENT ON COLUMN crm_product_category.status IS '是否启用';

COMMENT ON COLUMN crm_product_category.remark IS '备注';

CREATE TABLE crm_project (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    type character varying(32),
    customer_id bigint,
    order_id bigint,
    manager_id bigint,
    amount numeric(16,2),
    start_date timestamp with time zone,
    end_date timestamp with time zone,
    status character varying(16) DEFAULT 'planning'::character varying,
    progress bigint DEFAULT 0,
    remark character varying(512),
    project_no character varying(32),
    process_id bigint,
    stage character varying(64),
    team_ids jsonb
);

COMMENT ON COLUMN crm_project.id IS '''ID''';

COMMENT ON COLUMN crm_project.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_project.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_project.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_project.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_project.name IS '项目名称';

COMMENT ON COLUMN crm_project.type IS '项目类型';

COMMENT ON COLUMN crm_project.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_project.order_id IS '关联合同ID';

COMMENT ON COLUMN crm_project.manager_id IS '项目经理';

COMMENT ON COLUMN crm_project.amount IS '项目金额';

COMMENT ON COLUMN crm_project.start_date IS '开始日期';

COMMENT ON COLUMN crm_project.end_date IS '计划结束日期';

COMMENT ON COLUMN crm_project.status IS 'planning(规划中)/active(进行中)/suspended(暂停)/completed(已完成)/cancelled(已取消)';

COMMENT ON COLUMN crm_project.progress IS '进度百分比';

COMMENT ON COLUMN crm_project.remark IS '备注';

COMMENT ON COLUMN crm_project.project_no IS '项目编号';

COMMENT ON COLUMN crm_project.process_id IS '流程模板ID';

COMMENT ON COLUMN crm_project.stage IS '当前阶段';

COMMENT ON COLUMN crm_project.team_ids IS '团队成员ID列表';

CREATE TABLE crm_project_event (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    project_id bigint,
    title character varying(255),
    sort bigint,
    status character varying(16) DEFAULT 'pending'::character varying,
    plan_date timestamp with time zone,
    done_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_project_event.id IS '''ID''';

COMMENT ON COLUMN crm_project_event.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_project_event.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_project_event.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_project_event.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_project_event.project_id IS '关联项目ID';

COMMENT ON COLUMN crm_project_event.title IS '事件标题';

COMMENT ON COLUMN crm_project_event.sort IS '排序';

COMMENT ON COLUMN crm_project_event.status IS 'pending/done/cancelled';

COMMENT ON COLUMN crm_project_event.plan_date IS '计划日期';

COMMENT ON COLUMN crm_project_event.done_at IS '完成日期';

COMMENT ON COLUMN crm_project_event.remark IS '备注';

CREATE TABLE crm_project_file (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    project_id bigint,
    file_name character varying(255),
    file_url character varying(512),
    file_size bigint,
    upload_by bigint
);

COMMENT ON COLUMN crm_project_file.id IS '''ID''';

COMMENT ON COLUMN crm_project_file.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_project_file.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_project_file.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_project_file.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_project_file.project_id IS '关联项目ID';

COMMENT ON COLUMN crm_project_file.file_name IS '文件名';

COMMENT ON COLUMN crm_project_file.file_url IS '文件URL';

COMMENT ON COLUMN crm_project_file.file_size IS '文件大小';

COMMENT ON COLUMN crm_project_file.upload_by IS '上传人';

CREATE TABLE crm_project_task (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    project_id bigint,
    title character varying(255),
    assignee_id bigint,
    status character varying(16) DEFAULT 'pending'::character varying,
    priority character varying(16) DEFAULT 'medium'::character varying,
    due_date timestamp with time zone,
    sort bigint
);

COMMENT ON COLUMN crm_project_task.id IS '''ID''';

COMMENT ON COLUMN crm_project_task.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_project_task.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_project_task.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_project_task.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_project_task.project_id IS '关联项目ID';

COMMENT ON COLUMN crm_project_task.title IS '任务标题';

COMMENT ON COLUMN crm_project_task.assignee_id IS '负责人';

COMMENT ON COLUMN crm_project_task.status IS 'pending/doing/done';

COMMENT ON COLUMN crm_project_task.priority IS 'low/medium/high';

COMMENT ON COLUMN crm_project_task.due_date IS '截止日期';

COMMENT ON COLUMN crm_project_task.sort IS '排序';

CREATE TABLE crm_purchase_order (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    supplier_id bigint,
    warehouse_id bigint,
    amount numeric(16,2),
    paid_amount numeric(16,2) DEFAULT 0,
    status character varying(16) DEFAULT 'draft'::character varying,
    order_date timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_purchase_order.id IS '''ID''';

COMMENT ON COLUMN crm_purchase_order.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_purchase_order.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_purchase_order.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_purchase_order.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_purchase_order.no IS '采购单号';

COMMENT ON COLUMN crm_purchase_order.supplier_id IS '供应商ID';

COMMENT ON COLUMN crm_purchase_order.warehouse_id IS '入库仓库ID';

COMMENT ON COLUMN crm_purchase_order.amount IS '采购金额';

COMMENT ON COLUMN crm_purchase_order.paid_amount IS '已付金额';

COMMENT ON COLUMN crm_purchase_order.status IS 'draft/ordered/instocked/paid/cancelled';

COMMENT ON COLUMN crm_purchase_order.order_date IS '下单日期';

COMMENT ON COLUMN crm_purchase_order.remark IS '备注';

CREATE TABLE crm_quick_followup (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    content character varying(512),
    type character varying(32),
    sort bigint
);

COMMENT ON COLUMN crm_quick_followup.id IS '''ID''';

COMMENT ON COLUMN crm_quick_followup.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_quick_followup.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_quick_followup.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_quick_followup.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_quick_followup.user_id IS '归属用户';

COMMENT ON COLUMN crm_quick_followup.content IS '跟进内容';

COMMENT ON COLUMN crm_quick_followup.type IS '跟进类型 phone/visit/wechat/email';

COMMENT ON COLUMN crm_quick_followup.sort IS '排序';

CREATE TABLE crm_quick_remark (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    content character varying(512),
    sort bigint DEFAULT 0
);

COMMENT ON COLUMN crm_quick_remark.id IS '''ID''';

COMMENT ON COLUMN crm_quick_remark.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_quick_remark.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_quick_remark.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_quick_remark.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_quick_remark.user_id IS '归属用户ID(空=全员共用)';

COMMENT ON COLUMN crm_quick_remark.content IS '备注内容';

COMMENT ON COLUMN crm_quick_remark.sort IS '排序';

CREATE TABLE crm_quota (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    year_month character(7),
    target_amount numeric(16,2) DEFAULT 0
);

COMMENT ON COLUMN crm_quota.id IS '''ID''';

COMMENT ON COLUMN crm_quota.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_quota.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_quota.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_quota.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_quota.user_id IS '销售用户ID';

COMMENT ON COLUMN crm_quota.year_month IS 'YYYY-MM';

COMMENT ON COLUMN crm_quota.target_amount IS '目标金额';

CREATE TABLE crm_quote (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    quote_no character varying(32),
    customer_id bigint,
    contact_id bigint,
    opportunity_id bigint,
    order_id bigint,
    subject character varying(255),
    amount numeric(16,2),
    discount numeric(16,2),
    final_amount numeric(16,2),
    items jsonb,
    valid_until timestamp with time zone,
    status character varying(16) DEFAULT 'draft'::character varying,
    owner_user_id bigint,
    remark character varying(512),
    tax_rate numeric(6,4) DEFAULT 0,
    tax_amount numeric(16,2) DEFAULT 0,
    void_reason character varying(512),
    void_at timestamp with time zone
);

COMMENT ON COLUMN crm_quote.id IS '''ID''';

COMMENT ON COLUMN crm_quote.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_quote.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_quote.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_quote.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_quote.quote_no IS '报价单号';

COMMENT ON COLUMN crm_quote.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_quote.contact_id IS '关联联系人ID';

COMMENT ON COLUMN crm_quote.opportunity_id IS '关联商机ID(可空)';

COMMENT ON COLUMN crm_quote.order_id IS '报价转成的合同ID';

COMMENT ON COLUMN crm_quote.subject IS '报价主题';

COMMENT ON COLUMN crm_quote.amount IS '报价金额';

COMMENT ON COLUMN crm_quote.discount IS '折扣金额';

COMMENT ON COLUMN crm_quote.final_amount IS '最终金额';

COMMENT ON COLUMN crm_quote.items IS '报价明细(JSON数组)';

COMMENT ON COLUMN crm_quote.valid_until IS '报价有效期';

COMMENT ON COLUMN crm_quote.status IS 'draft(草稿)/sent(已发送)/accepted(已接受)/rejected(已拒绝)/void(已作废)';

COMMENT ON COLUMN crm_quote.owner_user_id IS '负责人';

COMMENT ON COLUMN crm_quote.remark IS '备注';

COMMENT ON COLUMN crm_quote.tax_rate IS '税率';

COMMENT ON COLUMN crm_quote.tax_amount IS '税额';

COMMENT ON COLUMN crm_quote.void_reason IS '作废原因';

COMMENT ON COLUMN crm_quote.void_at IS '作废时间';

CREATE TABLE crm_reason_dict (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    category character varying(16),
    name character varying(64),
    sort bigint DEFAULT 0,
    enabled boolean DEFAULT true
);

COMMENT ON COLUMN crm_reason_dict.id IS '''ID''';

COMMENT ON COLUMN crm_reason_dict.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_reason_dict.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_reason_dict.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_reason_dict.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_reason_dict.category IS 'win/lose';

COMMENT ON COLUMN crm_reason_dict.name IS '原因名称';

COMMENT ON COLUMN crm_reason_dict.sort IS '排序(越小越靠前)';

COMMENT ON COLUMN crm_reason_dict.enabled IS '是否启用';

CREATE TABLE crm_receivables (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    order_id bigint,
    customer_id bigint,
    plan_id bigint,
    amount numeric(16,2),
    received_at timestamp with time zone,
    pay_method character varying(32),
    pay_account character varying(128),
    voucher_no character varying(64),
    attachments jsonb,
    status character varying(16) DEFAULT 'confirmed'::character varying,
    remark character varying(512),
    receivables_no character varying(32),
    client_request_id character varying(64),
    request_digest character varying(64),
    approver_id bigint,
    approve_status character varying(16) DEFAULT 'none'::character varying,
    approve_at timestamp with time zone,
    approve_remark character varying(512)
);

COMMENT ON COLUMN crm_receivables.id IS '''ID''';

COMMENT ON COLUMN crm_receivables.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_receivables.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_receivables.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_receivables.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_receivables.order_id IS '关联合同订单ID';

COMMENT ON COLUMN crm_receivables.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_receivables.plan_id IS '关联回款计划ID(可空)';

COMMENT ON COLUMN crm_receivables.amount IS '回款金额';

COMMENT ON COLUMN crm_receivables.received_at IS '实际回款日期';

COMMENT ON COLUMN crm_receivables.pay_method IS '收款方式 cash/transfer/wechat/alipay';

COMMENT ON COLUMN crm_receivables.pay_account IS '收款账户';

COMMENT ON COLUMN crm_receivables.voucher_no IS '凭证号';

COMMENT ON COLUMN crm_receivables.attachments IS '附件URL列表';

COMMENT ON COLUMN crm_receivables.status IS 'pending(待确认)/confirmed(已确认)/void(已作废)';

COMMENT ON COLUMN crm_receivables.remark IS '备注';

COMMENT ON COLUMN crm_receivables.receivables_no IS '回款单号';

COMMENT ON COLUMN crm_receivables.client_request_id IS '客户端登记请求标识';

COMMENT ON COLUMN crm_receivables.request_digest IS '首次登记请求摘要';

COMMENT ON COLUMN crm_receivables.approver_id IS '审批人ID';

COMMENT ON COLUMN crm_receivables.approve_status IS 'none(无需审批)/pending(待审)/approved(通过)/rejected(驳回)';

COMMENT ON COLUMN crm_receivables.approve_at IS '审批时间';

COMMENT ON COLUMN crm_receivables.approve_remark IS '审批意见';

CREATE TABLE crm_receivables_plan (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    order_id bigint,
    customer_id bigint,
    period_no bigint,
    amount numeric(16,2),
    plan_date timestamp with time zone,
    status character varying(16) DEFAULT 'pending'::character varying,
    remark character varying(512),
    contract_ratio numeric(8,4)
);

COMMENT ON COLUMN crm_receivables_plan.id IS '''ID''';

COMMENT ON COLUMN crm_receivables_plan.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_receivables_plan.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_receivables_plan.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_receivables_plan.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_receivables_plan.order_id IS '关联合同订单ID';

COMMENT ON COLUMN crm_receivables_plan.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_receivables_plan.period_no IS '期次';

COMMENT ON COLUMN crm_receivables_plan.amount IS '计划回款金额';

COMMENT ON COLUMN crm_receivables_plan.plan_date IS '计划回款日期';

COMMENT ON COLUMN crm_receivables_plan.status IS 'pending(待回款)/received(已回款)/overdue(逾期)';

COMMENT ON COLUMN crm_receivables_plan.remark IS '备注';

COMMENT ON COLUMN crm_receivables_plan.contract_ratio IS '合同分摊比例';

CREATE TABLE crm_recycle (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    entity_type character varying(32),
    entity_id bigint,
    entity_name character varying(255),
    deleted_by bigint
);

COMMENT ON COLUMN crm_recycle.id IS '''ID''';

COMMENT ON COLUMN crm_recycle.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_recycle.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_recycle.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_recycle.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_recycle.entity_type IS '实体类型 customer/lead/opportunity/order/contact';

COMMENT ON COLUMN crm_recycle.entity_id IS '实体ID';

COMMENT ON COLUMN crm_recycle.entity_name IS '实体名称(冗余便于展示)';

COMMENT ON COLUMN crm_recycle.deleted_by IS '删除人用户ID';

CREATE SEQUENCE crm_recycle_legacy_id_seq
    START WITH -1
    INCREMENT BY -1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;

CREATE TABLE crm_red_packet (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    total_amount numeric(16,2),
    per_amount numeric(16,2),
    total_count bigint,
    issued_count bigint DEFAULT 0,
    invite_required bigint DEFAULT 0,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_red_packet.id IS '''ID''';

COMMENT ON COLUMN crm_red_packet.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_red_packet.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_red_packet.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_red_packet.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_red_packet.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_red_packet.name IS '红包活动名称';

COMMENT ON COLUMN crm_red_packet.total_amount IS '红包总金额';

COMMENT ON COLUMN crm_red_packet.per_amount IS '单个红包金额';

COMMENT ON COLUMN crm_red_packet.total_count IS '红包总个数';

COMMENT ON COLUMN crm_red_packet.issued_count IS '已发放个数';

COMMENT ON COLUMN crm_red_packet.invite_required IS '需邀请人数(0=无门槛)';

COMMENT ON COLUMN crm_red_packet.start_at IS '开始时间';

COMMENT ON COLUMN crm_red_packet.end_at IS '结束时间';

COMMENT ON COLUMN crm_red_packet.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_red_packet.remark IS '备注';

CREATE TABLE crm_red_packet_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    red_packet_id bigint,
    customer_id bigint,
    amount numeric(16,2),
    invite_cnt bigint DEFAULT 0,
    status character varying(16) DEFAULT 'issued'::character varying,
    issued_at timestamp with time zone
);

COMMENT ON COLUMN crm_red_packet_record.id IS '''ID''';

COMMENT ON COLUMN crm_red_packet_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_red_packet_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_red_packet_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_red_packet_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_red_packet_record.red_packet_id IS '红包活动ID';

COMMENT ON COLUMN crm_red_packet_record.customer_id IS '领取客户ID';

COMMENT ON COLUMN crm_red_packet_record.amount IS '领取金额';

COMMENT ON COLUMN crm_red_packet_record.invite_cnt IS '邀请人数';

COMMENT ON COLUMN crm_red_packet_record.status IS 'issued/received/expired';

COMMENT ON COLUMN crm_red_packet_record.issued_at IS '发放时间';

CREATE TABLE crm_reply_timeout (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    customer_id bigint,
    channel character varying(32),
    last_msg_at timestamp with time zone,
    timeout_mins bigint,
    status character varying(16) DEFAULT 'pending'::character varying
);

COMMENT ON COLUMN crm_reply_timeout.id IS '''ID''';

COMMENT ON COLUMN crm_reply_timeout.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_reply_timeout.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_reply_timeout.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_reply_timeout.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_reply_timeout.user_id IS '应回复销售ID';

COMMENT ON COLUMN crm_reply_timeout.customer_id IS '客户ID';

COMMENT ON COLUMN crm_reply_timeout.channel IS '渠道';

COMMENT ON COLUMN crm_reply_timeout.last_msg_at IS '客户最后消息时间';

COMMENT ON COLUMN crm_reply_timeout.timeout_mins IS '超时分钟数';

COMMENT ON COLUMN crm_reply_timeout.status IS 'pending/replied/escalated';

CREATE TABLE crm_role (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    code character varying(64),
    name character varying(128),
    perms jsonb,
    is_default boolean
);

COMMENT ON COLUMN crm_role.id IS '''ID''';

COMMENT ON COLUMN crm_role.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_role.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_role.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_role.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_role.code IS '角色编码 admin/manager/sales';

COMMENT ON COLUMN crm_role.name IS '角色名称';

COMMENT ON COLUMN crm_role.perms IS '权限点编码数组';

COMMENT ON COLUMN crm_role.is_default IS '是否默认角色(新用户自动分配)';

CREATE TABLE crm_sales_rule (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    require_followup boolean,
    followup_days bigint DEFAULT 3
);

COMMENT ON COLUMN crm_sales_rule.id IS '''ID''';

COMMENT ON COLUMN crm_sales_rule.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sales_rule.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sales_rule.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sales_rule.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sales_rule.require_followup IS '移动阶段是否强制校验跟进';

COMMENT ON COLUMN crm_sales_rule.followup_days IS '近N天需有跟进记录';

CREATE TABLE crm_sales_script (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    title character varying(255),
    stage character varying(32),
    industry character varying(64),
    scene character varying(32),
    content text,
    sort bigint DEFAULT 0,
    status character varying(16) DEFAULT 'active'::character varying
);

COMMENT ON COLUMN crm_sales_script.id IS '''ID''';

COMMENT ON COLUMN crm_sales_script.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sales_script.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sales_script.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sales_script.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sales_script.title IS '话术标题';

COMMENT ON COLUMN crm_sales_script.stage IS '适用阶段(prospect/qualify/propose/negotiate/close)';

COMMENT ON COLUMN crm_sales_script.industry IS '适用行业(可空=通用)';

COMMENT ON COLUMN crm_sales_script.scene IS '场景 cold_call/follow_up/objection/closing';

COMMENT ON COLUMN crm_sales_script.content IS '话术内容';

COMMENT ON COLUMN crm_sales_script.sort IS '排序';

COMMENT ON COLUMN crm_sales_script.status IS 'active/disabled';

CREATE TABLE crm_scene (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    entity_type character varying(32),
    name character varying(64),
    conditions jsonb,
    is_default boolean DEFAULT false,
    is_shared boolean DEFAULT false,
    sort bigint
);

COMMENT ON COLUMN crm_scene.id IS '''ID''';

COMMENT ON COLUMN crm_scene.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_scene.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_scene.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_scene.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_scene.user_id IS '归属用户(0=租户级)';

COMMENT ON COLUMN crm_scene.entity_type IS '实体类型 customer/lead/opportunity';

COMMENT ON COLUMN crm_scene.name IS '场景名称';

COMMENT ON COLUMN crm_scene.conditions IS '筛选条件JSON';

COMMENT ON COLUMN crm_scene.is_default IS '是否默认场景';

COMMENT ON COLUMN crm_scene.is_shared IS '是否共享给团队';

COMMENT ON COLUMN crm_scene.sort IS '排序';

CREATE TABLE crm_seas_type (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    rules jsonb,
    group_ids jsonb,
    staff_ids jsonb,
    is_default boolean DEFAULT false,
    remark character varying(512)
);

COMMENT ON COLUMN crm_seas_type.id IS '''ID''';

COMMENT ON COLUMN crm_seas_type.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_seas_type.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_seas_type.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_seas_type.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_seas_type.name IS '公海名称';

COMMENT ON COLUMN crm_seas_type.rules IS '回收规则JSON';

COMMENT ON COLUMN crm_seas_type.group_ids IS '可见部门ID列表';

COMMENT ON COLUMN crm_seas_type.staff_ids IS '可见员工ID列表';

COMMENT ON COLUMN crm_seas_type.is_default IS '是否默认公海(兜底)';

COMMENT ON COLUMN crm_seas_type.remark IS '备注';

CREATE TABLE crm_seckill (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    product_name character varying(255),
    original_price numeric(16,2),
    seckill_price numeric(16,2),
    total_stock bigint,
    sold_count bigint DEFAULT 0,
    limit_per_user bigint DEFAULT 1,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_seckill.id IS '''ID''';

COMMENT ON COLUMN crm_seckill.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_seckill.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_seckill.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_seckill.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_seckill.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_seckill.name IS '秒杀活动名称';

COMMENT ON COLUMN crm_seckill.product_name IS '商品名称';

COMMENT ON COLUMN crm_seckill.original_price IS '原价';

COMMENT ON COLUMN crm_seckill.seckill_price IS '秒杀价';

COMMENT ON COLUMN crm_seckill.total_stock IS '总库存';

COMMENT ON COLUMN crm_seckill.sold_count IS '已售数';

COMMENT ON COLUMN crm_seckill.limit_per_user IS '每人限购';

COMMENT ON COLUMN crm_seckill.start_at IS '开始时间';

COMMENT ON COLUMN crm_seckill.end_at IS '结束时间';

COMMENT ON COLUMN crm_seckill.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_seckill.remark IS '备注';

CREATE TABLE crm_seckill_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    seckill_id bigint,
    customer_id bigint,
    price numeric(16,2),
    order_id bigint,
    status character varying(16) DEFAULT 'grabbed'::character varying,
    grabbed_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN crm_seckill_record.id IS '''ID''';

COMMENT ON COLUMN crm_seckill_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_seckill_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_seckill_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_seckill_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_seckill_record.seckill_id IS '秒杀活动ID';

COMMENT ON COLUMN crm_seckill_record.customer_id IS '客户ID';

COMMENT ON COLUMN crm_seckill_record.price IS '成交价(秒杀价)';

COMMENT ON COLUMN crm_seckill_record.order_id IS '关联订单ID(可空)';

COMMENT ON COLUMN crm_seckill_record.status IS 'grabbed/paid/cancelled';

COMMENT ON COLUMN crm_seckill_record.grabbed_at IS '抢购时间';

COMMENT ON COLUMN crm_seckill_record.remark IS '备注';

CREATE TABLE crm_sensitive_alert (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    customer_id bigint,
    word character varying(128),
    category character varying(32),
    content text,
    action character varying(16),
    status character varying(16) DEFAULT 'pending'::character varying
);

COMMENT ON COLUMN crm_sensitive_alert.id IS '''ID''';

COMMENT ON COLUMN crm_sensitive_alert.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sensitive_alert.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sensitive_alert.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sensitive_alert.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sensitive_alert.user_id IS '触发员工ID';

COMMENT ON COLUMN crm_sensitive_alert.customer_id IS '客户ID(可空)';

COMMENT ON COLUMN crm_sensitive_alert.word IS '触发的敏感词';

COMMENT ON COLUMN crm_sensitive_alert.category IS '敏感词分类';

COMMENT ON COLUMN crm_sensitive_alert.content IS '触发上下文(消息片段)';

COMMENT ON COLUMN crm_sensitive_alert.action IS '动作 warn/block';

COMMENT ON COLUMN crm_sensitive_alert.status IS 'pending/handled/ignored';

CREATE TABLE crm_sensitive_word (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    word character varying(128),
    category character varying(32),
    action character varying(16) DEFAULT 'warn'::character varying,
    status character varying(16) DEFAULT 'active'::character varying
);

COMMENT ON COLUMN crm_sensitive_word.id IS '''ID''';

COMMENT ON COLUMN crm_sensitive_word.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sensitive_word.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sensitive_word.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sensitive_word.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sensitive_word.word IS '敏感词';

COMMENT ON COLUMN crm_sensitive_word.category IS '分类 fly_single(飞单)/abuse(辱骂)/privacy(隐私)/other';

COMMENT ON COLUMN crm_sensitive_word.action IS '动作 warn(提醒)/block(拦截)';

COMMENT ON COLUMN crm_sensitive_word.status IS 'active/disabled';

CREATE TABLE crm_sign_in (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    activity_id bigint,
    name character varying(128),
    daily_coupon_id bigint,
    continuous_rewards jsonb,
    start_at timestamp with time zone,
    end_at timestamp with time zone,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_sign_in.id IS '''ID''';

COMMENT ON COLUMN crm_sign_in.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sign_in.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sign_in.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sign_in.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sign_in.activity_id IS '关联活动ID(可空)';

COMMENT ON COLUMN crm_sign_in.name IS '签到活动名称';

COMMENT ON COLUMN crm_sign_in.daily_coupon_id IS '每日签到送券ID';

COMMENT ON COLUMN crm_sign_in.continuous_rewards IS '连续签到奖励JSON[{days,coupon_id}]';

COMMENT ON COLUMN crm_sign_in.start_at IS '开始时间';

COMMENT ON COLUMN crm_sign_in.end_at IS '结束时间';

COMMENT ON COLUMN crm_sign_in.status IS 'active/ended/disabled';

COMMENT ON COLUMN crm_sign_in.remark IS '备注';

CREATE TABLE crm_sign_in_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    sign_in_id bigint,
    customer_id bigint,
    day character varying(10),
    continuous bigint DEFAULT 1,
    coupon_id bigint
);

COMMENT ON COLUMN crm_sign_in_record.id IS '''ID''';

COMMENT ON COLUMN crm_sign_in_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sign_in_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sign_in_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sign_in_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sign_in_record.sign_in_id IS '签到活动ID';

COMMENT ON COLUMN crm_sign_in_record.customer_id IS '客户ID';

COMMENT ON COLUMN crm_sign_in_record.day IS '签到日期 YYYY-MM-DD';

COMMENT ON COLUMN crm_sign_in_record.continuous IS '连续签到天数';

COMMENT ON COLUMN crm_sign_in_record.coupon_id IS '获得券ID';

CREATE TABLE crm_signin (
    stage_after bigint DEFAULT 0 NOT NULL,
    visit_kind text,
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    customer_id bigint,
    latitude numeric(10,7),
    longitude numeric(10,7),
    address character varying(255),
    photos jsonb,
    remark character varying(512)
);

COMMENT ON COLUMN crm_signin.id IS '''ID''';

COMMENT ON COLUMN crm_signin.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_signin.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_signin.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_signin.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_signin.user_id IS '签到人';

COMMENT ON COLUMN crm_signin.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_signin.latitude IS '纬度';

COMMENT ON COLUMN crm_signin.longitude IS '经度';

COMMENT ON COLUMN crm_signin.address IS '签到地址';

COMMENT ON COLUMN crm_signin.photos IS '签到照片URL列表';

COMMENT ON COLUMN crm_signin.remark IS '备注';

CREATE TABLE crm_smart_card (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    name character varying(64),
    title character varying(128),
    company character varying(128),
    company_intro text,
    address character varying(512),
    province character varying(32),
    city character varying(32),
    district character varying(32),
    phone character varying(32),
    email character varying(128),
    avatar character varying(512),
    intro text,
    tags jsonb,
    products jsonb,
    cases jsonb,
    wechat_qr character varying(512),
    view_count bigint DEFAULT 0,
    share_count bigint DEFAULT 0,
    like_count bigint DEFAULT 0,
    share_code character varying(32),
    status character varying(16) DEFAULT 'active'::character varying
);

COMMENT ON COLUMN crm_smart_card.id IS '''ID''';

COMMENT ON COLUMN crm_smart_card.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_smart_card.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_smart_card.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_smart_card.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_smart_card.user_id IS '销售用户ID';

COMMENT ON COLUMN crm_smart_card.name IS '姓名';

COMMENT ON COLUMN crm_smart_card.title IS '职位/头衔';

COMMENT ON COLUMN crm_smart_card.company IS '公司名';

COMMENT ON COLUMN crm_smart_card.company_intro IS '公司简介';

COMMENT ON COLUMN crm_smart_card.address IS '详细地址';

COMMENT ON COLUMN crm_smart_card.province IS '省';

COMMENT ON COLUMN crm_smart_card.city IS '市';

COMMENT ON COLUMN crm_smart_card.district IS '区/县';

COMMENT ON COLUMN crm_smart_card.phone IS '电话';

COMMENT ON COLUMN crm_smart_card.email IS '邮箱';

COMMENT ON COLUMN crm_smart_card.avatar IS '头像URL';

COMMENT ON COLUMN crm_smart_card.intro IS '个人简介';

COMMENT ON COLUMN crm_smart_card.tags IS '专业标签';

COMMENT ON COLUMN crm_smart_card.products IS '产品/服务列表JSON[{name,desc}]';

COMMENT ON COLUMN crm_smart_card.cases IS '案例列表JSON[{name,desc}]';

COMMENT ON COLUMN crm_smart_card.wechat_qr IS '企业微信二维码URL';

COMMENT ON COLUMN crm_smart_card.view_count IS '浏览数';

COMMENT ON COLUMN crm_smart_card.share_count IS '分享数';

COMMENT ON COLUMN crm_smart_card.like_count IS '点赞数';

COMMENT ON COLUMN crm_smart_card.share_code IS '分享码(短链标识)';

COMMENT ON COLUMN crm_smart_card.status IS 'active/disabled';

CREATE TABLE crm_smart_card_view (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    card_id bigint,
    visitor_id bigint,
    visitor_ip character varying(64),
    visitor_ua character varying(512),
    source character varying(32),
    duration bigint
);

COMMENT ON COLUMN crm_smart_card_view.id IS '''ID''';

COMMENT ON COLUMN crm_smart_card_view.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_smart_card_view.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_smart_card_view.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_smart_card_view.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_smart_card_view.card_id IS '名片ID';

COMMENT ON COLUMN crm_smart_card_view.visitor_id IS '访客客户ID(可空)';

COMMENT ON COLUMN crm_smart_card_view.visitor_ip IS '访客IP';

COMMENT ON COLUMN crm_smart_card_view.visitor_ua IS '访客User-Agent';

COMMENT ON COLUMN crm_smart_card_view.source IS '来源 wecom/xhs/share/qr';

COMMENT ON COLUMN crm_smart_card_view.duration IS '停留秒数';

CREATE TABLE crm_sop_rule (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    trigger_type character varying(32),
    trigger_cond character varying(255),
    action_type character varying(32),
    action_content text,
    followup_type character varying(32),
    delay_hours bigint DEFAULT 0,
    status character varying(16) DEFAULT 'active'::character varying,
    remark character varying(512)
);

COMMENT ON COLUMN crm_sop_rule.id IS '''ID''';

COMMENT ON COLUMN crm_sop_rule.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sop_rule.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sop_rule.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sop_rule.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sop_rule.name IS '规则名称';

COMMENT ON COLUMN crm_sop_rule.trigger_type IS '触发类型 stage_change/tag_added/pool_claim/new_customer';

COMMENT ON COLUMN crm_sop_rule.trigger_cond IS '触发条件(如stage_id或tag_name)';

COMMENT ON COLUMN crm_sop_rule.action_type IS '动作类型 create_followup/send_message';

COMMENT ON COLUMN crm_sop_rule.action_content IS '动作内容(跟进内容模板/消息内容)';

COMMENT ON COLUMN crm_sop_rule.followup_type IS '跟进类型(call/visit/message/meeting)';

COMMENT ON COLUMN crm_sop_rule.delay_hours IS '延迟执行小时数';

COMMENT ON COLUMN crm_sop_rule.status IS 'active/disabled';

COMMENT ON COLUMN crm_sop_rule.remark IS '备注';

CREATE TABLE crm_sop_task (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    rule_id bigint,
    customer_id bigint,
    opportunity_id bigint,
    action_type character varying(32),
    action_content text,
    status character varying(16) DEFAULT 'pending'::character varying,
    execute_at timestamp with time zone,
    done_at timestamp with time zone,
    assign_user_id bigint
);

COMMENT ON COLUMN crm_sop_task.id IS '''ID''';

COMMENT ON COLUMN crm_sop_task.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_sop_task.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_sop_task.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_sop_task.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_sop_task.rule_id IS '规则ID';

COMMENT ON COLUMN crm_sop_task.customer_id IS '客户ID';

COMMENT ON COLUMN crm_sop_task.opportunity_id IS '商机ID(可空)';

COMMENT ON COLUMN crm_sop_task.action_type IS '动作类型';

COMMENT ON COLUMN crm_sop_task.action_content IS '动作内容';

COMMENT ON COLUMN crm_sop_task.status IS 'pending/done/skipped';

COMMENT ON COLUMN crm_sop_task.execute_at IS '计划执行时间';

COMMENT ON COLUMN crm_sop_task.done_at IS '完成时间';

COMMENT ON COLUMN crm_sop_task.assign_user_id IS '分配销售ID';

CREATE TABLE crm_stock_check (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    warehouse_id bigint,
    occur_date timestamp with time zone,
    operator_id bigint,
    status character varying(16) DEFAULT 'draft'::character varying,
    remark character varying(512),
    items jsonb
);

COMMENT ON COLUMN crm_stock_check.id IS '''ID''';

COMMENT ON COLUMN crm_stock_check.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_stock_check.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_stock_check.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_stock_check.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_stock_check.no IS '盘点单号';

COMMENT ON COLUMN crm_stock_check.warehouse_id IS '仓库ID';

COMMENT ON COLUMN crm_stock_check.occur_date IS '盘点日期';

COMMENT ON COLUMN crm_stock_check.operator_id IS '操作人';

COMMENT ON COLUMN crm_stock_check.status IS 'draft/confirmed/cancelled';

COMMENT ON COLUMN crm_stock_check.remark IS '备注';

COMMENT ON COLUMN crm_stock_check.items IS '盘点明细JSON[{product_id,name,book_qty,actual_qty,diff}]';

CREATE TABLE crm_stock_in (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    warehouse_id bigint,
    type character varying(16),
    ref_no character varying(64),
    total_amount numeric(16,2),
    occur_date timestamp with time zone,
    operator_id bigint,
    status character varying(16) DEFAULT 'draft'::character varying,
    remark character varying(512),
    items jsonb
);

COMMENT ON COLUMN crm_stock_in.id IS '''ID''';

COMMENT ON COLUMN crm_stock_in.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_stock_in.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_stock_in.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_stock_in.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_stock_in.no IS '入库单号';

COMMENT ON COLUMN crm_stock_in.warehouse_id IS '仓库ID';

COMMENT ON COLUMN crm_stock_in.type IS 'purchase/return/transfer_in/other';

COMMENT ON COLUMN crm_stock_in.ref_no IS '关联单号(采购单号等)';

COMMENT ON COLUMN crm_stock_in.total_amount IS '总金额';

COMMENT ON COLUMN crm_stock_in.occur_date IS '入库日期';

COMMENT ON COLUMN crm_stock_in.operator_id IS '操作人';

COMMENT ON COLUMN crm_stock_in.status IS 'draft/confirmed/cancelled';

COMMENT ON COLUMN crm_stock_in.remark IS '备注';

COMMENT ON COLUMN crm_stock_in.items IS '明细JSON[{product_id,name,spec,qty,price,amount}]';

CREATE TABLE crm_stock_out (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    warehouse_id bigint,
    type character varying(16),
    ref_no character varying(64),
    total_amount numeric(16,2),
    occur_date timestamp with time zone,
    operator_id bigint,
    status character varying(16) DEFAULT 'draft'::character varying,
    remark character varying(512),
    items jsonb
);

COMMENT ON COLUMN crm_stock_out.id IS '''ID''';

COMMENT ON COLUMN crm_stock_out.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_stock_out.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_stock_out.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_stock_out.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_stock_out.no IS '出库单号';

COMMENT ON COLUMN crm_stock_out.warehouse_id IS '仓库ID';

COMMENT ON COLUMN crm_stock_out.type IS 'sales/return/transfer_out/other';

COMMENT ON COLUMN crm_stock_out.ref_no IS '关联单号';

COMMENT ON COLUMN crm_stock_out.total_amount IS '总金额';

COMMENT ON COLUMN crm_stock_out.occur_date IS '出库日期';

COMMENT ON COLUMN crm_stock_out.operator_id IS '操作人';

COMMENT ON COLUMN crm_stock_out.status IS 'draft/confirmed/cancelled';

COMMENT ON COLUMN crm_stock_out.remark IS '备注';

COMMENT ON COLUMN crm_stock_out.items IS '明细JSON';

CREATE TABLE crm_stock_record (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    warehouse_id bigint,
    product_id bigint,
    type character varying(16),
    qty bigint,
    order_no character varying(64),
    occur_at timestamp with time zone,
    operator_id bigint,
    remark character varying(512)
);

COMMENT ON COLUMN crm_stock_record.id IS '''ID''';

COMMENT ON COLUMN crm_stock_record.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_stock_record.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_stock_record.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_stock_record.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_stock_record.warehouse_id IS '仓库ID';

COMMENT ON COLUMN crm_stock_record.product_id IS '产品ID';

COMMENT ON COLUMN crm_stock_record.type IS '类型 instock(入库)/outstock(出库)/transfer(调拨)/check(盘点)';

COMMENT ON COLUMN crm_stock_record.qty IS '数量(正入库/负出库)';

COMMENT ON COLUMN crm_stock_record.order_no IS '关联单号';

COMMENT ON COLUMN crm_stock_record.occur_at IS '发生时间';

COMMENT ON COLUMN crm_stock_record.operator_id IS '操作人';

COMMENT ON COLUMN crm_stock_record.remark IS '备注';

CREATE TABLE crm_stock_transfer (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    from_warehouse bigint,
    to_warehouse bigint,
    occur_date timestamp with time zone,
    operator_id bigint,
    status character varying(16) DEFAULT 'draft'::character varying,
    remark character varying(512),
    items jsonb
);

COMMENT ON COLUMN crm_stock_transfer.id IS '''ID''';

COMMENT ON COLUMN crm_stock_transfer.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_stock_transfer.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_stock_transfer.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_stock_transfer.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_stock_transfer.no IS '调拨单号';

COMMENT ON COLUMN crm_stock_transfer.from_warehouse IS '调出仓库ID';

COMMENT ON COLUMN crm_stock_transfer.to_warehouse IS '调入仓库ID';

COMMENT ON COLUMN crm_stock_transfer.occur_date IS '调拨日期';

COMMENT ON COLUMN crm_stock_transfer.operator_id IS '操作人';

COMMENT ON COLUMN crm_stock_transfer.status IS 'draft/confirmed/cancelled';

COMMENT ON COLUMN crm_stock_transfer.remark IS '备注';

COMMENT ON COLUMN crm_stock_transfer.items IS '调拨明细JSON';

CREATE TABLE crm_supplier (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(255),
    contact character varying(64),
    phone character varying(32),
    address character varying(255),
    remark character varying(512)
);

COMMENT ON COLUMN crm_supplier.id IS '''ID''';

COMMENT ON COLUMN crm_supplier.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_supplier.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_supplier.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_supplier.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_supplier.name IS '供应商名称';

COMMENT ON COLUMN crm_supplier.contact IS '联系人';

COMMENT ON COLUMN crm_supplier.phone IS '电话';

COMMENT ON COLUMN crm_supplier.address IS '地址';

COMMENT ON COLUMN crm_supplier.remark IS '备注';

CREATE TABLE crm_todo (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    type character varying(32),
    title character varying(255),
    content text,
    ref_type character varying(32),
    ref_id bigint,
    due_at timestamp with time zone,
    status character varying(16) DEFAULT 'pending'::character varying,
    source_id bigint,
    event_key character varying(160) DEFAULT ''::character varying NOT NULL,
    handled_at timestamp with time zone
);

COMMENT ON COLUMN crm_todo.id IS '''ID''';

COMMENT ON COLUMN crm_todo.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_todo.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_todo.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_todo.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_todo.user_id IS '归属用户ID';

COMMENT ON COLUMN crm_todo.type IS '类型 followup/contract_expire/receivables_expire/loss/timeout/task';

COMMENT ON COLUMN crm_todo.title IS '标题';

COMMENT ON COLUMN crm_todo.content IS '内容';

COMMENT ON COLUMN crm_todo.ref_type IS '关联类型 customer/order/lead/opportunity';

COMMENT ON COLUMN crm_todo.ref_id IS '关联ID';

COMMENT ON COLUMN crm_todo.due_at IS '到期时间';

COMMENT ON COLUMN crm_todo.status IS 'pending(待处理)/done(已处理)/ignored(已忽略)/cancelled(已失效)';

COMMENT ON COLUMN crm_todo.source_id IS '提醒源ID(回款计划或客户)';

COMMENT ON COLUMN crm_todo.event_key IS '同一提醒事件去重键';

COMMENT ON COLUMN crm_todo.handled_at IS '处理或失效时间';

CREATE TABLE crm_transfer_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    customer_id bigint,
    from_user_id bigint,
    to_user_id bigint,
    reason character varying(512),
    operator_user_id bigint
);

COMMENT ON COLUMN crm_transfer_log.id IS '''ID''';

COMMENT ON COLUMN crm_transfer_log.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_transfer_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_transfer_log.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_transfer_log.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_transfer_log.customer_id IS '客户ID';

COMMENT ON COLUMN crm_transfer_log.from_user_id IS '原归属销售ID';

COMMENT ON COLUMN crm_transfer_log.to_user_id IS '新归属销售ID';

COMMENT ON COLUMN crm_transfer_log.reason IS '转移原因';

COMMENT ON COLUMN crm_transfer_log.operator_user_id IS '操作人ID';

CREATE TABLE crm_visit_comment (
    id bigint NOT NULL,
    tenant_id bigint NOT NULL,
    user_id bigint NOT NULL,
    recipient_id bigint NOT NULL,
    kind text NOT NULL,
    record_id bigint NOT NULL,
    content text NOT NULL,
    created_at timestamp with time zone,
    read_at timestamp with time zone
);

COMMENT ON COLUMN crm_visit_comment.id IS '''ID''';

CREATE TABLE crm_visit_photo (
    id bigint NOT NULL,
    tenant_id bigint NOT NULL,
    signin_id bigint NOT NULL,
    content bytea NOT NULL
);

COMMENT ON COLUMN crm_visit_photo.id IS '''ID''';

CREATE TABLE crm_visit_receipt (
    tenant_id bigint NOT NULL,
    user_id bigint NOT NULL,
    request_id text NOT NULL,
    record_id bigint NOT NULL,
    digest text NOT NULL
);

CREATE TABLE crm_warehouse (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    address character varying(255),
    manager bigint,
    status character varying(16) DEFAULT 'active'::character varying,
    warehouse_no character varying(32)
);

COMMENT ON COLUMN crm_warehouse.id IS '''ID''';

COMMENT ON COLUMN crm_warehouse.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_warehouse.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_warehouse.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_warehouse.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_warehouse.name IS '仓库名称';

COMMENT ON COLUMN crm_warehouse.address IS '仓库地址';

COMMENT ON COLUMN crm_warehouse.manager IS '仓库管理员';

COMMENT ON COLUMN crm_warehouse.status IS 'active/disabled';

COMMENT ON COLUMN crm_warehouse.warehouse_no IS '仓库编号';

CREATE TABLE crm_wecom_event_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    corp_id character varying(18),
    event character varying(64),
    change_type character varying(64),
    ext_user_id character varying(128),
    ext_customer_id character varying(128),
    handled boolean,
    error character varying(512)
);

COMMENT ON COLUMN crm_wecom_event_log.id IS '''ID''';

COMMENT ON COLUMN crm_wecom_event_log.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_wecom_event_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_wecom_event_log.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_wecom_event_log.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_wecom_event_log.corp_id IS '企微 corp_id';

COMMENT ON COLUMN crm_wecom_event_log.event IS '事件类型(EventType 值)';

COMMENT ON COLUMN crm_wecom_event_log.change_type IS '变更类型(ChangeType 值)';

COMMENT ON COLUMN crm_wecom_event_log.ext_user_id IS '企微员工 userid';

COMMENT ON COLUMN crm_wecom_event_log.ext_customer_id IS '企微外部联系人 external_userid';

COMMENT ON COLUMN crm_wecom_event_log.handled IS '是否命中并处理';

COMMENT ON COLUMN crm_wecom_event_log.error IS '处理失败原因';

CREATE TABLE crm_work_report (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    user_id bigint,
    type character varying(16),
    report_date timestamp with time zone,
    content text,
    plan text,
    status character varying(16) DEFAULT 'submitted'::character varying,
    reviewer_id bigint
);

COMMENT ON COLUMN crm_work_report.id IS '''ID''';

COMMENT ON COLUMN crm_work_report.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_work_report.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_work_report.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_work_report.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_work_report.user_id IS '提交人';

COMMENT ON COLUMN crm_work_report.type IS '类型 daily/weekly/monthly';

COMMENT ON COLUMN crm_work_report.report_date IS '报告日期';

COMMENT ON COLUMN crm_work_report.content IS '报告内容';

COMMENT ON COLUMN crm_work_report.plan IS '下期计划';

COMMENT ON COLUMN crm_work_report.status IS 'submitted(已提交)/reviewed(已审阅)';

COMMENT ON COLUMN crm_work_report.reviewer_id IS '审阅人';

CREATE TABLE crm_work_report_comment (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    report_id bigint,
    user_id bigint,
    content text
);

COMMENT ON COLUMN crm_work_report_comment.id IS '''ID''';

COMMENT ON COLUMN crm_work_report_comment.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_work_report_comment.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_work_report_comment.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_work_report_comment.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_work_report_comment.report_id IS '报告ID';

COMMENT ON COLUMN crm_work_report_comment.user_id IS '评论人';

COMMENT ON COLUMN crm_work_report_comment.content IS '评论内容';

CREATE TABLE crm_workorder (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    no character varying(32),
    title character varying(255),
    type character varying(32),
    customer_id bigint,
    order_id bigint,
    priority character varying(16) DEFAULT 'medium'::character varying,
    assignee_id bigint,
    description text,
    status character varying(16) DEFAULT 'open'::character varying,
    done_at timestamp with time zone,
    workorder_type_id bigint,
    process_id bigint,
    current_stage character varying(64),
    source character varying(32),
    channel character varying(32),
    contact_id bigint,
    satisfaction smallint DEFAULT 0,
    handler_remark text
);

COMMENT ON COLUMN crm_workorder.id IS '''ID''';

COMMENT ON COLUMN crm_workorder.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_workorder.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_workorder.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_workorder.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_workorder.no IS '工单号';

COMMENT ON COLUMN crm_workorder.title IS '标题';

COMMENT ON COLUMN crm_workorder.type IS '工单类型';

COMMENT ON COLUMN crm_workorder.customer_id IS '关联客户ID';

COMMENT ON COLUMN crm_workorder.order_id IS '关联合同ID';

COMMENT ON COLUMN crm_workorder.priority IS 'low/medium/high/urgent';

COMMENT ON COLUMN crm_workorder.assignee_id IS '处理人';

COMMENT ON COLUMN crm_workorder.description IS '问题描述';

COMMENT ON COLUMN crm_workorder.status IS 'open(待处理)/processing(处理中)/done(已完成)/cancelled(已取消)';

COMMENT ON COLUMN crm_workorder.done_at IS '完成时间';

COMMENT ON COLUMN crm_workorder.workorder_type_id IS '工单类型ID';

COMMENT ON COLUMN crm_workorder.process_id IS '流程ID';

COMMENT ON COLUMN crm_workorder.current_stage IS '当前阶段';

COMMENT ON COLUMN crm_workorder.source IS '来源 manual/wechat/system';

COMMENT ON COLUMN crm_workorder.channel IS '渠道';

COMMENT ON COLUMN crm_workorder.contact_id IS '联系人ID';

COMMENT ON COLUMN crm_workorder.satisfaction IS '满意度1-5';

COMMENT ON COLUMN crm_workorder.handler_remark IS '处理备注';

CREATE TABLE crm_workorder_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    workorder_id bigint,
    user_id bigint,
    action character varying(32),
    content text
);

COMMENT ON COLUMN crm_workorder_log.id IS '''ID''';

COMMENT ON COLUMN crm_workorder_log.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_workorder_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_workorder_log.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_workorder_log.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_workorder_log.workorder_id IS '工单ID';

COMMENT ON COLUMN crm_workorder_log.user_id IS '操作人';

COMMENT ON COLUMN crm_workorder_log.action IS 'create/transfer/complete/cancel/comment';

COMMENT ON COLUMN crm_workorder_log.content IS '日志内容';

CREATE TABLE crm_workorder_pool (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    workorder_id bigint,
    source character varying(32)
);

COMMENT ON COLUMN crm_workorder_pool.id IS '''ID''';

COMMENT ON COLUMN crm_workorder_pool.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_workorder_pool.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_workorder_pool.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_workorder_pool.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_workorder_pool.workorder_id IS '工单ID';

COMMENT ON COLUMN crm_workorder_pool.source IS '入池来源 manual/auto';

CREATE TABLE crm_workorder_type (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    name character varying(128),
    sort bigint,
    status boolean DEFAULT true,
    remark character varying(512)
);

COMMENT ON COLUMN crm_workorder_type.id IS '''ID''';

COMMENT ON COLUMN crm_workorder_type.created_at IS '''创建时间''';

COMMENT ON COLUMN crm_workorder_type.updated_at IS '''更新时间''';

COMMENT ON COLUMN crm_workorder_type.deleted_at IS '''删除时间''';

COMMENT ON COLUMN crm_workorder_type.tenant_id IS '归属租户ID';

COMMENT ON COLUMN crm_workorder_type.name IS '类型名称';

COMMENT ON COLUMN crm_workorder_type.sort IS '排序';

COMMENT ON COLUMN crm_workorder_type.status IS '是否启用';

COMMENT ON COLUMN crm_workorder_type.remark IS '备注';

CREATE TABLE customer (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_id character(64),
    name character varying(255),
    "position" text,
    corp_name character varying(255),
    avatar character varying(255),
    type smallint,
    gender smallint,
    unionid character varying(128),
    external_profile jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN customer.id IS '''ID''';

COMMENT ON COLUMN customer.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer.ext_id IS '微信定义的userID';

COMMENT ON COLUMN customer.name IS '名称，微信用户对应微信昵称；企业微信用户，则为联系人或管理员设置的昵称、认证的实名和账号名称';

COMMENT ON COLUMN customer."position" IS '职位,客户为企业微信时使用';

COMMENT ON COLUMN customer.corp_name IS '客户的公司名称,仅当客户ID为企业微信ID时存在';

COMMENT ON COLUMN customer.avatar IS '头像';

COMMENT ON COLUMN customer.type IS '类型,1-微信用户, 2-企业微信用户';

COMMENT ON COLUMN customer.gender IS '性别,0-未知 1-男性 2-女性';

COMMENT ON COLUMN customer.unionid IS '微信开放平台的唯一身份标识(微信unionID)';

COMMENT ON COLUMN customer.external_profile IS '仅当联系人类型是企业微信用户时有此字段';

COMMENT ON COLUMN customer.created_at IS '''创建时间''';

COMMENT ON COLUMN customer.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer.deleted_at IS '''删除时间''';

COMMENT ON COLUMN customer.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE customer_event (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    content text,
    event_type character(64),
    event_name character(64),
    ext_customer_id character(64),
    ext_staff_id character varying(64),
    relate_staff_avatar character varying(128),
    relate_staff_name character varying(255),
    send_at text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_event.id IS '''ID''';

COMMENT ON COLUMN customer_event.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_event.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_event.content IS '事件内容';

COMMENT ON COLUMN customer_event.event_type IS '事件类型';

COMMENT ON COLUMN customer_event.event_name IS '事件名称';

COMMENT ON COLUMN customer_event.ext_customer_id IS '企微定义的客户ID';

COMMENT ON COLUMN customer_event.ext_staff_id IS '微信定义的员工ID';

COMMENT ON COLUMN customer_event.relate_staff_avatar IS '员工头像';

COMMENT ON COLUMN customer_event.relate_staff_name IS '员工名字';

COMMENT ON COLUMN customer_event.send_at IS '提醒类型事件的发送时间';

COMMENT ON COLUMN customer_event.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_event.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_event.deleted_at IS '''删除时间''';

CREATE TABLE customer_info (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_customer_id character(64),
    ext_staff_id character(64),
    age smallint,
    description text,
    email character varying(64),
    phone_number character(64),
    qq character varying(16),
    address character varying(128),
    birthday character(10),
    weibo character varying(128),
    remark_field jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_info.id IS '''ID''';

COMMENT ON COLUMN customer_info.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_info.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_info.ext_customer_id IS '微信客户ID';

COMMENT ON COLUMN customer_info.ext_staff_id IS '微信员工ID';

COMMENT ON COLUMN customer_info.age IS '年龄';

COMMENT ON COLUMN customer_info.description IS '描述';

COMMENT ON COLUMN customer_info.email IS '邮箱';

COMMENT ON COLUMN customer_info.phone_number IS '电话';

COMMENT ON COLUMN customer_info.qq IS 'qq';

COMMENT ON COLUMN customer_info.address IS '地址';

COMMENT ON COLUMN customer_info.birthday IS '生日';

COMMENT ON COLUMN customer_info.weibo IS '微博';

COMMENT ON COLUMN customer_info.remark_field IS '自定义字段的值';

COMMENT ON COLUMN customer_info.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_info.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_info.deleted_at IS '''删除时间''';

CREATE TABLE customer_info_display_rule (
    id bigint NOT NULL,
    ext_corp_id character varying,
    age smallint,
    description smallint,
    email smallint,
    phone_number smallint,
    qq smallint,
    address smallint,
    birthday smallint,
    weibo smallint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_info_display_rule.id IS '''ID''';

COMMENT ON COLUMN customer_info_display_rule.ext_corp_id IS '企业ID';

COMMENT ON COLUMN customer_info_display_rule.age IS '是否展示年龄';

COMMENT ON COLUMN customer_info_display_rule.description IS '是否展示描述';

COMMENT ON COLUMN customer_info_display_rule.email IS '是否展示邮箱';

COMMENT ON COLUMN customer_info_display_rule.phone_number IS '是否展示电话';

COMMENT ON COLUMN customer_info_display_rule.qq IS '是否展示mqq';

COMMENT ON COLUMN customer_info_display_rule.address IS '是否展示地址';

COMMENT ON COLUMN customer_info_display_rule.birthday IS '是否展示生日';

COMMENT ON COLUMN customer_info_display_rule.weibo IS '是否展示微博';

COMMENT ON COLUMN customer_info_display_rule.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_info_display_rule.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_info_display_rule.deleted_at IS '''删除时间''';

CREATE TABLE customer_remark (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name character(64),
    field_type text,
    has_staff_used boolean,
    rank_num bigint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_remark.id IS '''ID''';

COMMENT ON COLUMN customer_remark.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_remark.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_remark.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_remark.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_remark.deleted_at IS '''删除时间''';

CREATE TABLE customer_staff (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_staff_id character(64),
    ext_customer_id character(64),
    remark character varying(255),
    description character varying(255),
    createtime timestamp with time zone,
    remark_corp_name character varying(255),
    remark_mobiles jsonb,
    add_way bigint,
    oper_user_id character varying(255),
    state character varying(255),
    is_notified smallint,
    internal_tag_ids jsonb,
    signature character(64),
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_staff.id IS '''ID''';

COMMENT ON COLUMN customer_staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_staff.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_staff.ext_staff_id IS '员工ID';

COMMENT ON COLUMN customer_staff.ext_customer_id IS '客户ID';

COMMENT ON COLUMN customer_staff.remark IS '员工对客户的备注';

COMMENT ON COLUMN customer_staff.description IS '员工对此客户的描述';

COMMENT ON COLUMN customer_staff.createtime IS '员工添加客户的时间';

COMMENT ON COLUMN customer_staff.remark_corp_name IS '员工对客户备注的企业名称';

COMMENT ON COLUMN customer_staff.remark_mobiles IS '对此客户备注的手机号码';

COMMENT ON COLUMN customer_staff.add_way IS '添加此客户的来源,0-未知来源 1-扫描二维码 2-搜索手机号 3-名片分享 4-群聊 5-手机通讯录 6-微信联系人 7-来自微信的添加好友申请 8-安装第三方应用时自动添加的客服人员 9-搜索邮箱 201-内部成员共享 202-管理员/负责人分配';

COMMENT ON COLUMN customer_staff.oper_user_id IS '发起添加的userid';

COMMENT ON COLUMN customer_staff.state IS '区分客户具体是通过哪个「联系我」添加，由企业通过创建「联系我」方式指定';

COMMENT ON COLUMN customer_staff.is_notified IS '是否已发送通知 1-是 2-否';

COMMENT ON COLUMN customer_staff.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_staff.deleted_at IS '''删除时间''';

CREATE TABLE customer_staff_relation_history (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_staff_id character(64),
    ext_customer_id character(64),
    createtime timestamp with time zone,
    customer_delete_staff_at timestamp with time zone,
    staff_delete_customer_at timestamp with time zone,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_staff_relation_history.id IS '''ID''';

COMMENT ON COLUMN customer_staff_relation_history.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_staff_relation_history.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_staff_relation_history.ext_staff_id IS '员工ID';

COMMENT ON COLUMN customer_staff_relation_history.ext_customer_id IS '客户ID';

COMMENT ON COLUMN customer_staff_relation_history.createtime IS '员工添加客户的时间';

COMMENT ON COLUMN customer_staff_relation_history.customer_delete_staff_at IS '客户删除员工的时间';

COMMENT ON COLUMN customer_staff_relation_history.staff_delete_customer_at IS '员工删除客户的时间';

COMMENT ON COLUMN customer_staff_relation_history.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_staff_relation_history.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_staff_relation_history.deleted_at IS '''删除时间''';

CREATE TABLE customer_staff_tag (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    customer_staff_id bigint,
    ext_tag_id character(64),
    group_name text,
    tag_name text,
    type smallint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_staff_tag.id IS '''ID''';

COMMENT ON COLUMN customer_staff_tag.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_staff_tag.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_staff_tag.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_staff_tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_staff_tag.deleted_at IS '''删除时间''';

CREATE TABLE customer_statistic (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_staff_id character(48),
    total_customer_num bigint,
    increase_customer_num bigint,
    decrease_customer_num bigint,
    date date,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN customer_statistic.id IS '''ID''';

COMMENT ON COLUMN customer_statistic.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN customer_statistic.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN customer_statistic.ext_staff_id IS '外部员工ID';

COMMENT ON COLUMN customer_statistic.total_customer_num IS '客户总数';

COMMENT ON COLUMN customer_statistic.increase_customer_num IS '新增客户总数';

COMMENT ON COLUMN customer_statistic.decrease_customer_num IS '流失客户总数';

COMMENT ON COLUMN customer_statistic.date IS '日期';

COMMENT ON COLUMN customer_statistic.created_at IS '''创建时间''';

COMMENT ON COLUMN customer_statistic.updated_at IS '''更新时间''';

COMMENT ON COLUMN customer_statistic.deleted_at IS '''删除时间''';

CREATE TABLE data_export (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    export_time text,
    status text,
    url text,
    type text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN data_export.id IS '''ID''';

COMMENT ON COLUMN data_export.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN data_export.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN data_export.created_at IS '''创建时间''';

COMMENT ON COLUMN data_export.updated_at IS '''更新时间''';

COMMENT ON COLUMN data_export.deleted_at IS '''删除时间''';

CREATE TABLE department (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_id bigint,
    name character varying(255),
    ext_parent_id bigint,
    "order" bigint,
    welcome_msg_id bigint,
    staff_num bigint DEFAULT 0,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN department.id IS '''ID''';

COMMENT ON COLUMN department.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN department.ext_id IS '企微定义的部门ID';

COMMENT ON COLUMN department.name IS '部门名称';

COMMENT ON COLUMN department.ext_parent_id IS '上级部门ID,根部门为1';

COMMENT ON COLUMN department."order" IS '在父部门中的次序值';

COMMENT ON COLUMN department.welcome_msg_id IS '部门使用的欢迎语';

COMMENT ON COLUMN department.staff_num IS '成员数量';

COMMENT ON COLUMN department.created_at IS '''创建时间''';

COMMENT ON COLUMN department.updated_at IS '''更新时间''';

COMMENT ON COLUMN department.deleted_at IS '''删除时间''';

COMMENT ON COLUMN department.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE event_notify (
    id bigint NOT NULL,
    ext_corp_id character(18),
    event_name text,
    is_notify_admins smallint,
    is_notify_staff smallint,
    notify_type bigint,
    ext_staff_ids jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN event_notify.id IS '''ID''';

COMMENT ON COLUMN event_notify.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN event_notify.event_name IS '时间名称';

COMMENT ON COLUMN event_notify.is_notify_admins IS '1-打开 2-关闭';

COMMENT ON COLUMN event_notify.is_notify_staff IS '1-打开 2-关闭';

COMMENT ON COLUMN event_notify.notify_type IS '通知类型 1-实时 2-定时';

COMMENT ON COLUMN event_notify.ext_staff_ids IS '接收通知的管理员';

COMMENT ON COLUMN event_notify.created_at IS '''创建时间''';

COMMENT ON COLUMN event_notify.updated_at IS '''更新时间''';

COMMENT ON COLUMN event_notify.deleted_at IS '''删除时间''';

CREATE TABLE group_chat (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_chat_id character(64),
    name character varying(255),
    owner character(64),
    owner_name character(64),
    create_time timestamp with time zone,
    notice text,
    admin_list jsonb,
    status smallint DEFAULT 2,
    total bigint DEFAULT 0,
    today_join_member_num bigint DEFAULT 0,
    today_quit_member_num bigint DEFAULT 0,
    owner_avatar_url text,
    owner_role_type text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN group_chat.id IS '''ID''';

COMMENT ON COLUMN group_chat.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat.ext_chat_id IS '群聊id';

COMMENT ON COLUMN group_chat.name IS '群名字';

COMMENT ON COLUMN group_chat.owner IS '群主ExtID';

COMMENT ON COLUMN group_chat.owner_name IS '群主名字';

COMMENT ON COLUMN group_chat.create_time IS '创建时间';

COMMENT ON COLUMN group_chat.notice IS '群公告';

COMMENT ON COLUMN group_chat.admin_list IS '群管理员列表';

COMMENT ON COLUMN group_chat.status IS '群状态 1-解散 2-未解散';

COMMENT ON COLUMN group_chat.total IS '群人数';

COMMENT ON COLUMN group_chat.today_join_member_num IS '今日进群人数';

COMMENT ON COLUMN group_chat.today_quit_member_num IS '今日退群人数';

COMMENT ON COLUMN group_chat.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat.deleted_at IS '''删除时间''';

COMMENT ON COLUMN group_chat.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE group_chat_auto_join_code (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    create_type smallint,
    group_id bigint,
    remark character varying(128),
    auto_reply text,
    day_add_user_limit_enable smallint,
    backup_staff_ids jsonb,
    config_id text,
    qr_code text,
    skip_verify smallint DEFAULT 1,
    state text,
    add_customer_count bigint DEFAULT 0,
    daily_add_customer_limit_enable bigint,
    auto_tag_enable bigint,
    ext_tag_ids jsonb,
    ext_staff_ids jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN group_chat_auto_join_code.id IS '''ID''';

COMMENT ON COLUMN group_chat_auto_join_code.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_auto_join_code.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_auto_join_code.create_type IS '拉群方式，1-群二维码，2-企微活码';

COMMENT ON COLUMN group_chat_auto_join_code.config_id IS '自动拉群码配置ID';

COMMENT ON COLUMN group_chat_auto_join_code.qr_code IS '联系二维码的URL';

COMMENT ON COLUMN group_chat_auto_join_code.skip_verify IS '外部客户添加时是否无需验证，假布尔类型';

COMMENT ON COLUMN group_chat_auto_join_code.state IS '企业自定义的state参数';

COMMENT ON COLUMN group_chat_auto_join_code.add_customer_count IS '扫码添加人次';

COMMENT ON COLUMN group_chat_auto_join_code.daily_add_customer_limit_enable IS '是否开启员工每日添加上限';

COMMENT ON COLUMN group_chat_auto_join_code.auto_tag_enable IS '''是否自动打标签''';

COMMENT ON COLUMN group_chat_auto_join_code.ext_tag_ids IS '''自动打标签绑定的标签ID数组''';

COMMENT ON COLUMN group_chat_auto_join_code.ext_staff_ids IS '''关联的外部员工ID''';

COMMENT ON COLUMN group_chat_auto_join_code.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat_auto_join_code.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat_auto_join_code.deleted_at IS '''删除时间''';

CREATE TABLE group_chat_auto_join_code_staff (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    group_chat_auto_join_code_id bigint,
    daily_add_customer_count bigint DEFAULT 0,
    add_customer_count bigint DEFAULT 0,
    daily_add_customer_limit bigint,
    avatar text,
    staff_id bigint,
    ext_staff_id text,
    name text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN group_chat_auto_join_code_staff.id IS '''ID''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_auto_join_code_staff.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_auto_join_code_staff.group_chat_auto_join_code_id IS '''自动拉群码id''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.daily_add_customer_count IS '''员工每日添加客户计数''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.add_customer_count IS '''员工累计添加客户计数''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.daily_add_customer_limit IS '''员工每日添加客户上限''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.avatar IS '''员工头像''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.staff_id IS '''员工ID''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.ext_staff_id IS '''外部员工ID''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.name IS '''员工名称''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat_auto_join_code_staff.deleted_at IS '''删除时间''';

CREATE TABLE group_chat_group (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name text,
    is_default bigint DEFAULT 2,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN group_chat_group.id IS '''ID''';

COMMENT ON COLUMN group_chat_group.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_group.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_group.is_default IS '''是否为默认分组，1：是；2：否''';

COMMENT ON COLUMN group_chat_group.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat_group.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat_group.deleted_at IS '''删除时间''';

CREATE TABLE group_chat_mass_msg (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    send_type smallint,
    ext_staff_ids json,
    msg jsonb,
    ext_msg_id character varying(33),
    mission_status smallint,
    delivered_num bigint,
    success_num bigint,
    un_delivered_num bigint,
    failed_num bigint,
    send_at text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN group_chat_mass_msg.id IS '''ID''';

COMMENT ON COLUMN group_chat_mass_msg.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_mass_msg.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_mass_msg.send_type IS '1-立即发送,2-定时发送';

COMMENT ON COLUMN group_chat_mass_msg.msg IS '消息内容';

COMMENT ON COLUMN group_chat_mass_msg.ext_msg_id IS '微信消息ID';

COMMENT ON COLUMN group_chat_mass_msg.mission_status IS '创建企业群发消息的状态,1-预约发送,2-发送中,3-发送成功,4-发送失败,5-已取消';

COMMENT ON COLUMN group_chat_mass_msg.delivered_num IS '已发送群主计数';

COMMENT ON COLUMN group_chat_mass_msg.success_num IS '已送达群聊数';

COMMENT ON COLUMN group_chat_mass_msg.un_delivered_num IS '未发送群主计数';

COMMENT ON COLUMN group_chat_mass_msg.failed_num IS '	未送达群聊计数';

COMMENT ON COLUMN group_chat_mass_msg.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat_mass_msg.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat_mass_msg.deleted_at IS '''删除时间''';

CREATE TABLE group_chat_member (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_chat_id character(64),
    userid character(64),
    type smallint,
    join_time bigint,
    join_scene smallint,
    invitor character(64),
    unionid character(64)
);

COMMENT ON COLUMN group_chat_member.id IS '''ID''';

COMMENT ON COLUMN group_chat_member.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_member.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_member.ext_chat_id IS '群聊id';

COMMENT ON COLUMN group_chat_member.userid IS '群成员id';

COMMENT ON COLUMN group_chat_member.type IS '群成员类型';

COMMENT ON COLUMN group_chat_member.join_time IS '入群时间';

COMMENT ON COLUMN group_chat_member.join_scene IS '入群方式';

COMMENT ON COLUMN group_chat_member.invitor IS '邀请者。目前仅当是由本企业内部成员邀请入群时会返回该值';

COMMENT ON COLUMN group_chat_member.unionid IS '外部联系人在微信开放平台的唯一身份标识（微信unionid）';

CREATE TABLE group_chat_qrcode (
    group_chat_auto_join_id bigint,
    "order" bigint,
    qr_media_id text,
    qr_url text,
    user_limit bigint,
    status smallint
);

COMMENT ON COLUMN group_chat_qrcode.group_chat_auto_join_id IS '自动拉群码id';

COMMENT ON COLUMN group_chat_qrcode.qr_media_id IS '群二维码pic media id';

COMMENT ON COLUMN group_chat_qrcode.qr_url IS '群二维码的pic url';

COMMENT ON COLUMN group_chat_qrcode.user_limit IS '群二维码添加好友数上限';

COMMENT ON COLUMN group_chat_qrcode.status IS '群二维码状态,1- 使用中 2-已停用';

CREATE TABLE group_chat_tag (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    group_chat_tag_group_id bigint,
    name character(64),
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN group_chat_tag.id IS '''ID''';

COMMENT ON COLUMN group_chat_tag.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_tag.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_tag.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat_tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat_tag.deleted_at IS '''删除时间''';

CREATE TABLE group_chat_tag_group (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name character(64)
);

COMMENT ON COLUMN group_chat_tag_group.id IS '''ID''';

COMMENT ON COLUMN group_chat_tag_group.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_tag_group.ext_creator_id IS '创建者外部员工ID';

CREATE TABLE group_chat_tags (
    group_chat_id bigint NOT NULL,
    group_chat_tag_id bigint NOT NULL
);

COMMENT ON COLUMN group_chat_tags.group_chat_id IS '''ID''';

COMMENT ON COLUMN group_chat_tags.group_chat_tag_id IS '''ID''';

CREATE TABLE group_chat_welcome_msg (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    content text,
    attachment_type text,
    attachment jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN group_chat_welcome_msg.id IS '''ID''';

COMMENT ON COLUMN group_chat_welcome_msg.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN group_chat_welcome_msg.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN group_chat_welcome_msg.created_at IS '''创建时间''';

COMMENT ON COLUMN group_chat_welcome_msg.updated_at IS '''更新时间''';

COMMENT ON COLUMN group_chat_welcome_msg.deleted_at IS '''删除时间''';

CREATE TABLE internal_tag (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_staff_id character(64),
    name character(64),
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN internal_tag.id IS '''ID''';

COMMENT ON COLUMN internal_tag.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN internal_tag.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN internal_tag.created_at IS '''创建时间''';

COMMENT ON COLUMN internal_tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN internal_tag.deleted_at IS '''删除时间''';

CREATE TABLE mass_msg (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    send_type smallint,
    ext_staff_ids json,
    ext_department_ids json,
    msg jsonb,
    ext_msg_id character varying(33),
    mission_status smallint,
    ext_customer_filter_enable smallint,
    ext_customer_filter jsonb,
    delivered_num bigint,
    success_num bigint,
    un_delivered_num bigint,
    failed_num bigint,
    send_at text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN mass_msg.id IS '''ID''';

COMMENT ON COLUMN mass_msg.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN mass_msg.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN mass_msg.send_type IS '1-立即发送,2-定时发送';

COMMENT ON COLUMN mass_msg.msg IS '消息内容';

COMMENT ON COLUMN mass_msg.ext_msg_id IS '微信消息ID';

COMMENT ON COLUMN mass_msg.mission_status IS '创建企业群发消息的状态,1-预约发送,2-发送中,3-发送成功,4-发送失败,5-已取消';

COMMENT ON COLUMN mass_msg.ext_customer_filter_enable IS '是否有筛选条件';

COMMENT ON COLUMN mass_msg.ext_customer_filter IS '发送客户的筛选条件';

COMMENT ON COLUMN mass_msg.delivered_num IS '已发送消息的员工数';

COMMENT ON COLUMN mass_msg.success_num IS '成功送达消息的员工数';

COMMENT ON COLUMN mass_msg.un_delivered_num IS '需要发送消息的员工总数';

COMMENT ON COLUMN mass_msg.failed_num IS '未送达客户计数';

COMMENT ON COLUMN mass_msg.created_at IS '''创建时间''';

COMMENT ON COLUMN mass_msg.updated_at IS '''更新时间''';

COMMENT ON COLUMN mass_msg.deleted_at IS '''删除时间''';

COMMENT ON COLUMN mass_msg.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE mass_msg_staff (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    mass_msg_id bigint,
    ext_staff_id text,
    ext_customer_id text,
    ext_chat_id text,
    is_sent smallint DEFAULT 2,
    is_delivered smallint DEFAULT 2,
    failed_reason smallint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN mass_msg_staff.id IS '''ID''';

COMMENT ON COLUMN mass_msg_staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN mass_msg_staff.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN mass_msg_staff.created_at IS '''创建时间''';

COMMENT ON COLUMN mass_msg_staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN mass_msg_staff.deleted_at IS '''删除时间''';

CREATE TABLE material (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    material_type text,
    title character(64),
    file_size bigint,
    file_url character varying(512),
    link character varying(255),
    digest text,
    material_tag_list jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN material.id IS '''ID''';

COMMENT ON COLUMN material.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN material.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN material.title IS '素材标题';

COMMENT ON COLUMN material.file_size IS '素材文件大小';

COMMENT ON COLUMN material.file_url IS '素材下载地址';

COMMENT ON COLUMN material.digest IS '链接类型素材的摘要';

COMMENT ON COLUMN material.created_at IS '''创建时间''';

COMMENT ON COLUMN material.updated_at IS '''更新时间''';

COMMENT ON COLUMN material.deleted_at IS '''删除时间''';

COMMENT ON COLUMN material.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE material_lib_tag (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name text,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN material_lib_tag.id IS '''ID''';

COMMENT ON COLUMN material_lib_tag.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN material_lib_tag.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN material_lib_tag.created_at IS '''创建时间''';

COMMENT ON COLUMN material_lib_tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN material_lib_tag.deleted_at IS '''删除时间''';

CREATE TABLE payment_config (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    method character varying(32),
    name character varying(64),
    status smallint DEFAULT 1,
    sort_order bigint DEFAULT 0,
    is_sandbox smallint DEFAULT 0,
    config jsonb DEFAULT '{}'::jsonb
);

COMMENT ON COLUMN payment_config.id IS '''ID''';

COMMENT ON COLUMN payment_config.created_at IS '''创建时间''';

COMMENT ON COLUMN payment_config.updated_at IS '''更新时间''';

COMMENT ON COLUMN payment_config.deleted_at IS '''删除时间''';

COMMENT ON COLUMN payment_config.method IS '支付方式编码';

COMMENT ON COLUMN payment_config.name IS '显示名称';

COMMENT ON COLUMN payment_config.status IS '1-启用 2-停用';

COMMENT ON COLUMN payment_config.sort_order IS '排序';

COMMENT ON COLUMN payment_config.is_sandbox IS '是否沙箱模式';

COMMENT ON COLUMN payment_config.config IS '支付配置(JSON)';

CREATE TABLE permission (
    id bigint NOT NULL,
    name text,
    description text,
    biz_name text,
    biz_identity text,
    operation text,
    identity character varying(50),
    sort_weight bigint DEFAULT 1000,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN permission.id IS '''ID''';

COMMENT ON COLUMN permission.name IS '''权限名称''';

COMMENT ON COLUMN permission.description IS '''权限描述''';

COMMENT ON COLUMN permission.biz_name IS '''业务名称''';

COMMENT ON COLUMN permission.biz_identity IS '''业务标识''';

COMMENT ON COLUMN permission.operation IS '''操作''';

COMMENT ON COLUMN permission.identity IS '''权限标识''';

COMMENT ON COLUMN permission.sort_weight IS '''权限排序权重''';

COMMENT ON COLUMN permission.created_at IS '''创建时间''';

COMMENT ON COLUMN permission.updated_at IS '''更新时间''';

COMMENT ON COLUMN permission.deleted_at IS '''删除时间''';

CREATE TABLE plan (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    code character varying(32),
    name character varying(64),
    sort_order bigint DEFAULT 0,
    status smallint DEFAULT 1,
    description character varying(512),
    max_users bigint DEFAULT 0,
    max_customers bigint DEFAULT 0,
    modules jsonb DEFAULT '[]'::jsonb,
    monthly_price bigint DEFAULT 0,
    monthly_renew_price bigint DEFAULT 0,
    quarterly_price bigint DEFAULT 0,
    quarterly_renew_price bigint DEFAULT 0,
    yearly_price bigint DEFAULT 0,
    yearly_renew_price bigint DEFAULT 0,
    multi_year_discounts jsonb DEFAULT '[]'::jsonb,
    is_default smallint DEFAULT 0,
    is_trial smallint DEFAULT 0,
    trial_days bigint DEFAULT 0,
    is_free smallint DEFAULT 0,
    free_days bigint DEFAULT 0
);

COMMENT ON COLUMN plan.id IS '''ID''';

COMMENT ON COLUMN plan.created_at IS '''创建时间''';

COMMENT ON COLUMN plan.updated_at IS '''更新时间''';

COMMENT ON COLUMN plan.deleted_at IS '''删除时间''';

COMMENT ON COLUMN plan.code IS '套餐编码';

COMMENT ON COLUMN plan.name IS '套餐名称';

COMMENT ON COLUMN plan.sort_order IS '排序';

COMMENT ON COLUMN plan.status IS '1-启用 2-停用';

COMMENT ON COLUMN plan.description IS '套餐描述';

COMMENT ON COLUMN plan.max_users IS '最大用户数(0=不限)';

COMMENT ON COLUMN plan.max_customers IS '最大客户数(0=不限)';

COMMENT ON COLUMN plan.modules IS '启用模块key列表';

COMMENT ON COLUMN plan.monthly_price IS '按月新购价格(分)';

COMMENT ON COLUMN plan.monthly_renew_price IS '按月续费价格(分,0=同新购)';

COMMENT ON COLUMN plan.quarterly_price IS '按季新购价格(分)';

COMMENT ON COLUMN plan.quarterly_renew_price IS '按季续费价格(分,0=同新购)';

COMMENT ON COLUMN plan.yearly_price IS '按年新购价格(分)';

COMMENT ON COLUMN plan.yearly_renew_price IS '按年续费价格(分,0=同新购)';

COMMENT ON COLUMN plan.multi_year_discounts IS '多年折扣配置';

COMMENT ON COLUMN plan.is_default IS '是否默认套餐(1=是)';

COMMENT ON COLUMN plan.is_trial IS '是否试用套餐(1=是)';

COMMENT ON COLUMN plan.trial_days IS '试用天数(仅试用套餐)';

COMMENT ON COLUMN plan.is_free IS '是否免费套餐(1=是)';

COMMENT ON COLUMN plan.free_days IS '免费天数(0=永久免费,仅免费套餐)';

CREATE TABLE platform_admin (
    auth_version bigint DEFAULT 1 NOT NULL,
    perms jsonb DEFAULT '[]'::jsonb NOT NULL,
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    username character varying(64),
    password character varying(256),
    name character varying(128),
    avatar character varying(512),
    mobile character varying(32),
    email character varying(128),
    role character varying(32) DEFAULT 'super_admin'::character varying,
    status smallint DEFAULT 1,
    last_login timestamp with time zone
);

COMMENT ON COLUMN platform_admin.id IS '''ID''';

COMMENT ON COLUMN platform_admin.created_at IS '''创建时间''';

COMMENT ON COLUMN platform_admin.updated_at IS '''更新时间''';

COMMENT ON COLUMN platform_admin.deleted_at IS '''删除时间''';

COMMENT ON COLUMN platform_admin.username IS '登录名(全局唯一)';

COMMENT ON COLUMN platform_admin.password IS '登录密码(哈希)';

COMMENT ON COLUMN platform_admin.name IS '显示名';

COMMENT ON COLUMN platform_admin.avatar IS '头像URL';

COMMENT ON COLUMN platform_admin.mobile IS '手机号';

COMMENT ON COLUMN platform_admin.email IS '邮箱';

COMMENT ON COLUMN platform_admin.role IS '平台角色 super_admin/operator/finance/support';

COMMENT ON COLUMN platform_admin.status IS '1-启用 2-停用';

COMMENT ON COLUMN platform_admin.last_login IS '最后登录时间';

CREATE TABLE platform_operation_log (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    admin_id bigint,
    admin_name character varying(128),
    admin_role character varying(32),
    action character varying(64),
    resource character varying(32),
    resource_id character varying(64),
    detail text,
    ip character varying(64)
);

COMMENT ON COLUMN platform_operation_log.id IS '''ID''';

COMMENT ON COLUMN platform_operation_log.created_at IS '''创建时间''';

COMMENT ON COLUMN platform_operation_log.updated_at IS '''更新时间''';

COMMENT ON COLUMN platform_operation_log.deleted_at IS '''删除时间''';

COMMENT ON COLUMN platform_operation_log.admin_id IS '操作人(PlatformAdmin.ID)';

COMMENT ON COLUMN platform_operation_log.admin_name IS '操作人姓名';

COMMENT ON COLUMN platform_operation_log.admin_role IS '操作人角色';

COMMENT ON COLUMN platform_operation_log.action IS '操作类型(如 tenant.create/plan.delete)';

COMMENT ON COLUMN platform_operation_log.resource IS '资源类型(tenant/plan/payment/order/admin)';

COMMENT ON COLUMN platform_operation_log.resource_id IS '资源ID';

COMMENT ON COLUMN platform_operation_log.detail IS '操作详情(JSON)';

COMMENT ON COLUMN platform_operation_log.ip IS '操作IP';

CREATE TABLE quick_reply (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name character varying(255),
    quick_reply_type smallint,
    searchable_text jsonb,
    send_count bigint,
    ext_staff_id character(64),
    staff_name character varying(128),
    scope character varying(64),
    group_id bigint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN quick_reply.id IS '''ID''';

COMMENT ON COLUMN quick_reply.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN quick_reply.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN quick_reply.name IS '话术名';

COMMENT ON COLUMN quick_reply.searchable_text IS ' 用于搜索的词语，多为标题';

COMMENT ON COLUMN quick_reply.send_count IS '已发送次数';

COMMENT ON COLUMN quick_reply.ext_staff_id IS '创建人企微ID';

COMMENT ON COLUMN quick_reply.staff_name IS '创建人名字';

COMMENT ON COLUMN quick_reply.group_id IS '分组ID';

COMMENT ON COLUMN quick_reply.created_at IS '''创建时间''';

COMMENT ON COLUMN quick_reply.updated_at IS '''更新时间''';

COMMENT ON COLUMN quick_reply.deleted_at IS '''删除时间''';

CREATE TABLE quick_reply_detail (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    quick_reply_id bigint,
    quick_reply_content jsonb,
    scope text,
    content_type smallint,
    send_count bigint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN quick_reply_detail.id IS '''ID''';

COMMENT ON COLUMN quick_reply_detail.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN quick_reply_detail.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN quick_reply_detail.content_type IS '单项类型';

COMMENT ON COLUMN quick_reply_detail.created_at IS '''创建时间''';

COMMENT ON COLUMN quick_reply_detail.updated_at IS '''更新时间''';

COMMENT ON COLUMN quick_reply_detail.deleted_at IS '''删除时间''';

CREATE TABLE quick_reply_group (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name character varying(255),
    parent_id bigint,
    departments jsonb,
    is_top_group smallint,
    "order" bigint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN quick_reply_group.id IS '''ID''';

COMMENT ON COLUMN quick_reply_group.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN quick_reply_group.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN quick_reply_group.name IS '分组名称';

COMMENT ON COLUMN quick_reply_group.parent_id IS '父级id';

COMMENT ON COLUMN quick_reply_group.departments IS '可见部门ids';

COMMENT ON COLUMN quick_reply_group.is_top_group IS '是否是顶级分组';

COMMENT ON COLUMN quick_reply_group.created_at IS '''创建时间''';

COMMENT ON COLUMN quick_reply_group.updated_at IS '''更新时间''';

COMMENT ON COLUMN quick_reply_group.deleted_at IS '''删除时间''';

CREATE TABLE remainder (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    content text,
    send_at timestamp with time zone,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN remainder.id IS '''ID''';

COMMENT ON COLUMN remainder.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN remainder.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN remainder.content IS '提醒内容';

COMMENT ON COLUMN remainder.send_at IS '提醒时间';

COMMENT ON COLUMN remainder.created_at IS '''创建时间''';

COMMENT ON COLUMN remainder.updated_at IS '''更新时间''';

COMMENT ON COLUMN remainder.deleted_at IS '''删除时间''';

CREATE TABLE remark_option (
    id bigint NOT NULL,
    remark_id bigint,
    name character(64),
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN remark_option.id IS '''ID''';

COMMENT ON COLUMN remark_option.created_at IS '''创建时间''';

COMMENT ON COLUMN remark_option.updated_at IS '''更新时间''';

COMMENT ON COLUMN remark_option.deleted_at IS '''删除时间''';

CREATE TABLE role (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name text,
    description text,
    type text DEFAULT 'Staff'::text,
    sort_weight bigint DEFAULT 1000,
    is_default bigint DEFAULT 2,
    permission_ids jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN role.id IS '''ID''';

COMMENT ON COLUMN role.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN role.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN role.name IS '''角色名称''';

COMMENT ON COLUMN role.description IS '''角色描述''';

COMMENT ON COLUMN role.type IS '''角色类型''';

COMMENT ON COLUMN role.sort_weight IS '''角色排序权重''';

COMMENT ON COLUMN role.is_default IS '''是否为默认角色，1：是；2：否''';

COMMENT ON COLUMN role.permission_ids IS '''角色绑定的权限标识数组''';

COMMENT ON COLUMN role.created_at IS '''创建时间''';

COMMENT ON COLUMN role.updated_at IS '''更新时间''';

COMMENT ON COLUMN role.deleted_at IS '''删除时间''';

CREATE TABLE staff (
    auth_version bigint DEFAULT 1 NOT NULL,
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_id character varying(64),
    role_id bigint,
    role_type text DEFAULT 'staff'::text,
    name character varying(255),
    address character varying(255),
    alias character varying(255),
    avatar_url character varying(128),
    email character varying(128),
    gender smallint,
    status smallint,
    mobile character varying(11),
    qr_code_url character varying(255),
    telephone character(11),
    enable smallint,
    signature character(128),
    external_position text,
    external_profile text,
    extattr text,
    customer_count bigint,
    dept_ids jsonb,
    welcome_msg_id bigint,
    is_authorized smallint,
    enable_msg_arch smallint DEFAULT 2,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint NOT NULL
);

COMMENT ON COLUMN staff.id IS '''ID''';

COMMENT ON COLUMN staff.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN staff.ext_id IS '外部员工ID';

COMMENT ON COLUMN staff.role_id IS '角色ID';

COMMENT ON COLUMN staff.role_type IS '''角色类型''';

COMMENT ON COLUMN staff.name IS '员工名';

COMMENT ON COLUMN staff.address IS '地址';

COMMENT ON COLUMN staff.alias IS '别名';

COMMENT ON COLUMN staff.avatar_url IS '头像地址';

COMMENT ON COLUMN staff.gender IS '0表示未定义，1表示男性，2表示女性';

COMMENT ON COLUMN staff.status IS '激活状态: 1=已激活，2=已禁用，4=未激活，5=退出企业。已激活代表已激活企业微信或已关注微工作台（原企业号）。未激活代表既未激活企业微信又未关注微工作台（原企业号）。';

COMMENT ON COLUMN staff.mobile IS '手机号';

COMMENT ON COLUMN staff.qr_code_url IS '二维码';

COMMENT ON COLUMN staff.telephone IS '电话';

COMMENT ON COLUMN staff.signature IS '微信返回的内容签名';

COMMENT ON COLUMN staff.created_at IS '''创建时间''';

COMMENT ON COLUMN staff.updated_at IS '''更新时间''';

COMMENT ON COLUMN staff.deleted_at IS '''删除时间''';

COMMENT ON COLUMN staff.tenant_id IS '租户ID（多租户隔离）';

CREATE TABLE staff_department (
    ext_corp_id character(18),
    ext_staff_id character varying(64),
    ext_department_id bigint,
    staff_id bigint NOT NULL,
    department_id bigint NOT NULL,
    is_leader smallint,
    "order" bigint
);

COMMENT ON COLUMN staff_department.is_leader IS '是否是所在部门的领导';

COMMENT ON COLUMN staff_department."order" IS '所在部门的排序';

CREATE TABLE tag (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_id character(64),
    ext_group_id character(64),
    name character(255),
    group_name character(255),
    create_time bigint,
    "order" bigint,
    type smallint,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN tag.id IS '''ID''';

COMMENT ON COLUMN tag.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN tag.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN tag.ext_id IS '外部标签ID';

COMMENT ON COLUMN tag.ext_group_id IS '外部标签组ID';

COMMENT ON COLUMN tag.name IS '标签名称';

COMMENT ON COLUMN tag.group_name IS '标签组名称';

COMMENT ON COLUMN tag.create_time IS '创建时间';

COMMENT ON COLUMN tag."order" IS '标签排序值，值大的在前';

COMMENT ON COLUMN tag.type IS '所打标签类型, 1-企业设置, 2-用户自定义';

COMMENT ON COLUMN tag.created_at IS '''创建时间''';

COMMENT ON COLUMN tag.updated_at IS '''更新时间''';

COMMENT ON COLUMN tag.deleted_at IS '''删除时间''';

CREATE TABLE tag_group (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    ext_id character(64),
    name text,
    create_time bigint,
    "order" bigint,
    department_list jsonb,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN tag_group.id IS '''ID''';

COMMENT ON COLUMN tag_group.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN tag_group.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN tag_group.ext_id IS '外部标签分组ID';

COMMENT ON COLUMN tag_group.name IS '组名字';

COMMENT ON COLUMN tag_group."order" IS 'order值大的排序靠前';

COMMENT ON COLUMN tag_group.department_list IS '该标签组可用部门列表,默认0全部可用';

COMMENT ON COLUMN tag_group.created_at IS '''创建时间''';

COMMENT ON COLUMN tag_group.updated_at IS '''更新时间''';

COMMENT ON COLUMN tag_group.deleted_at IS '''删除时间''';

CREATE TABLE tenant (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    name character varying(128),
    code character varying(64),
    status smallint DEFAULT 1,
    remark character varying(512),
    plan character varying(32) DEFAULT 'free'::character varying,
    expire_at timestamp with time zone,
    contact_name character varying(64),
    contact_phone character varying(32),
    contact_email character varying(128),
    industry character varying(64),
    logo character varying(255),
    max_users bigint DEFAULT 0,
    max_customers bigint DEFAULT 0
);

COMMENT ON COLUMN tenant.id IS '''ID''';

COMMENT ON COLUMN tenant.created_at IS '''创建时间''';

COMMENT ON COLUMN tenant.updated_at IS '''更新时间''';

COMMENT ON COLUMN tenant.deleted_at IS '''删除时间''';

COMMENT ON COLUMN tenant.name IS '企业/组织名称';

COMMENT ON COLUMN tenant.code IS '租户编码';

COMMENT ON COLUMN tenant.status IS '1-启用 2-停用';

COMMENT ON COLUMN tenant.remark IS '备注';

COMMENT ON COLUMN tenant.plan IS '套餐 free/standard/pro/enterprise';

COMMENT ON COLUMN tenant.expire_at IS '套餐到期时间(NULL=永久)';

COMMENT ON COLUMN tenant.contact_name IS '联系人姓名';

COMMENT ON COLUMN tenant.contact_phone IS '联系人手机';

COMMENT ON COLUMN tenant.contact_email IS '联系人邮箱';

COMMENT ON COLUMN tenant.industry IS '所属行业';

COMMENT ON COLUMN tenant.logo IS '企业Logo URL';

COMMENT ON COLUMN tenant.max_users IS '最大用户数(0=不限)';

COMMENT ON COLUMN tenant.max_customers IS '最大客户数(0=不限)';

CREATE TABLE tenant_order (
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id character varying(32),
    order_no character varying(64),
    type character varying(16),
    plan_id character varying(32),
    plan_code character varying(32),
    plan_name character varying(64),
    billing_period character varying(16),
    years bigint DEFAULT 1,
    gift_years bigint DEFAULT 0,
    original_amount bigint DEFAULT 0,
    discount_amount bigint DEFAULT 0,
    amount bigint DEFAULT 0,
    payment_method character varying(32),
    pay_status smallint DEFAULT 1,
    qr_code_content character varying(512),
    transaction_id character varying(128),
    paid_at timestamp with time zone,
    expire_at timestamp with time zone,
    remark character varying(512)
);

COMMENT ON COLUMN tenant_order.id IS '''ID''';

COMMENT ON COLUMN tenant_order.created_at IS '''创建时间''';

COMMENT ON COLUMN tenant_order.updated_at IS '''更新时间''';

COMMENT ON COLUMN tenant_order.deleted_at IS '''删除时间''';

COMMENT ON COLUMN tenant_order.tenant_id IS '租户ID';

COMMENT ON COLUMN tenant_order.order_no IS '订单号';

COMMENT ON COLUMN tenant_order.type IS '订单类型';

COMMENT ON COLUMN tenant_order.plan_id IS '套餐ID';

COMMENT ON COLUMN tenant_order.plan_code IS '套餐编码快照';

COMMENT ON COLUMN tenant_order.plan_name IS '套餐名称快照';

COMMENT ON COLUMN tenant_order.billing_period IS '计费周期';

COMMENT ON COLUMN tenant_order.years IS '购买年数';

COMMENT ON COLUMN tenant_order.gift_years IS '赠送年数';

COMMENT ON COLUMN tenant_order.original_amount IS '原始金额(分)';

COMMENT ON COLUMN tenant_order.discount_amount IS '折扣金额(分)';

COMMENT ON COLUMN tenant_order.amount IS '实付金额(分)';

COMMENT ON COLUMN tenant_order.payment_method IS '支付方式';

COMMENT ON COLUMN tenant_order.pay_status IS '支付状态';

COMMENT ON COLUMN tenant_order.qr_code_content IS '二维码内容';

COMMENT ON COLUMN tenant_order.transaction_id IS '第三方支付流水号';

COMMENT ON COLUMN tenant_order.paid_at IS '支付时间';

COMMENT ON COLUMN tenant_order.expire_at IS '订单过期时间';

COMMENT ON COLUMN tenant_order.remark IS '备注';

CREATE TABLE "user" (
    auth_version bigint DEFAULT 1 NOT NULL,
    id bigint NOT NULL,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    tenant_id bigint,
    username character varying(64),
    password character varying(256),
    name character varying(128),
    mobile character varying(32),
    email character varying(128),
    role_id bigint,
    "position" character varying(64),
    department_id bigint,
    avatar character varying(255),
    last_login_at timestamp with time zone,
    status smallint DEFAULT 1
);

COMMENT ON COLUMN "user".id IS '''ID''';

COMMENT ON COLUMN "user".created_at IS '''创建时间''';

COMMENT ON COLUMN "user".updated_at IS '''更新时间''';

COMMENT ON COLUMN "user".deleted_at IS '''删除时间''';

COMMENT ON COLUMN "user".tenant_id IS '归属租户ID';

COMMENT ON COLUMN "user".username IS '登录名(租户内唯一)';

COMMENT ON COLUMN "user".password IS '登录密码(哈希)';

COMMENT ON COLUMN "user".name IS '显示名';

COMMENT ON COLUMN "user".mobile IS '手机号';

COMMENT ON COLUMN "user".email IS '邮箱';

COMMENT ON COLUMN "user".role_id IS '角色ID';

COMMENT ON COLUMN "user"."position" IS '职位';

COMMENT ON COLUMN "user".department_id IS '部门ID';

COMMENT ON COLUMN "user".avatar IS '头像';

COMMENT ON COLUMN "user".last_login_at IS '最后登录时间';

COMMENT ON COLUMN "user".status IS '1-启用 2-停用';

CREATE TABLE wecom_archive_cursor (
    corp_id character varying(64) NOT NULL,
    tenant_id bigint NOT NULL,
    seq bigint DEFAULT 0 NOT NULL
);

CREATE TABLE wecom_auth_state (
    state_hash character varying(64) NOT NULL,
    tenant_id bigint,
    user_id bigint,
    suite_id text,
    expires_at timestamp with time zone,
    auth_code text,
    corp_id text,
    completed_at timestamp with time zone,
    attempts bigint,
    last_error text
);

CREATE TABLE wecom_event_receipt (
    receipt_key character varying(64) NOT NULL,
    tenant_id bigint,
    created_at timestamp with time zone
);

CREATE TABLE wecom_suite_ticket (
    suite_id character varying(64) NOT NULL,
    ticket text,
    "timestamp" bigint
);

CREATE TABLE welcome_msg (
    id bigint NOT NULL,
    ext_corp_id character(18),
    ext_creator_id character(64),
    name character varying(128),
    welcome_msg jsonb,
    main_welcome_msg_id bigint,
    enable_time_period_msg bigint,
    effective_at jsonb,
    start_time time(3) without time zone,
    end_time time(3) without time zone,
    created_at timestamp with time zone,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone
);

COMMENT ON COLUMN welcome_msg.id IS '''ID''';

COMMENT ON COLUMN welcome_msg.ext_corp_id IS '外部企业ID';

COMMENT ON COLUMN welcome_msg.ext_creator_id IS '创建者外部员工ID';

COMMENT ON COLUMN welcome_msg.name IS '标题';

COMMENT ON COLUMN welcome_msg.main_welcome_msg_id IS '主欢迎语id';

COMMENT ON COLUMN welcome_msg.start_time IS '分时段欢迎语-开始时间';

COMMENT ON COLUMN welcome_msg.end_time IS '分时段欢迎语-结束时间';

COMMENT ON COLUMN welcome_msg.created_at IS '''创建时间''';

COMMENT ON COLUMN welcome_msg.updated_at IS '''更新时间''';

COMMENT ON COLUMN welcome_msg.deleted_at IS '''删除时间''';

ALTER TABLE ONLY channel_link
    ADD CONSTRAINT channel_link_pkey PRIMARY KEY (id);

ALTER TABLE ONLY chat_msg_content
    ADD CONSTRAINT chat_msg_content_pkey PRIMARY KEY (id);

ALTER TABLE ONLY chat_msg
    ADD CONSTRAINT chat_msg_pkey PRIMARY KEY (id);

ALTER TABLE ONLY contact_way_backup_staff
    ADD CONSTRAINT contact_way_backup_staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY contact_way_group
    ADD CONSTRAINT contact_way_group_pkey PRIMARY KEY (id);

ALTER TABLE ONLY contact_way
    ADD CONSTRAINT contact_way_pkey PRIMARY KEY (id);

ALTER TABLE ONLY contact_way_schedule
    ADD CONSTRAINT contact_way_schedule_pkey PRIMARY KEY (id);

ALTER TABLE ONLY contact_way_schedule_staff
    ADD CONSTRAINT contact_way_schedule_staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY contact_way_staff
    ADD CONSTRAINT contact_way_staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY corp_setting
    ADD CONSTRAINT corp_setting_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_account
    ADD CONSTRAINT crm_account_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_activity
    ADD CONSTRAINT crm_activity_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_activity_record
    ADD CONSTRAINT crm_activity_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_aftersales_comment
    ADD CONSTRAINT crm_aftersales_comment_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_aftersales
    ADD CONSTRAINT crm_aftersales_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_aftersales_type
    ADD CONSTRAINT crm_aftersales_type_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_ai_analysis
    ADD CONSTRAINT crm_ai_analysis_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_allocation_log
    ADD CONSTRAINT crm_allocation_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_approval_flow
    ADD CONSTRAINT crm_approval_flow_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_approval_instance
    ADD CONSTRAINT crm_approval_instance_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_approval_record
    ADD CONSTRAINT crm_approval_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_attendance
    ADD CONSTRAINT crm_attendance_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_auto_allocation
    ADD CONSTRAINT crm_auto_allocation_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_auto_tag_rule
    ADD CONSTRAINT crm_auto_tag_rule_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_bargain
    ADD CONSTRAINT crm_bargain_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_bargain_record
    ADD CONSTRAINT crm_bargain_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_batch_op
    ADD CONSTRAINT crm_batch_op_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_call_list
    ADD CONSTRAINT crm_call_list_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_call_record
    ADD CONSTRAINT crm_call_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_care_template
    ADD CONSTRAINT crm_care_template_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_channel_config
    ADD CONSTRAINT crm_channel_config_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_channel_interaction
    ADD CONSTRAINT crm_channel_interaction_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_channel_tag
    ADD CONSTRAINT crm_channel_tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_channel_task_log
    ADD CONSTRAINT crm_channel_task_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_channel_task
    ADD CONSTRAINT crm_channel_task_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_consume
    ADD CONSTRAINT crm_consume_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_contact
    ADD CONSTRAINT crm_contact_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_coupon
    ADD CONSTRAINT crm_coupon_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_coupon_record
    ADD CONSTRAINT crm_coupon_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_customer_loss
    ADD CONSTRAINT crm_customer_loss_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_customer
    ADD CONSTRAINT crm_customer_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_customer_segment
    ADD CONSTRAINT crm_customer_segment_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_customer_setting
    ADD CONSTRAINT crm_customer_setting_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_customer_tag
    ADD CONSTRAINT crm_customer_tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_deal_target
    ADD CONSTRAINT crm_deal_target_pkey PRIMARY KEY (tenant_id, user_id, month);

ALTER TABLE ONLY crm_field_def
    ADD CONSTRAINT crm_field_def_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_field_value
    ADD CONSTRAINT crm_field_value_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_finance_record
    ADD CONSTRAINT crm_finance_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_fission_invite
    ADD CONSTRAINT crm_fission_invite_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_fission
    ADD CONSTRAINT crm_fission_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_followup_comment
    ADD CONSTRAINT crm_followup_comment_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_followup
    ADD CONSTRAINT crm_followup_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_full_reduction
    ADD CONSTRAINT crm_full_reduction_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_fund_transfer
    ADD CONSTRAINT crm_fund_transfer_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_group_buy
    ADD CONSTRAINT crm_group_buy_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_group_buy_record
    ADD CONSTRAINT crm_group_buy_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_group_sop
    ADD CONSTRAINT crm_group_sop_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_group_sop_task
    ADD CONSTRAINT crm_group_sop_task_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_income_category
    ADD CONSTRAINT crm_income_category_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_industry_dict
    ADD CONSTRAINT crm_industry_dict_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_inheritance
    ADD CONSTRAINT crm_inheritance_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_invoice
    ADD CONSTRAINT crm_invoice_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_knowledge
    ADD CONSTRAINT crm_knowledge_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_knowledge_type
    ADD CONSTRAINT crm_knowledge_type_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_landing_page
    ADD CONSTRAINT crm_landing_page_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_lead
    ADD CONSTRAINT crm_lead_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_lead_pool
    ADD CONSTRAINT crm_lead_pool_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_lead_source
    ADD CONSTRAINT crm_lead_source_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_leave
    ADD CONSTRAINT crm_leave_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_lottery
    ADD CONSTRAINT crm_lottery_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_lottery_record
    ADD CONSTRAINT crm_lottery_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_notice
    ADD CONSTRAINT crm_notice_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_opportunity
    ADD CONSTRAINT crm_opportunity_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_order_attachment
    ADD CONSTRAINT crm_order_attachment_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_order
    ADD CONSTRAINT crm_order_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_order_product
    ADD CONSTRAINT crm_order_product_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_order_progress
    ADD CONSTRAINT crm_order_progress_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_other_expense
    ADD CONSTRAINT crm_other_expense_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_other_income
    ADD CONSTRAINT crm_other_income_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_pipeline_stage
    ADD CONSTRAINT crm_pipeline_stage_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_pool_log
    ADD CONSTRAINT crm_pool_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_pool_member
    ADD CONSTRAINT crm_pool_member_pkey PRIMARY KEY (tenant_id, user_id);

ALTER TABLE ONLY crm_pool_rule
    ADD CONSTRAINT crm_pool_rule_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_product_category
    ADD CONSTRAINT crm_product_category_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_product
    ADD CONSTRAINT crm_product_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_project_event
    ADD CONSTRAINT crm_project_event_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_project_file
    ADD CONSTRAINT crm_project_file_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_project
    ADD CONSTRAINT crm_project_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_project_task
    ADD CONSTRAINT crm_project_task_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_purchase_order
    ADD CONSTRAINT crm_purchase_order_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_quick_followup
    ADD CONSTRAINT crm_quick_followup_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_quick_remark
    ADD CONSTRAINT crm_quick_remark_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_quota
    ADD CONSTRAINT crm_quota_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_quote
    ADD CONSTRAINT crm_quote_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_reason_dict
    ADD CONSTRAINT crm_reason_dict_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_receivables
    ADD CONSTRAINT crm_receivables_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_receivables_plan
    ADD CONSTRAINT crm_receivables_plan_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_recycle
    ADD CONSTRAINT crm_recycle_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_red_packet
    ADD CONSTRAINT crm_red_packet_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_red_packet_record
    ADD CONSTRAINT crm_red_packet_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_reply_timeout
    ADD CONSTRAINT crm_reply_timeout_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_role
    ADD CONSTRAINT crm_role_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sales_rule
    ADD CONSTRAINT crm_sales_rule_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sales_script
    ADD CONSTRAINT crm_sales_script_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_scene
    ADD CONSTRAINT crm_scene_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_seas_type
    ADD CONSTRAINT crm_seas_type_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_seckill
    ADD CONSTRAINT crm_seckill_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_seckill_record
    ADD CONSTRAINT crm_seckill_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sensitive_alert
    ADD CONSTRAINT crm_sensitive_alert_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sensitive_word
    ADD CONSTRAINT crm_sensitive_word_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sign_in
    ADD CONSTRAINT crm_sign_in_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sign_in_record
    ADD CONSTRAINT crm_sign_in_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_signin
    ADD CONSTRAINT crm_signin_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_smart_card
    ADD CONSTRAINT crm_smart_card_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_smart_card_view
    ADD CONSTRAINT crm_smart_card_view_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sop_rule
    ADD CONSTRAINT crm_sop_rule_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_sop_task
    ADD CONSTRAINT crm_sop_task_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_stock_check
    ADD CONSTRAINT crm_stock_check_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_stock_in
    ADD CONSTRAINT crm_stock_in_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_stock_out
    ADD CONSTRAINT crm_stock_out_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_stock_record
    ADD CONSTRAINT crm_stock_record_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_stock_transfer
    ADD CONSTRAINT crm_stock_transfer_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_supplier
    ADD CONSTRAINT crm_supplier_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_todo
    ADD CONSTRAINT crm_todo_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_transfer_log
    ADD CONSTRAINT crm_transfer_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_visit_comment
    ADD CONSTRAINT crm_visit_comment_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_visit_photo
    ADD CONSTRAINT crm_visit_photo_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_visit_receipt
    ADD CONSTRAINT crm_visit_receipt_pkey PRIMARY KEY (tenant_id, user_id, request_id);

ALTER TABLE ONLY crm_warehouse
    ADD CONSTRAINT crm_warehouse_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_wecom_event_log
    ADD CONSTRAINT crm_wecom_event_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_work_report_comment
    ADD CONSTRAINT crm_work_report_comment_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_work_report
    ADD CONSTRAINT crm_work_report_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_workorder_log
    ADD CONSTRAINT crm_workorder_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_workorder
    ADD CONSTRAINT crm_workorder_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_workorder_pool
    ADD CONSTRAINT crm_workorder_pool_pkey PRIMARY KEY (id);

ALTER TABLE ONLY crm_workorder_type
    ADD CONSTRAINT crm_workorder_type_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_event
    ADD CONSTRAINT customer_event_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_info_display_rule
    ADD CONSTRAINT customer_info_display_rule_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_info
    ADD CONSTRAINT customer_info_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer
    ADD CONSTRAINT customer_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_remark
    ADD CONSTRAINT customer_remark_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_staff
    ADD CONSTRAINT customer_staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_staff_relation_history
    ADD CONSTRAINT customer_staff_relation_history_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_staff_tag
    ADD CONSTRAINT customer_staff_tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY customer_statistic
    ADD CONSTRAINT customer_statistic_pkey PRIMARY KEY (id);

ALTER TABLE ONLY data_export
    ADD CONSTRAINT data_export_pkey PRIMARY KEY (id);

ALTER TABLE ONLY department
    ADD CONSTRAINT department_pkey PRIMARY KEY (id);

ALTER TABLE ONLY event_notify
    ADD CONSTRAINT event_notify_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_auto_join_code
    ADD CONSTRAINT group_chat_auto_join_code_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_auto_join_code_staff
    ADD CONSTRAINT group_chat_auto_join_code_staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_group
    ADD CONSTRAINT group_chat_group_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_mass_msg
    ADD CONSTRAINT group_chat_mass_msg_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_member
    ADD CONSTRAINT group_chat_member_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat
    ADD CONSTRAINT group_chat_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_tag_group
    ADD CONSTRAINT group_chat_tag_group_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_tag
    ADD CONSTRAINT group_chat_tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY group_chat_tags
    ADD CONSTRAINT group_chat_tags_pkey PRIMARY KEY (group_chat_id, group_chat_tag_id);

ALTER TABLE ONLY group_chat_welcome_msg
    ADD CONSTRAINT group_chat_welcome_msg_pkey PRIMARY KEY (id);

ALTER TABLE ONLY internal_tag
    ADD CONSTRAINT internal_tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY mass_msg
    ADD CONSTRAINT mass_msg_pkey PRIMARY KEY (id);

ALTER TABLE ONLY mass_msg_staff
    ADD CONSTRAINT mass_msg_staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY material_lib_tag
    ADD CONSTRAINT material_lib_tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY material
    ADD CONSTRAINT material_pkey PRIMARY KEY (id);

ALTER TABLE ONLY payment_config
    ADD CONSTRAINT payment_config_pkey PRIMARY KEY (id);

ALTER TABLE ONLY permission
    ADD CONSTRAINT permission_pkey PRIMARY KEY (id);

ALTER TABLE ONLY plan
    ADD CONSTRAINT plan_pkey PRIMARY KEY (id);

ALTER TABLE ONLY platform_admin
    ADD CONSTRAINT platform_admin_pkey PRIMARY KEY (id);

ALTER TABLE ONLY platform_operation_log
    ADD CONSTRAINT platform_operation_log_pkey PRIMARY KEY (id);

ALTER TABLE ONLY quick_reply_detail
    ADD CONSTRAINT quick_reply_detail_pkey PRIMARY KEY (id);

ALTER TABLE ONLY quick_reply_group
    ADD CONSTRAINT quick_reply_group_pkey PRIMARY KEY (id);

ALTER TABLE ONLY quick_reply
    ADD CONSTRAINT quick_reply_pkey PRIMARY KEY (id);

ALTER TABLE ONLY remainder
    ADD CONSTRAINT remainder_pkey PRIMARY KEY (id);

ALTER TABLE ONLY remark_option
    ADD CONSTRAINT remark_option_pkey PRIMARY KEY (id);

ALTER TABLE ONLY role
    ADD CONSTRAINT role_pkey PRIMARY KEY (id);

ALTER TABLE ONLY staff_department
    ADD CONSTRAINT staff_department_pkey PRIMARY KEY (staff_id, department_id);

ALTER TABLE ONLY staff
    ADD CONSTRAINT staff_pkey PRIMARY KEY (id);

ALTER TABLE ONLY tag_group
    ADD CONSTRAINT tag_group_pkey PRIMARY KEY (id);

ALTER TABLE ONLY tag
    ADD CONSTRAINT tag_pkey PRIMARY KEY (id);

ALTER TABLE ONLY tenant_order
    ADD CONSTRAINT tenant_order_pkey PRIMARY KEY (id);

ALTER TABLE ONLY tenant
    ADD CONSTRAINT tenant_pkey PRIMARY KEY (id);

ALTER TABLE ONLY permission
    ADD CONSTRAINT uni_permission_identity UNIQUE (identity);

ALTER TABLE ONLY "user"
    ADD CONSTRAINT user_pkey PRIMARY KEY (id);

ALTER TABLE ONLY wecom_archive_cursor
    ADD CONSTRAINT wecom_archive_cursor_pkey PRIMARY KEY (corp_id);

ALTER TABLE ONLY wecom_auth_state
    ADD CONSTRAINT wecom_auth_state_pkey PRIMARY KEY (state_hash);

ALTER TABLE ONLY wecom_event_receipt
    ADD CONSTRAINT wecom_event_receipt_pkey PRIMARY KEY (receipt_key);

ALTER TABLE ONLY wecom_suite_ticket
    ADD CONSTRAINT wecom_suite_ticket_pkey PRIMARY KEY (suite_id);

ALTER TABLE ONLY welcome_msg
    ADD CONSTRAINT welcome_msg_pkey PRIMARY KEY (id);

CREATE INDEX "ContactWayScheduleIndex" ON contact_way_schedule_staff USING btree (contact_way_schedule_id, ext_staff_id);

CREATE INDEX "GroupChatAutoJoinCodeIndex" ON group_chat_auto_join_code_staff USING btree (group_chat_auto_join_code_id, staff_id);

CREATE INDEX "contactWayIndex" ON contact_way_backup_staff USING btree (contact_way_id, ext_staff_id);

CREATE UNIQUE INDEX ext_corp_id ON corp_setting USING btree (ext_corp_id);

CREATE UNIQUE INDEX ext_tag_id_cs_id ON customer_staff_tag USING btree (customer_staff_id, ext_tag_id);

CREATE UNIQUE INDEX idx_activity_customer ON crm_activity_record USING btree (tenant_id, activity_id, customer_id);

CREATE INDEX idx_bargain_status_expire ON crm_bargain_record USING btree (status, expire_at);

CREATE UNIQUE INDEX idx_channel_ext ON channel_link USING btree (channel, ext_corp_id, ext_id);

CREATE INDEX idx_channel_link_channel ON channel_link USING btree (channel);

CREATE INDEX idx_channel_link_entity_id ON channel_link USING btree (entity_id);

CREATE INDEX idx_channel_link_entity_type ON channel_link USING btree (entity_type);

CREATE INDEX idx_channel_link_ext_corp_id ON channel_link USING btree (ext_corp_id);

CREATE INDEX idx_channel_link_ext_id ON channel_link USING btree (ext_id);

CREATE INDEX idx_channel_link_tenant_id ON channel_link USING btree (tenant_id);

CREATE INDEX idx_channel_task_status_created ON crm_channel_task USING btree (status, created_at);

CREATE INDEX idx_chat_msg_content_ext_corp_id ON chat_msg_content USING btree (ext_corp_id);

CREATE INDEX idx_chat_msg_content_ext_creator_id ON chat_msg_content USING btree (ext_creator_id);

CREATE INDEX idx_chat_msg_content_text_zh ON chat_msg USING gin (to_tsvector('chinese'::regconfig, content_text));

CREATE UNIQUE INDEX idx_chat_msg_corp_message ON chat_msg USING btree (ext_corp_id, msg_id);

CREATE INDEX idx_chat_msg_corp_session_time ON chat_msg USING btree (ext_corp_id, session_id, msg_time DESC, id DESC);

CREATE INDEX idx_chat_msg_ext_corp_id ON chat_msg USING btree (ext_corp_id);

CREATE INDEX idx_chat_msg_ext_creator_id ON chat_msg USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_add_customer_count ON contact_way USING btree (add_customer_count);

CREATE INDEX idx_contact_way_auto_reply_type ON contact_way USING btree (auto_reply_type);

CREATE INDEX idx_contact_way_backup_staff_ext_corp_id ON contact_way_backup_staff USING btree (ext_corp_id);

CREATE INDEX idx_contact_way_backup_staff_ext_creator_id ON contact_way_backup_staff USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_backup_staff_online ON contact_way_backup_staff USING btree (online);

CREATE INDEX idx_contact_way_config_id ON contact_way USING btree (config_id);

CREATE INDEX idx_contact_way_ext_corp_id ON contact_way USING btree (ext_corp_id);

CREATE INDEX idx_contact_way_ext_creator_id ON contact_way USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_group_ext_corp_id ON contact_way_group USING btree (ext_corp_id);

CREATE INDEX idx_contact_way_group_ext_creator_id ON contact_way_group USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_group_id ON contact_way USING btree (group_id);

CREATE INDEX idx_contact_way_group_name ON contact_way_group USING btree (name);

CREATE INDEX idx_contact_way_group_sort_weight ON contact_way_group USING btree (sort_weight);

CREATE INDEX idx_contact_way_name ON contact_way USING btree (name);

CREATE INDEX idx_contact_way_schedule_contact_way_id ON contact_way_schedule USING btree (contact_way_id);

CREATE INDEX idx_contact_way_schedule_ext_corp_id ON contact_way_schedule USING btree (ext_corp_id);

CREATE INDEX idx_contact_way_schedule_ext_creator_id ON contact_way_schedule USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_schedule_staff_contact_way_id ON contact_way_schedule_staff USING btree (contact_way_id);

CREATE INDEX idx_contact_way_schedule_staff_ext_corp_id ON contact_way_schedule_staff USING btree (ext_corp_id);

CREATE INDEX idx_contact_way_schedule_staff_ext_creator_id ON contact_way_schedule_staff USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_schedule_staff_online ON contact_way_schedule_staff USING btree (online);

CREATE INDEX idx_contact_way_staff_ext_corp_id ON contact_way_staff USING btree (ext_corp_id);

CREATE INDEX idx_contact_way_staff_ext_creator_id ON contact_way_staff USING btree (ext_creator_id);

CREATE INDEX idx_contact_way_staff_online ON contact_way_staff USING btree (online);

CREATE INDEX idx_contact_way_tenant_id ON contact_way USING btree (tenant_id);

CREATE UNIQUE INDEX idx_corp ON crm_channel_config USING btree (corp_id);

CREATE UNIQUE INDEX idx_corp_id_name ON customer_remark USING btree (name);

CREATE INDEX idx_corp_setting_ext_creator_id ON corp_setting USING btree (ext_creator_id);

CREATE INDEX idx_crm_account_tenant_id ON crm_account USING btree (tenant_id);

CREATE INDEX idx_crm_activity_activity_type ON crm_activity USING btree (activity_type);

CREATE INDEX idx_crm_activity_owner_user_id ON crm_activity USING btree (owner_user_id);

CREATE INDEX idx_crm_activity_record_activity_id ON crm_activity_record USING btree (activity_id);

CREATE INDEX idx_crm_activity_record_channel ON crm_activity_record USING btree (channel);

CREATE INDEX idx_crm_activity_record_customer_id ON crm_activity_record USING btree (customer_id);

CREATE INDEX idx_crm_activity_record_record_type ON crm_activity_record USING btree (record_type);

CREATE INDEX idx_crm_activity_record_tenant_id ON crm_activity_record USING btree (tenant_id);

CREATE INDEX idx_crm_activity_status ON crm_activity USING btree (status);

CREATE INDEX idx_crm_activity_tenant_id ON crm_activity USING btree (tenant_id);

CREATE INDEX idx_crm_aftersales_comment_aftersales_id ON crm_aftersales_comment USING btree (aftersales_id);

CREATE INDEX idx_crm_aftersales_comment_tenant_id ON crm_aftersales_comment USING btree (tenant_id);

CREATE INDEX idx_crm_aftersales_customer_id ON crm_aftersales USING btree (customer_id);

CREATE INDEX idx_crm_aftersales_no ON crm_aftersales USING btree (no);

CREATE INDEX idx_crm_aftersales_order_id ON crm_aftersales USING btree (order_id);

CREATE INDEX idx_crm_aftersales_status ON crm_aftersales USING btree (status);

CREATE INDEX idx_crm_aftersales_tenant_id ON crm_aftersales USING btree (tenant_id);

CREATE INDEX idx_crm_aftersales_type_tenant_id ON crm_aftersales_type USING btree (tenant_id);

CREATE INDEX idx_crm_ai_analysis_call_record_id ON crm_ai_analysis USING btree (call_record_id);

CREATE INDEX idx_crm_ai_analysis_customer_id ON crm_ai_analysis USING btree (customer_id);

CREATE INDEX idx_crm_ai_analysis_staff_id ON crm_ai_analysis USING btree (staff_id);

CREATE INDEX idx_crm_ai_analysis_tenant_id ON crm_ai_analysis USING btree (tenant_id);

CREATE INDEX idx_crm_ai_analysis_type ON crm_ai_analysis USING btree (type);

CREATE INDEX idx_crm_approval_flow_biz_type ON crm_approval_flow USING btree (biz_type);

CREATE INDEX idx_crm_approval_flow_tenant_id ON crm_approval_flow USING btree (tenant_id);

CREATE INDEX idx_crm_approval_instance_biz_id ON crm_approval_instance USING btree (biz_id);

CREATE INDEX idx_crm_approval_instance_biz_type ON crm_approval_instance USING btree (biz_type);

CREATE INDEX idx_crm_approval_instance_flow_id ON crm_approval_instance USING btree (flow_id);

CREATE INDEX idx_crm_approval_instance_status ON crm_approval_instance USING btree (status);

CREATE INDEX idx_crm_approval_instance_tenant_id ON crm_approval_instance USING btree (tenant_id);

CREATE INDEX idx_crm_approval_record_instance_id ON crm_approval_record USING btree (instance_id);

CREATE INDEX idx_crm_approval_record_tenant_id ON crm_approval_record USING btree (tenant_id);

CREATE UNIQUE INDEX idx_crm_attachment_storage_key ON crm_order_attachment USING btree (storage_key) WHERE ((storage_key)::text <> ''::text);

CREATE INDEX idx_crm_attendance_tenant_id ON crm_attendance USING btree (tenant_id);

CREATE INDEX idx_crm_attendance_user_id ON crm_attendance USING btree (user_id);

CREATE INDEX idx_crm_auto_allocation_tenant_id ON crm_auto_allocation USING btree (tenant_id);

CREATE INDEX idx_crm_auto_tag_rule_status ON crm_auto_tag_rule USING btree (status);

CREATE INDEX idx_crm_auto_tag_rule_tenant_id ON crm_auto_tag_rule USING btree (tenant_id);

CREATE INDEX idx_crm_bargain_activity_id ON crm_bargain USING btree (activity_id);

CREATE INDEX idx_crm_bargain_record_bargain_id ON crm_bargain_record USING btree (bargain_id);

CREATE INDEX idx_crm_bargain_record_customer_id ON crm_bargain_record USING btree (customer_id);

CREATE INDEX idx_crm_bargain_record_tenant_id ON crm_bargain_record USING btree (tenant_id);

CREATE INDEX idx_crm_bargain_status ON crm_bargain USING btree (status);

CREATE INDEX idx_crm_bargain_tenant_id ON crm_bargain USING btree (tenant_id);

CREATE INDEX idx_crm_batch_op_op_type ON crm_batch_op USING btree (op_type);

CREATE INDEX idx_crm_batch_op_tenant_id ON crm_batch_op USING btree (tenant_id);

CREATE INDEX idx_crm_call_list_phone ON crm_call_list USING btree (phone);

CREATE INDEX idx_crm_call_list_status ON crm_call_list USING btree (status);

CREATE INDEX idx_crm_call_list_tenant_id ON crm_call_list USING btree (tenant_id);

CREATE INDEX idx_crm_call_list_user_id ON crm_call_list USING btree (user_id);

CREATE INDEX idx_crm_call_record_customer_id ON crm_call_record USING btree (customer_id);

CREATE INDEX idx_crm_call_record_tenant_id ON crm_call_record USING btree (tenant_id);

CREATE INDEX idx_crm_call_record_user_id ON crm_call_record USING btree (user_id);

CREATE INDEX idx_crm_care_template_tenant_id ON crm_care_template USING btree (tenant_id);

CREATE INDEX idx_crm_care_template_type ON crm_care_template USING btree (type);

CREATE INDEX idx_crm_channel_config_channel ON crm_channel_config USING btree (channel);

CREATE INDEX idx_crm_channel_config_corp_id ON crm_channel_config USING btree (corp_id);

CREATE INDEX idx_crm_channel_config_tenant_id ON crm_channel_config USING btree (tenant_id);

CREATE INDEX idx_crm_channel_interaction_channel ON crm_channel_interaction USING btree (channel);

CREATE INDEX idx_crm_channel_interaction_customer_id ON crm_channel_interaction USING btree (customer_id);

CREATE INDEX idx_crm_channel_interaction_tenant_id ON crm_channel_interaction USING btree (tenant_id);

CREATE INDEX idx_crm_channel_tag_channel ON crm_channel_tag USING btree (channel);

CREATE INDEX idx_crm_channel_tag_tenant_id ON crm_channel_tag USING btree (tenant_id);

CREATE INDEX idx_crm_channel_task_customer_id ON crm_channel_task USING btree (customer_id);

CREATE INDEX idx_crm_channel_task_status ON crm_channel_task USING btree (status);

CREATE INDEX idx_crm_channel_task_tenant_id ON crm_channel_task USING btree (tenant_id);

CREATE INDEX idx_crm_consume_customer_id ON crm_consume USING btree (customer_id);

CREATE INDEX idx_crm_consume_tenant_id ON crm_consume USING btree (tenant_id);

CREATE INDEX idx_crm_contact_customer_id ON crm_contact USING btree (customer_id);

CREATE INDEX idx_crm_contact_tenant_id ON crm_contact USING btree (tenant_id);

CREATE INDEX idx_crm_coupon_activity_id ON crm_coupon USING btree (activity_id);

CREATE UNIQUE INDEX idx_crm_coupon_record_code ON crm_coupon_record USING btree (code);

CREATE INDEX idx_crm_coupon_record_coupon_id ON crm_coupon_record USING btree (coupon_id);

CREATE INDEX idx_crm_coupon_record_customer_id ON crm_coupon_record USING btree (customer_id);

CREATE INDEX idx_crm_coupon_record_status ON crm_coupon_record USING btree (status);

CREATE INDEX idx_crm_coupon_record_tenant_id ON crm_coupon_record USING btree (tenant_id);

CREATE INDEX idx_crm_coupon_status ON crm_coupon USING btree (status);

CREATE INDEX idx_crm_coupon_tenant_id ON crm_coupon USING btree (tenant_id);

CREATE INDEX idx_crm_customer_ext_corp_id ON crm_customer USING btree (ext_corp_id);

CREATE INDEX idx_crm_customer_ext_customer_id ON crm_customer USING btree (ext_customer_id);

CREATE INDEX idx_crm_customer_industry ON crm_customer USING btree (industry);

CREATE INDEX idx_crm_customer_is_blacklist ON crm_customer USING btree (is_blacklist);

CREATE INDEX idx_crm_customer_is_key ON crm_customer USING btree (is_key);

CREATE INDEX idx_crm_customer_is_locked ON crm_customer USING btree (is_locked);

CREATE INDEX idx_crm_customer_loss_customer_id ON crm_customer_loss USING btree (customer_id);

CREATE INDEX idx_crm_customer_loss_loss_type ON crm_customer_loss USING btree (loss_type);

CREATE INDEX idx_crm_customer_loss_tenant_id ON crm_customer_loss USING btree (tenant_id);

CREATE INDEX idx_crm_customer_loss_user_id ON crm_customer_loss USING btree (user_id);

CREATE INDEX idx_crm_customer_mobile ON crm_customer USING btree (mobile);

CREATE INDEX idx_crm_customer_owner_user_id ON crm_customer USING btree (owner_user_id);

CREATE INDEX idx_crm_customer_pool_status ON crm_customer USING btree (pool_status);

CREATE INDEX idx_crm_customer_prev_owner_user_id ON crm_customer USING btree (prev_owner_user_id);

CREATE INDEX idx_crm_customer_score ON crm_customer USING btree (score);

CREATE INDEX idx_crm_customer_segment_creator_id ON crm_customer_segment USING btree (creator_id);

CREATE INDEX idx_crm_customer_segment_tenant_id ON crm_customer_segment USING btree (tenant_id);

CREATE INDEX idx_crm_customer_setting_tenant_id ON crm_customer_setting USING btree (tenant_id);

CREATE INDEX idx_crm_customer_source ON crm_customer USING btree (source);

CREATE INDEX idx_crm_customer_tag_group ON crm_customer_tag USING btree (tag_group);

CREATE INDEX idx_crm_customer_tag_tenant_id ON crm_customer_tag USING btree (tenant_id);

CREATE INDEX idx_crm_customer_tenant_id ON crm_customer USING btree (tenant_id);

CREATE INDEX idx_crm_field_def_entity_type ON crm_field_def USING btree (entity_type);

CREATE INDEX idx_crm_field_def_tenant_id ON crm_field_def USING btree (tenant_id);

CREATE INDEX idx_crm_field_value_entity_id ON crm_field_value USING btree (entity_id);

CREATE INDEX idx_crm_field_value_entity_type ON crm_field_value USING btree (entity_type);

CREATE INDEX idx_crm_field_value_field_key ON crm_field_value USING btree (field_key);

CREATE INDEX idx_crm_field_value_tenant_id ON crm_field_value USING btree (tenant_id);

CREATE INDEX idx_crm_finance_record_account_id ON crm_finance_record USING btree (account_id);

CREATE INDEX idx_crm_finance_record_tenant_id ON crm_finance_record USING btree (tenant_id);

CREATE INDEX idx_crm_finance_record_type ON crm_finance_record USING btree (type);

CREATE INDEX idx_crm_fission_activity_id ON crm_fission USING btree (activity_id);

CREATE INDEX idx_crm_fission_invite_fission_id ON crm_fission_invite USING btree (fission_id);

CREATE INDEX idx_crm_fission_invite_invitee_customer_id ON crm_fission_invite USING btree (invitee_customer_id);

CREATE INDEX idx_crm_fission_invite_inviter_customer_id ON crm_fission_invite USING btree (inviter_customer_id);

CREATE INDEX idx_crm_fission_invite_tenant_id ON crm_fission_invite USING btree (tenant_id);

CREATE INDEX idx_crm_fission_status ON crm_fission USING btree (status);

CREATE INDEX idx_crm_fission_tenant_id ON crm_fission USING btree (tenant_id);

CREATE INDEX idx_crm_followup_comment_followup_id ON crm_followup_comment USING btree (followup_id);

CREATE INDEX idx_crm_followup_comment_tenant_id ON crm_followup_comment USING btree (tenant_id);

CREATE INDEX idx_crm_followup_contact_id ON crm_followup USING btree (contact_id);

CREATE INDEX idx_crm_followup_customer_id ON crm_followup USING btree (customer_id);

CREATE INDEX idx_crm_followup_lead_id ON crm_followup USING btree (lead_id);

CREATE INDEX idx_crm_followup_opportunity_id ON crm_followup USING btree (opportunity_id);

CREATE INDEX idx_crm_followup_tenant_id ON crm_followup USING btree (tenant_id);

CREATE INDEX idx_crm_followup_user_id ON crm_followup USING btree (user_id);

CREATE INDEX idx_crm_full_reduction_activity_id ON crm_full_reduction USING btree (activity_id);

CREATE INDEX idx_crm_full_reduction_status ON crm_full_reduction USING btree (status);

CREATE INDEX idx_crm_full_reduction_tenant_id ON crm_full_reduction USING btree (tenant_id);

CREATE INDEX idx_crm_fund_transfer_from_account ON crm_fund_transfer USING btree (from_account);

CREATE INDEX idx_crm_fund_transfer_no ON crm_fund_transfer USING btree (no);

CREATE INDEX idx_crm_fund_transfer_tenant_id ON crm_fund_transfer USING btree (tenant_id);

CREATE INDEX idx_crm_fund_transfer_to_account ON crm_fund_transfer USING btree (to_account);

CREATE INDEX idx_crm_group_buy_activity_id ON crm_group_buy USING btree (activity_id);

CREATE INDEX idx_crm_group_buy_record_group_buy_id ON crm_group_buy_record USING btree (group_buy_id);

CREATE INDEX idx_crm_group_buy_record_leader_id ON crm_group_buy_record USING btree (leader_id);

CREATE INDEX idx_crm_group_buy_record_tenant_id ON crm_group_buy_record USING btree (tenant_id);

CREATE INDEX idx_crm_group_buy_status ON crm_group_buy USING btree (status);

CREATE INDEX idx_crm_group_buy_tenant_id ON crm_group_buy USING btree (tenant_id);

CREATE INDEX idx_crm_group_sop_status ON crm_group_sop USING btree (status);

CREATE INDEX idx_crm_group_sop_task_group_id ON crm_group_sop_task USING btree (group_id);

CREATE INDEX idx_crm_group_sop_task_rule_id ON crm_group_sop_task USING btree (rule_id);

CREATE INDEX idx_crm_group_sop_task_status ON crm_group_sop_task USING btree (status);

CREATE INDEX idx_crm_group_sop_task_tenant_id ON crm_group_sop_task USING btree (tenant_id);

CREATE INDEX idx_crm_group_sop_task_user_id ON crm_group_sop_task USING btree (user_id);

CREATE INDEX idx_crm_group_sop_tenant_id ON crm_group_sop USING btree (tenant_id);

CREATE INDEX idx_crm_income_category_tenant_id ON crm_income_category USING btree (tenant_id);

CREATE INDEX idx_crm_income_category_type ON crm_income_category USING btree (type);

CREATE INDEX idx_crm_inheritance_from_user_id ON crm_inheritance USING btree (from_user_id);

CREATE INDEX idx_crm_inheritance_tenant_id ON crm_inheritance USING btree (tenant_id);

CREATE INDEX idx_crm_inheritance_to_user_id ON crm_inheritance USING btree (to_user_id);

CREATE INDEX idx_crm_invoice_customer_id ON crm_invoice USING btree (customer_id);

CREATE INDEX idx_crm_invoice_invoice_no ON crm_invoice USING btree (invoice_no);

CREATE INDEX idx_crm_invoice_order_id ON crm_invoice USING btree (order_id);

CREATE INDEX idx_crm_invoice_tenant_id ON crm_invoice USING btree (tenant_id);

CREATE INDEX idx_crm_knowledge_knowledge_type_id ON crm_knowledge USING btree (knowledge_type_id);

CREATE INDEX idx_crm_knowledge_tenant_id ON crm_knowledge USING btree (tenant_id);

CREATE INDEX idx_crm_knowledge_type_tenant_id ON crm_knowledge_type USING btree (tenant_id);

CREATE INDEX idx_crm_landing_page_activity_id ON crm_landing_page USING btree (activity_id);

CREATE UNIQUE INDEX idx_crm_landing_page_slug ON crm_landing_page USING btree (slug);

CREATE INDEX idx_crm_landing_page_status ON crm_landing_page USING btree (status);

CREATE INDEX idx_crm_landing_page_tenant_id ON crm_landing_page USING btree (tenant_id);

CREATE INDEX idx_crm_lead_convert_customer_id ON crm_lead USING btree (convert_customer_id);

CREATE INDEX idx_crm_lead_customer_id ON crm_lead USING btree (customer_id);

CREATE INDEX idx_crm_lead_owner_user_id ON crm_lead USING btree (owner_user_id);

CREATE INDEX idx_crm_lead_pool_lead_id ON crm_lead_pool USING btree (lead_id);

CREATE INDEX idx_crm_lead_pool_status ON crm_lead USING btree (pool_status);

CREATE INDEX idx_crm_lead_pool_tenant_id ON crm_lead_pool USING btree (tenant_id);

CREATE INDEX idx_crm_lead_source_tenant_id ON crm_lead_source USING btree (tenant_id);

CREATE INDEX idx_crm_lead_status ON crm_lead USING btree (status);

CREATE INDEX idx_crm_lead_tenant_id ON crm_lead USING btree (tenant_id);

CREATE INDEX idx_crm_leave_tenant_id ON crm_leave USING btree (tenant_id);

CREATE INDEX idx_crm_leave_user_id ON crm_leave USING btree (user_id);

CREATE INDEX idx_crm_lottery_activity_id ON crm_lottery USING btree (activity_id);

CREATE INDEX idx_crm_lottery_record_customer_id ON crm_lottery_record USING btree (customer_id);

CREATE INDEX idx_crm_lottery_record_lottery_id ON crm_lottery_record USING btree (lottery_id);

CREATE INDEX idx_crm_lottery_record_tenant_id ON crm_lottery_record USING btree (tenant_id);

CREATE INDEX idx_crm_lottery_status ON crm_lottery USING btree (status);

CREATE INDEX idx_crm_lottery_tenant_id ON crm_lottery USING btree (tenant_id);

CREATE INDEX idx_crm_notice_tenant_id ON crm_notice USING btree (tenant_id);

CREATE INDEX idx_crm_opportunity_customer_id ON crm_opportunity USING btree (customer_id);

CREATE INDEX idx_crm_opportunity_lead_id ON crm_opportunity USING btree (lead_id);

CREATE INDEX idx_crm_opportunity_owner_user_id ON crm_opportunity USING btree (owner_user_id);

CREATE INDEX idx_crm_opportunity_stage_id ON crm_opportunity USING btree (stage_id);

CREATE INDEX idx_crm_opportunity_status ON crm_opportunity USING btree (status);

CREATE INDEX idx_crm_opportunity_tenant_id ON crm_opportunity USING btree (tenant_id);

CREATE INDEX idx_crm_order_attachment_order_id ON crm_order_attachment USING btree (order_id);

CREATE INDEX idx_crm_order_attachment_tenant_id ON crm_order_attachment USING btree (tenant_id);

CREATE INDEX idx_crm_order_coupon_id ON crm_order USING btree (coupon_id);

CREATE INDEX idx_crm_order_customer_id ON crm_order USING btree (customer_id);

CREATE INDEX idx_crm_order_opportunity_id ON crm_order USING btree (opportunity_id);

CREATE INDEX idx_crm_order_pay_status ON crm_order USING btree (pay_status);

CREATE INDEX idx_crm_order_product_order_id ON crm_order_product USING btree (order_id);

CREATE INDEX idx_crm_order_product_tenant_id ON crm_order_product USING btree (tenant_id);

CREATE INDEX idx_crm_order_progress_order_id ON crm_order_progress USING btree (order_id);

CREATE INDEX idx_crm_order_progress_tenant_id ON crm_order_progress USING btree (tenant_id);

CREATE INDEX idx_crm_order_project_id ON crm_order USING btree (project_id);

CREATE INDEX idx_crm_order_status ON crm_order USING btree (status);

CREATE INDEX idx_crm_order_tenant_id ON crm_order USING btree (tenant_id);

CREATE INDEX idx_crm_order_user_id ON crm_order USING btree (user_id);

CREATE INDEX idx_crm_order_workorder_id ON crm_order USING btree (workorder_id);

CREATE INDEX idx_crm_other_expense_account_id ON crm_other_expense USING btree (account_id);

CREATE INDEX idx_crm_other_expense_category_id ON crm_other_expense USING btree (category_id);

CREATE INDEX idx_crm_other_expense_no ON crm_other_expense USING btree (no);

CREATE INDEX idx_crm_other_expense_tenant_id ON crm_other_expense USING btree (tenant_id);

CREATE INDEX idx_crm_other_income_account_id ON crm_other_income USING btree (account_id);

CREATE INDEX idx_crm_other_income_category_id ON crm_other_income USING btree (category_id);

CREATE INDEX idx_crm_other_income_no ON crm_other_income USING btree (no);

CREATE INDEX idx_crm_other_income_tenant_id ON crm_other_income USING btree (tenant_id);

CREATE INDEX idx_crm_pipeline_stage_tenant_id ON crm_pipeline_stage USING btree (tenant_id);

CREATE INDEX idx_crm_pool_log_action ON crm_pool_log USING btree (action);

CREATE INDEX idx_crm_pool_log_customer_id ON crm_pool_log USING btree (customer_id);

CREATE INDEX idx_crm_pool_log_operator_id ON crm_pool_log USING btree (operator_id);

CREATE INDEX idx_crm_pool_log_tenant_id ON crm_pool_log USING btree (tenant_id);

CREATE UNIQUE INDEX idx_crm_pool_rule_tenant_id ON crm_pool_rule USING btree (tenant_id);

CREATE INDEX idx_crm_product_category_id ON crm_product USING btree (category_id);

CREATE INDEX idx_crm_product_category_tenant_id ON crm_product_category USING btree (tenant_id);

CREATE INDEX idx_crm_product_product_no ON crm_product USING btree (product_no);

CREATE INDEX idx_crm_product_sku ON crm_product USING btree (sku);

CREATE INDEX idx_crm_product_tenant_id ON crm_product USING btree (tenant_id);

CREATE INDEX idx_crm_project_customer_id ON crm_project USING btree (customer_id);

CREATE INDEX idx_crm_project_event_project_id ON crm_project_event USING btree (project_id);

CREATE INDEX idx_crm_project_event_tenant_id ON crm_project_event USING btree (tenant_id);

CREATE INDEX idx_crm_project_file_project_id ON crm_project_file USING btree (project_id);

CREATE INDEX idx_crm_project_file_tenant_id ON crm_project_file USING btree (tenant_id);

CREATE INDEX idx_crm_project_manager_id ON crm_project USING btree (manager_id);

CREATE INDEX idx_crm_project_project_no ON crm_project USING btree (project_no);

CREATE INDEX idx_crm_project_status ON crm_project USING btree (status);

CREATE INDEX idx_crm_project_task_project_id ON crm_project_task USING btree (project_id);

CREATE INDEX idx_crm_project_task_tenant_id ON crm_project_task USING btree (tenant_id);

CREATE INDEX idx_crm_project_tenant_id ON crm_project USING btree (tenant_id);

CREATE INDEX idx_crm_purchase_order_no ON crm_purchase_order USING btree (no);

CREATE INDEX idx_crm_purchase_order_supplier_id ON crm_purchase_order USING btree (supplier_id);

CREATE INDEX idx_crm_purchase_order_tenant_id ON crm_purchase_order USING btree (tenant_id);

CREATE INDEX idx_crm_quick_followup_tenant_id ON crm_quick_followup USING btree (tenant_id);

CREATE INDEX idx_crm_quick_followup_user_id ON crm_quick_followup USING btree (user_id);

CREATE INDEX idx_crm_quick_remark_tenant_id ON crm_quick_remark USING btree (tenant_id);

CREATE INDEX idx_crm_quick_remark_user_id ON crm_quick_remark USING btree (user_id);

CREATE INDEX idx_crm_quota_tenant_id ON crm_quota USING btree (tenant_id);

CREATE INDEX idx_crm_quota_user_id ON crm_quota USING btree (user_id);

CREATE INDEX idx_crm_quota_year_month ON crm_quota USING btree (year_month);

CREATE INDEX idx_crm_quote_customer_id ON crm_quote USING btree (customer_id);

CREATE INDEX idx_crm_quote_order_id ON crm_quote USING btree (order_id);

CREATE INDEX idx_crm_quote_owner_user_id ON crm_quote USING btree (owner_user_id);

CREATE INDEX idx_crm_quote_quote_no ON crm_quote USING btree (quote_no);

CREATE INDEX idx_crm_quote_status ON crm_quote USING btree (status);

CREATE INDEX idx_crm_quote_tenant_id ON crm_quote USING btree (tenant_id);

CREATE INDEX idx_crm_reason_dict_category ON crm_reason_dict USING btree (category);

CREATE INDEX idx_crm_reason_dict_tenant_id ON crm_reason_dict USING btree (tenant_id);

CREATE INDEX idx_crm_receivables_customer_id ON crm_receivables USING btree (customer_id);

CREATE INDEX idx_crm_receivables_order_id ON crm_receivables USING btree (order_id);

CREATE INDEX idx_crm_receivables_plan_customer_id ON crm_receivables_plan USING btree (customer_id);

CREATE INDEX idx_crm_receivables_plan_id ON crm_receivables USING btree (plan_id);

CREATE INDEX idx_crm_receivables_plan_order_id ON crm_receivables_plan USING btree (order_id);

CREATE INDEX idx_crm_receivables_plan_status ON crm_receivables_plan USING btree (status);

CREATE INDEX idx_crm_receivables_plan_tenant_id ON crm_receivables_plan USING btree (tenant_id);

CREATE INDEX idx_crm_receivables_receivables_no ON crm_receivables USING btree (receivables_no);

CREATE INDEX idx_crm_receivables_status ON crm_receivables USING btree (status);

CREATE INDEX idx_crm_receivables_tenant_id ON crm_receivables USING btree (tenant_id);

CREATE INDEX idx_crm_recycle_entity ON crm_recycle USING btree (tenant_id, entity_type, entity_id) WHERE (deleted_at IS NULL);

CREATE INDEX idx_crm_recycle_entity_id ON crm_recycle USING btree (entity_id);

CREATE INDEX idx_crm_recycle_entity_type ON crm_recycle USING btree (entity_type);

CREATE INDEX idx_crm_recycle_tenant_id ON crm_recycle USING btree (tenant_id);

CREATE INDEX idx_crm_red_packet_activity_id ON crm_red_packet USING btree (activity_id);

CREATE INDEX idx_crm_red_packet_record_customer_id ON crm_red_packet_record USING btree (customer_id);

CREATE INDEX idx_crm_red_packet_record_red_packet_id ON crm_red_packet_record USING btree (red_packet_id);

CREATE INDEX idx_crm_red_packet_record_tenant_id ON crm_red_packet_record USING btree (tenant_id);

CREATE INDEX idx_crm_red_packet_status ON crm_red_packet USING btree (status);

CREATE INDEX idx_crm_red_packet_tenant_id ON crm_red_packet USING btree (tenant_id);

CREATE INDEX idx_crm_reply_timeout_customer_id ON crm_reply_timeout USING btree (customer_id);

CREATE INDEX idx_crm_reply_timeout_tenant_id ON crm_reply_timeout USING btree (tenant_id);

CREATE INDEX idx_crm_reply_timeout_user_id ON crm_reply_timeout USING btree (user_id);

CREATE INDEX idx_crm_role_tenant_id ON crm_role USING btree (tenant_id);

CREATE UNIQUE INDEX idx_crm_sales_rule_tenant_id ON crm_sales_rule USING btree (tenant_id);

CREATE INDEX idx_crm_sales_script_industry ON crm_sales_script USING btree (industry);

CREATE INDEX idx_crm_sales_script_stage ON crm_sales_script USING btree (stage);

CREATE INDEX idx_crm_sales_script_status ON crm_sales_script USING btree (status);

CREATE INDEX idx_crm_sales_script_tenant_id ON crm_sales_script USING btree (tenant_id);

CREATE INDEX idx_crm_scene_entity_type ON crm_scene USING btree (entity_type);

CREATE INDEX idx_crm_scene_tenant_id ON crm_scene USING btree (tenant_id);

CREATE INDEX idx_crm_scene_user_id ON crm_scene USING btree (user_id);

CREATE INDEX idx_crm_seas_type_tenant_id ON crm_seas_type USING btree (tenant_id);

CREATE INDEX idx_crm_seckill_activity_id ON crm_seckill USING btree (activity_id);

CREATE INDEX idx_crm_seckill_record_customer_id ON crm_seckill_record USING btree (customer_id);

CREATE INDEX idx_crm_seckill_record_seckill_id ON crm_seckill_record USING btree (seckill_id);

CREATE INDEX idx_crm_seckill_record_status ON crm_seckill_record USING btree (status);

CREATE INDEX idx_crm_seckill_record_tenant_id ON crm_seckill_record USING btree (tenant_id);

CREATE INDEX idx_crm_seckill_status ON crm_seckill USING btree (status);

CREATE INDEX idx_crm_seckill_tenant_id ON crm_seckill USING btree (tenant_id);

CREATE INDEX idx_crm_sensitive_alert_customer_id ON crm_sensitive_alert USING btree (customer_id);

CREATE INDEX idx_crm_sensitive_alert_tenant_id ON crm_sensitive_alert USING btree (tenant_id);

CREATE INDEX idx_crm_sensitive_alert_user_id ON crm_sensitive_alert USING btree (user_id);

CREATE INDEX idx_crm_sensitive_word_category ON crm_sensitive_word USING btree (category);

CREATE INDEX idx_crm_sensitive_word_status ON crm_sensitive_word USING btree (status);

CREATE INDEX idx_crm_sensitive_word_tenant_id ON crm_sensitive_word USING btree (tenant_id);

CREATE INDEX idx_crm_sign_in_activity_id ON crm_sign_in USING btree (activity_id);

CREATE INDEX idx_crm_sign_in_record_customer_id ON crm_sign_in_record USING btree (customer_id);

CREATE INDEX idx_crm_sign_in_record_sign_in_id ON crm_sign_in_record USING btree (sign_in_id);

CREATE INDEX idx_crm_sign_in_record_tenant_id ON crm_sign_in_record USING btree (tenant_id);

CREATE INDEX idx_crm_sign_in_status ON crm_sign_in USING btree (status);

CREATE INDEX idx_crm_sign_in_tenant_id ON crm_sign_in USING btree (tenant_id);

CREATE INDEX idx_crm_signin_customer_id ON crm_signin USING btree (customer_id);

CREATE INDEX idx_crm_signin_tenant_id ON crm_signin USING btree (tenant_id);

CREATE INDEX idx_crm_signin_user_id ON crm_signin USING btree (user_id);

CREATE INDEX idx_crm_smart_card_share_code ON crm_smart_card USING btree (share_code);

CREATE INDEX idx_crm_smart_card_status ON crm_smart_card USING btree (status);

CREATE INDEX idx_crm_smart_card_tenant_id ON crm_smart_card USING btree (tenant_id);

CREATE INDEX idx_crm_smart_card_user_id ON crm_smart_card USING btree (user_id);

CREATE INDEX idx_crm_smart_card_view_card_id ON crm_smart_card_view USING btree (card_id);

CREATE INDEX idx_crm_smart_card_view_tenant_id ON crm_smart_card_view USING btree (tenant_id);

CREATE INDEX idx_crm_smart_card_view_visitor_id ON crm_smart_card_view USING btree (visitor_id);

CREATE INDEX idx_crm_sop_rule_status ON crm_sop_rule USING btree (status);

CREATE INDEX idx_crm_sop_rule_tenant_id ON crm_sop_rule USING btree (tenant_id);

CREATE INDEX idx_crm_sop_rule_trigger_type ON crm_sop_rule USING btree (trigger_type);

CREATE INDEX idx_crm_sop_task_customer_id ON crm_sop_task USING btree (customer_id);

CREATE INDEX idx_crm_sop_task_rule_id ON crm_sop_task USING btree (rule_id);

CREATE INDEX idx_crm_sop_task_status ON crm_sop_task USING btree (status);

CREATE INDEX idx_crm_sop_task_tenant_id ON crm_sop_task USING btree (tenant_id);

CREATE INDEX idx_crm_stock_check_no ON crm_stock_check USING btree (no);

CREATE INDEX idx_crm_stock_check_tenant_id ON crm_stock_check USING btree (tenant_id);

CREATE INDEX idx_crm_stock_check_warehouse_id ON crm_stock_check USING btree (warehouse_id);

CREATE INDEX idx_crm_stock_in_no ON crm_stock_in USING btree (no);

CREATE INDEX idx_crm_stock_in_tenant_id ON crm_stock_in USING btree (tenant_id);

CREATE INDEX idx_crm_stock_in_warehouse_id ON crm_stock_in USING btree (warehouse_id);

CREATE INDEX idx_crm_stock_out_no ON crm_stock_out USING btree (no);

CREATE INDEX idx_crm_stock_out_tenant_id ON crm_stock_out USING btree (tenant_id);

CREATE INDEX idx_crm_stock_out_warehouse_id ON crm_stock_out USING btree (warehouse_id);

CREATE INDEX idx_crm_stock_record_product_id ON crm_stock_record USING btree (product_id);

CREATE INDEX idx_crm_stock_record_tenant_id ON crm_stock_record USING btree (tenant_id);

CREATE INDEX idx_crm_stock_record_type ON crm_stock_record USING btree (type);

CREATE INDEX idx_crm_stock_record_warehouse_id ON crm_stock_record USING btree (warehouse_id);

CREATE INDEX idx_crm_stock_transfer_from_warehouse ON crm_stock_transfer USING btree (from_warehouse);

CREATE INDEX idx_crm_stock_transfer_no ON crm_stock_transfer USING btree (no);

CREATE INDEX idx_crm_stock_transfer_tenant_id ON crm_stock_transfer USING btree (tenant_id);

CREATE INDEX idx_crm_stock_transfer_to_warehouse ON crm_stock_transfer USING btree (to_warehouse);

CREATE INDEX idx_crm_supplier_tenant_id ON crm_supplier USING btree (tenant_id);

CREATE INDEX idx_crm_todo_status ON crm_todo USING btree (status);

CREATE INDEX idx_crm_todo_tenant_id ON crm_todo USING btree (tenant_id);

CREATE INDEX idx_crm_todo_type ON crm_todo USING btree (type);

CREATE INDEX idx_crm_todo_user_id ON crm_todo USING btree (user_id);

CREATE INDEX idx_crm_transfer_log_customer_id ON crm_transfer_log USING btree (customer_id);

CREATE INDEX idx_crm_transfer_log_tenant_id ON crm_transfer_log USING btree (tenant_id);

CREATE INDEX idx_crm_warehouse_tenant_id ON crm_warehouse USING btree (tenant_id);

CREATE INDEX idx_crm_warehouse_warehouse_no ON crm_warehouse USING btree (warehouse_no);

CREATE INDEX idx_crm_wecom_event_log_change_type ON crm_wecom_event_log USING btree (change_type);

CREATE INDEX idx_crm_wecom_event_log_corp_id ON crm_wecom_event_log USING btree (corp_id);

CREATE INDEX idx_crm_wecom_event_log_tenant_id ON crm_wecom_event_log USING btree (tenant_id);

CREATE INDEX idx_crm_work_report_comment_report_id ON crm_work_report_comment USING btree (report_id);

CREATE INDEX idx_crm_work_report_comment_tenant_id ON crm_work_report_comment USING btree (tenant_id);

CREATE INDEX idx_crm_work_report_tenant_id ON crm_work_report USING btree (tenant_id);

CREATE INDEX idx_crm_work_report_user_id ON crm_work_report USING btree (user_id);

CREATE INDEX idx_crm_workorder_assignee_id ON crm_workorder USING btree (assignee_id);

CREATE INDEX idx_crm_workorder_customer_id ON crm_workorder USING btree (customer_id);

CREATE INDEX idx_crm_workorder_log_tenant_id ON crm_workorder_log USING btree (tenant_id);

CREATE INDEX idx_crm_workorder_log_workorder_id ON crm_workorder_log USING btree (workorder_id);

CREATE INDEX idx_crm_workorder_no ON crm_workorder USING btree (no);

CREATE INDEX idx_crm_workorder_pool_tenant_id ON crm_workorder_pool USING btree (tenant_id);

CREATE INDEX idx_crm_workorder_pool_workorder_id ON crm_workorder_pool USING btree (workorder_id);

CREATE INDEX idx_crm_workorder_status ON crm_workorder USING btree (status);

CREATE INDEX idx_crm_workorder_tenant_id ON crm_workorder USING btree (tenant_id);

CREATE INDEX idx_crm_workorder_type_tenant_id ON crm_workorder_type USING btree (tenant_id);

CREATE INDEX idx_crm_workorder_workorder_type_id ON crm_workorder USING btree (workorder_type_id);

CREATE UNIQUE INDEX idx_customer_corp_external ON customer USING btree (ext_corp_id, ext_id);

CREATE INDEX idx_customer_event_event_type ON customer_event USING btree (event_type);

CREATE INDEX idx_customer_event_ext_corp_id ON customer_event USING btree (ext_corp_id);

CREATE INDEX idx_customer_event_ext_creator_id ON customer_event USING btree (ext_creator_id);

CREATE INDEX idx_customer_event_ext_staff_id ON customer_event USING btree (ext_staff_id);

CREATE INDEX idx_customer_ext_corp_id ON customer USING btree (ext_corp_id);

CREATE INDEX idx_customer_ext_creator_id ON customer USING btree (ext_creator_id);

CREATE UNIQUE INDEX idx_customer_info_corp_external ON customer_info USING btree (ext_corp_id, ext_customer_id, ext_staff_id);

CREATE UNIQUE INDEX idx_customer_info_display_rule_ext_corp_id ON customer_info_display_rule USING btree (ext_corp_id);

CREATE INDEX idx_customer_info_ext_corp_id ON customer_info USING btree (ext_corp_id);

CREATE INDEX idx_customer_info_ext_creator_id ON customer_info USING btree (ext_creator_id);

CREATE INDEX idx_customer_remark_ext_corp_id ON customer_remark USING btree (ext_corp_id);

CREATE INDEX idx_customer_remark_ext_creator_id ON customer_remark USING btree (ext_creator_id);

CREATE UNIQUE INDEX idx_customer_staff_corp_external ON customer_staff USING btree (ext_corp_id, ext_customer_id, ext_staff_id);

CREATE INDEX idx_customer_staff_ext_corp_id ON customer_staff USING btree (ext_corp_id);

CREATE INDEX idx_customer_staff_ext_creator_id ON customer_staff USING btree (ext_creator_id);

CREATE INDEX idx_customer_staff_ext_customer_id ON customer_staff USING btree (ext_customer_id);

CREATE INDEX idx_customer_staff_ext_staff_id ON customer_staff USING btree (ext_staff_id);

CREATE INDEX idx_customer_staff_relation_history_ext_corp_id ON customer_staff_relation_history USING btree (ext_corp_id);

CREATE INDEX idx_customer_staff_relation_history_ext_creator_id ON customer_staff_relation_history USING btree (ext_creator_id);

CREATE INDEX idx_customer_staff_relation_history_ext_customer_id ON customer_staff_relation_history USING btree (ext_customer_id);

CREATE INDEX idx_customer_staff_relation_history_ext_staff_id ON customer_staff_relation_history USING btree (ext_staff_id);

CREATE INDEX idx_customer_staff_signature ON customer_staff USING btree (signature);

CREATE INDEX idx_customer_staff_tag_ext_corp_id ON customer_staff_tag USING btree (ext_corp_id);

CREATE INDEX idx_customer_staff_tag_ext_creator_id ON customer_staff_tag USING btree (ext_creator_id);

CREATE UNIQUE INDEX idx_customer_statistic_corp_day ON customer_statistic USING btree (ext_corp_id, ext_staff_id, date);

CREATE INDEX idx_customer_statistic_ext_corp_id ON customer_statistic USING btree (ext_corp_id);

CREATE INDEX idx_customer_statistic_ext_creator_id ON customer_statistic USING btree (ext_creator_id);

CREATE INDEX idx_customer_tenant_id ON customer USING btree (tenant_id);

CREATE UNIQUE INDEX idx_customer_tenant_mobile ON crm_customer USING btree (tenant_id, mobile) WHERE (((mobile)::text <> ''::text) AND (deleted_at IS NULL));

CREATE INDEX idx_customer_type ON customer USING btree (type);

CREATE INDEX idx_data_export_ext_corp_id ON data_export USING btree (ext_corp_id);

CREATE INDEX idx_data_export_ext_creator_id ON data_export USING btree (ext_creator_id);

CREATE INDEX idx_department_ext_corp_id ON department USING btree (ext_corp_id);

CREATE INDEX idx_department_tenant_id ON department USING btree (tenant_id);

CREATE UNIQUE INDEX idx_event_notify_ext_corp_id ON event_notify USING btree (ext_corp_id);

CREATE UNIQUE INDEX idx_ext_corp_id_ext_dept_id ON department USING btree (ext_corp_id, ext_id);

CREATE UNIQUE INDEX idx_ext_corp_id_ext_staff_id ON staff USING btree (ext_corp_id, ext_id);

CREATE INDEX idx_group_buy_status_expire ON crm_group_buy_record USING btree (status, expire_at);

CREATE INDEX idx_group_chat_auto_join_code_config_id ON group_chat_auto_join_code USING btree (config_id);

CREATE INDEX idx_group_chat_auto_join_code_ext_corp_id ON group_chat_auto_join_code USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_auto_join_code_ext_creator_id ON group_chat_auto_join_code USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_auto_join_code_remark ON group_chat_auto_join_code USING btree (remark);

CREATE INDEX idx_group_chat_auto_join_code_staff_ext_corp_id ON group_chat_auto_join_code_staff USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_auto_join_code_staff_ext_creator_id ON group_chat_auto_join_code_staff USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_auto_join_code_staff_ext_staff_id ON group_chat_auto_join_code_staff USING btree (ext_staff_id);

CREATE UNIQUE INDEX idx_group_chat_corp_external ON group_chat USING btree (ext_corp_id, ext_chat_id);

CREATE INDEX idx_group_chat_ext_corp_id ON group_chat USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_ext_creator_id ON group_chat USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_group_ext_corp_id ON group_chat_group USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_group_ext_creator_id ON group_chat_group USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_mass_msg_ext_corp_id ON group_chat_mass_msg USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_mass_msg_ext_creator_id ON group_chat_mass_msg USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_mass_msg_ext_msg_id ON group_chat_mass_msg USING btree (ext_msg_id);

CREATE UNIQUE INDEX idx_group_chat_member_corp_external ON group_chat_member USING btree (ext_corp_id, ext_chat_id, userid);

CREATE INDEX idx_group_chat_member_ext_chat_id ON group_chat_member USING btree (ext_chat_id);

CREATE INDEX idx_group_chat_member_ext_corp_id ON group_chat_member USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_member_ext_creator_id ON group_chat_member USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_name ON group_chat USING btree (name);

CREATE INDEX idx_group_chat_owner ON group_chat USING btree (owner);

CREATE INDEX idx_group_chat_tag_ext_corp_id ON group_chat_tag USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_tag_ext_creator_id ON group_chat_tag USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_tag_group_ext_corp_id ON group_chat_tag_group USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_tag_group_ext_creator_id ON group_chat_tag_group USING btree (ext_creator_id);

CREATE INDEX idx_group_chat_tenant_id ON group_chat USING btree (tenant_id);

CREATE INDEX idx_group_chat_welcome_msg_ext_corp_id ON group_chat_welcome_msg USING btree (ext_corp_id);

CREATE INDEX idx_group_chat_welcome_msg_ext_creator_id ON group_chat_welcome_msg USING btree (ext_creator_id);

CREATE UNIQUE INDEX idx_group_id_name ON group_chat_tag USING btree (group_chat_tag_group_id, name);

CREATE UNIQUE INDEX idx_group_id_remark ON group_chat_auto_join_code USING btree (group_id, remark);

CREATE INDEX idx_internal_tag_ext_corp_id ON internal_tag USING btree (ext_corp_id);

CREATE INDEX idx_internal_tag_ext_creator_id ON internal_tag USING btree (ext_creator_id);

CREATE INDEX idx_internal_tag_ext_staff_id ON internal_tag USING btree (ext_staff_id);

CREATE INDEX idx_mass_msg_ext_corp_id ON mass_msg USING btree (ext_corp_id);

CREATE INDEX idx_mass_msg_ext_creator_id ON mass_msg USING btree (ext_creator_id);

CREATE INDEX idx_mass_msg_ext_msg_id ON mass_msg USING btree (ext_msg_id);

CREATE INDEX idx_mass_msg_staff_ext_corp_id ON mass_msg_staff USING btree (ext_corp_id);

CREATE INDEX idx_mass_msg_staff_ext_creator_id ON mass_msg_staff USING btree (ext_creator_id);

CREATE INDEX idx_mass_msg_staff_mass_msg_id ON mass_msg_staff USING btree (mass_msg_id);

CREATE INDEX idx_mass_msg_tenant_id ON mass_msg USING btree (tenant_id);

CREATE INDEX idx_material_ext_corp_id ON material USING btree (ext_corp_id);

CREATE INDEX idx_material_ext_creator_id ON material USING btree (ext_creator_id);

CREATE INDEX idx_material_lib_tag_ext_corp_id ON material_lib_tag USING btree (ext_corp_id);

CREATE INDEX idx_material_lib_tag_ext_creator_id ON material_lib_tag USING btree (ext_creator_id);

CREATE INDEX idx_material_material_type ON material USING btree (material_type);

CREATE INDEX idx_material_tenant_id ON material USING btree (tenant_id);

CREATE INDEX idx_material_title ON material USING btree (title);

CREATE UNIQUE INDEX idx_payment_config_method ON payment_config USING btree (method);

CREATE INDEX idx_permission_biz_identity ON permission USING btree (biz_identity);

CREATE INDEX idx_permission_name ON permission USING btree (name);

CREATE INDEX idx_permission_sort_weight ON permission USING btree (sort_weight);

CREATE UNIQUE INDEX idx_plan_code ON plan USING btree (code);

CREATE UNIQUE INDEX idx_platform_admin_username ON platform_admin USING btree (username);

CREATE INDEX idx_platform_operation_log_action ON platform_operation_log USING btree (action);

CREATE INDEX idx_platform_operation_log_admin_id ON platform_operation_log USING btree (admin_id);

CREATE INDEX idx_quick_reply_detail_ext_corp_id ON quick_reply_detail USING btree (ext_corp_id);

CREATE INDEX idx_quick_reply_detail_ext_creator_id ON quick_reply_detail USING btree (ext_creator_id);

CREATE INDEX idx_quick_reply_ext_corp_id ON quick_reply USING btree (ext_corp_id);

CREATE INDEX idx_quick_reply_ext_creator_id ON quick_reply USING btree (ext_creator_id);

CREATE INDEX idx_quick_reply_group_ext_corp_id ON quick_reply_group USING btree (ext_corp_id);

CREATE INDEX idx_quick_reply_group_ext_creator_id ON quick_reply_group USING btree (ext_creator_id);

CREATE INDEX idx_remainder_ext_corp_id ON remainder USING btree (ext_corp_id);

CREATE INDEX idx_remainder_ext_creator_id ON remainder USING btree (ext_creator_id);

CREATE UNIQUE INDEX idx_remark_id_name ON remark_option USING btree (remark_id, name);

CREATE INDEX idx_reply_timeout_status_created ON crm_reply_timeout USING btree (status, created_at);

CREATE INDEX idx_role_ext_corp_id ON role USING btree (ext_corp_id);

CREATE INDEX idx_role_ext_creator_id ON role USING btree (ext_creator_id);

CREATE INDEX idx_role_name ON role USING btree (name);

CREATE INDEX idx_role_sort_weight ON role USING btree (sort_weight);

CREATE INDEX idx_role_type ON role USING btree (type);

CREATE UNIQUE INDEX idx_staff_department_corp_staff_dept ON staff_department USING btree (ext_corp_id, ext_staff_id, ext_department_id);

CREATE INDEX idx_staff_department_ext_corp_id ON staff_department USING btree (ext_corp_id);

CREATE INDEX idx_staff_department_ext_staff_id ON staff_department USING btree (ext_staff_id);

CREATE INDEX idx_staff_ext_corp_id ON staff USING btree (ext_corp_id);

CREATE INDEX idx_staff_mobile ON staff USING btree (mobile);

CREATE INDEX idx_staff_role_type ON staff USING btree (role_type);

CREATE INDEX idx_staff_tenant_id ON staff USING btree (tenant_id);

CREATE INDEX idx_staff_welcome_msg_id ON staff USING btree (welcome_msg_id);

CREATE UNIQUE INDEX idx_tag_corp_external ON tag USING btree (ext_corp_id, ext_id);

CREATE INDEX idx_tag_ext_corp_id ON tag USING btree (ext_corp_id);

CREATE INDEX idx_tag_ext_creator_id ON tag USING btree (ext_creator_id);

CREATE INDEX idx_tag_ext_group_id ON tag USING btree (ext_group_id);

CREATE UNIQUE INDEX idx_tag_group_corp_external ON tag_group USING btree (ext_corp_id, ext_id);

CREATE INDEX idx_tag_group_ext_corp_id ON tag_group USING btree (ext_corp_id);

CREATE INDEX idx_tag_group_ext_creator_id ON tag_group USING btree (ext_creator_id);

CREATE INDEX idx_tag_group_name ON tag_group USING btree (name);

CREATE INDEX idx_tag_group_order ON tag_group USING btree ("order");

CREATE INDEX idx_tag_order ON tag USING btree ("order");

CREATE UNIQUE INDEX idx_tenant_code ON tenant USING btree (code);

CREATE UNIQUE INDEX idx_tenant_order_no ON crm_order USING btree (tenant_id, order_no);

CREATE UNIQUE INDEX idx_tenant_order_order_no ON tenant_order USING btree (order_no);

CREATE INDEX idx_tenant_order_tenant_id ON tenant_order USING btree (tenant_id);

CREATE UNIQUE INDEX idx_tenant_role_code ON crm_role USING btree (tenant_id, code);

CREATE UNIQUE INDEX idx_tenant_user_month ON crm_quota USING btree (tenant_id, user_id, year_month);

CREATE UNIQUE INDEX idx_tenant_username ON "user" USING btree (tenant_id, username) WHERE (deleted_at IS NULL);

CREATE INDEX idx_user_department_id ON "user" USING btree (department_id);

CREATE INDEX idx_user_mobile ON "user" USING btree (mobile);

CREATE INDEX idx_user_role_id ON "user" USING btree (role_id);

CREATE INDEX idx_user_tenant_id ON "user" USING btree (tenant_id);

CREATE INDEX idx_user_username ON "user" USING btree (username);

CREATE INDEX idx_visit_thread ON crm_visit_comment USING btree (tenant_id, kind, record_id);

CREATE INDEX idx_wecom_auth_pending ON wecom_auth_state USING btree (expires_at) WHERE (completed_at IS NULL);

CREATE INDEX idx_wecom_receipt_created ON wecom_event_receipt USING btree (created_at);

CREATE UNIQUE INDEX idx_wecom_tenant_corp ON channel_link USING btree (ext_id) WHERE (((channel)::text = 'wecom'::text) AND ((entity_type)::text = 'tenant'::text) AND (deleted_at IS NULL));

CREATE INDEX idx_welcome_msg_ext_corp_id ON welcome_msg USING btree (ext_corp_id);

CREATE INDEX idx_welcome_msg_ext_creator_id ON welcome_msg USING btree (ext_creator_id);

CREATE UNIQUE INDEX name ON group_chat_tag_group USING btree (name);

CREATE TRIGGER enforce_archive_content_tenant BEFORE INSERT OR UPDATE ON chat_msg_content FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_archive_message_tenant BEFORE INSERT OR UPDATE ON chat_msg FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_customer_plan_quota BEFORE INSERT OR UPDATE ON crm_customer FOR EACH ROW EXECUTE FUNCTION enforce_plan_quota();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON contact_way FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON customer FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON department FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON group_chat FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON mass_msg FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON material FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_legacy_tenant BEFORE INSERT OR UPDATE ON staff FOR EACH ROW EXECUTE FUNCTION enforce_legacy_tenant();

CREATE TRIGGER enforce_user_plan_quota BEFORE INSERT OR UPDATE ON "user" FOR EACH ROW EXECUTE FUNCTION enforce_plan_quota();

CREATE TRIGGER invalidate_platform_sessions BEFORE UPDATE ON platform_admin FOR EACH ROW EXECUTE FUNCTION invalidate_account_sessions();

CREATE TRIGGER invalidate_staff_sessions BEFORE UPDATE ON staff FOR EACH ROW EXECUTE FUNCTION invalidate_staff_sessions();

CREATE TRIGGER invalidate_user_sessions BEFORE UPDATE ON "user" FOR EACH ROW EXECUTE FUNCTION invalidate_account_sessions();

CREATE TRIGGER protect_mapped_tenant BEFORE DELETE OR UPDATE ON tenant FOR EACH ROW EXECUTE FUNCTION protect_mapped_tenant();

CREATE TRIGGER protect_wecom_tenant_mapping BEFORE INSERT OR DELETE OR UPDATE ON channel_link FOR EACH ROW EXECUTE FUNCTION protect_wecom_tenant_mapping();

-- indexes: explicit_model_indexes
CREATE INDEX IF NOT EXISTS idx_customer_tenant_owner_score ON crm_customer (tenant_id, owner_user_id, score DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_tenant_pool_score ON crm_customer (tenant_id, pool_status, score DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_lead_tenant_owner_status_id ON crm_lead (tenant_id, owner_user_id, status, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_opportunity_tenant_owner_id ON crm_opportunity (tenant_id, owner_user_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_followup_tenant_customer_timeline ON crm_followup (tenant_id, customer_id, created_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_order_tenant_customer_created ON crm_order (tenant_id, customer_id, created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_receivables_tenant_order ON crm_receivables (tenant_id, order_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_quote_tenant_customer_created ON crm_quote (tenant_id, customer_id, created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_contact_staff_corp_parent ON contact_way_staff (ext_corp_id, contact_way_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_contact_backup_corp_parent ON contact_way_backup_staff (ext_corp_id, contact_way_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_contact_schedule_corp_parent ON contact_way_schedule (ext_corp_id, contact_way_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_schedule_staff_corp_parent ON contact_way_schedule_staff (ext_corp_id, contact_way_schedule_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_quick_reply_corp_group ON quick_reply (ext_corp_id, group_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_quick_detail_corp_parent ON quick_reply_detail (ext_corp_id, quick_reply_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_welcome_corp_parent ON welcome_msg (ext_corp_id, main_welcome_msg_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_mass_staff_corp_parent ON mass_msg_staff (ext_corp_id, mass_msg_id, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_tenant_score ON crm_customer (tenant_id, score DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_tenant_shared_staffs_gin ON crm_customer USING gin (tenant_id, shared_staff_ids jsonb_path_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_contact_staff_corp_employee ON contact_way_staff (ext_corp_id, ext_staff_id, contact_way_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_contact_backup_corp_employee ON contact_way_backup_staff (ext_corp_id, ext_staff_id, contact_way_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_schedule_staff_corp_employee ON contact_way_schedule_staff (ext_corp_id, ext_staff_id, contact_way_id) WHERE deleted_at IS NULL;

-- indexes: actionable_reminders
CREATE UNIQUE INDEX IF NOT EXISTS idx_todo_tenant_event ON crm_todo (tenant_id, event_key) WHERE event_key <> '';
CREATE INDEX IF NOT EXISTS idx_todo_tenant_user_status_due ON crm_todo (tenant_id, user_id, status, due_at, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_todo_tenant_pending_source ON crm_todo (tenant_id, type, source_id) WHERE deleted_at IS NULL AND status = 'pending';
CREATE INDEX IF NOT EXISTS idx_customer_tenant_owner_due ON crm_customer (tenant_id, owner_user_id, next_followup_at, id DESC) WHERE deleted_at IS NULL AND pool_status = 0 AND is_blacklist = false AND reassign_status = 0;
CREATE INDEX IF NOT EXISTS idx_customer_tenant_due_scan ON crm_customer (tenant_id, next_followup_at, id) WHERE deleted_at IS NULL AND pool_status = 0 AND is_blacklist = false AND reassign_status = 0 AND next_followup_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_plan_tenant_due_scan ON crm_receivables_plan (tenant_id, plan_date, id) WHERE deleted_at IS NULL AND status IN ('pending', 'overdue') AND plan_date IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_followup_tenant_user_created ON crm_followup (tenant_id, user_id, created_at DESC, id DESC) WHERE deleted_at IS NULL;

-- indexes: channel_task_workflow
CREATE UNIQUE INDEX IF NOT EXISTS idx_channel_task_event ON crm_channel_task (tenant_id, dedup_key) WHERE dedup_key <> '';
CREATE UNIQUE INDEX IF NOT EXISTS idx_channel_interaction_event ON crm_channel_interaction (tenant_id, event_key) WHERE event_key <> '';
CREATE INDEX IF NOT EXISTS idx_channel_task_tenant_assignee_status ON crm_channel_task (tenant_id, assign_user_id, status, created_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_channel_task_tenant_status ON crm_channel_task (tenant_id, status, created_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_channel_task_tenant_customer_action ON crm_channel_task (tenant_id, customer_id, action, from_channel, to_channel, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_channel_task_due ON crm_channel_task (due_at, id) WHERE deleted_at IS NULL AND status = 'pending';
CREATE INDEX IF NOT EXISTS idx_channel_task_log_timeline ON crm_channel_task_log (tenant_id, task_id, created_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_channel_identity ON crm_customer (tenant_id, source, ext_corp_id, ext_customer_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_channel_link_customer_identity ON channel_link (tenant_id, channel, ext_corp_id, ext_id) WHERE deleted_at IS NULL AND entity_type = 'customer';

-- indexes: bounded_crm_reads
CREATE INDEX IF NOT EXISTS idx_followup_customer_cursor ON crm_followup (tenant_id, customer_id, (COALESCE(created_at, 'epoch'::timestamptz)) DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_activity_customer_cursor ON crm_activity_record (tenant_id, customer_id, (COALESCE(happened_at, created_at, 'epoch'::timestamptz)) DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_interaction_customer_cursor ON crm_channel_interaction (tenant_id, customer_id, (COALESCE(happened_at, created_at, 'epoch'::timestamptz)) DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_transfer_customer_cursor ON crm_transfer_log (tenant_id, customer_id, (COALESCE(created_at, 'epoch'::timestamptz)) DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_user_tenant_status_cursor ON "user" (tenant_id, status, id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_user_tenant_cursor ON "user" (tenant_id, id) WHERE deleted_at IS NULL;

-- indexes: pool_recycle_indexes
CREATE INDEX IF NOT EXISTS idx_customer_recycle_cursor ON crm_customer (tenant_id, id) WHERE deleted_at IS NULL AND pool_status = 0 AND owner_user_id IS NOT NULL AND is_locked = false AND reassign_status = 0;
CREATE INDEX IF NOT EXISTS idx_opportunity_customer_active ON crm_opportunity (tenant_id, customer_id) WHERE deleted_at IS NULL AND status NOT IN ('won', 'lost');
CREATE INDEX IF NOT EXISTS idx_pool_log_tenant_created ON crm_pool_log (tenant_id, created_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_pool_log_customer_created ON crm_pool_log (tenant_id, customer_id, created_at DESC, id DESC) WHERE deleted_at IS NULL;

-- indexes: acquisition_allocation
CREATE INDEX IF NOT EXISTS idx_allocation_execution ON crm_auto_allocation (tenant_id, priority DESC, id DESC) WHERE deleted_at IS NULL AND entity_type = 'customer' AND is_enabled = true AND execution_enabled = true;
CREATE UNIQUE INDEX IF NOT EXISTS idx_allocation_customer_once ON crm_allocation_log (tenant_id, customer_id);
CREATE INDEX IF NOT EXISTS idx_allocation_log_tenant_time ON crm_allocation_log (tenant_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_allocation_log_rule_time ON crm_allocation_log (tenant_id, rule_id, id DESC) WHERE deleted_at IS NULL;

-- indexes: customer_business_reads
CREATE INDEX IF NOT EXISTS idx_order_customer_business_cursor ON crm_order (tenant_id, customer_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_order_customer_user_business_cursor ON crm_order (tenant_id, customer_id, user_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_quote_customer_business_cursor ON crm_quote (tenant_id, customer_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_quote_customer_owner_business_cursor ON crm_quote (tenant_id, customer_id, owner_user_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_opportunity_customer_business_cursor ON crm_opportunity (tenant_id, customer_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_opportunity_customer_owner_business_cursor ON crm_opportunity (tenant_id, customer_id, owner_user_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_plan_order_business_cursor ON crm_receivables_plan (tenant_id, order_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_receipt_order_business_cursor ON crm_receivables (tenant_id, order_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_receipt_plan_effective_sum ON crm_receivables (tenant_id, order_id, plan_id) INCLUDE (amount) WHERE deleted_at IS NULL AND status = 'confirmed' AND (approve_status IS NULL OR approve_status IN ('','none','approved'));

-- indexes: receipt_requests
CREATE UNIQUE INDEX IF NOT EXISTS idx_receipt_order_request ON crm_receivables (tenant_id, order_id, client_request_id) WHERE client_request_id IS NOT NULL AND client_request_id <> '';
CREATE INDEX IF NOT EXISTS idx_plan_order_period_option ON crm_receivables_plan (tenant_id, order_id, period_no, id DESC) WHERE deleted_at IS NULL;

-- indexes: finance_workbench_reads
CREATE INDEX IF NOT EXISTS idx_receipt_tenant_number_prefix ON crm_receivables (tenant_id, lower(receivables_no) text_pattern_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_plan_tenant_calendar_scan ON crm_receivables_plan (tenant_id, plan_date, id DESC) WHERE deleted_at IS NULL AND plan_date IS NOT NULL;

-- indexes: lead_followup_workflow
CREATE INDEX IF NOT EXISTS idx_lead_tenant_due_scan ON crm_lead (tenant_id, next_followup_at, id) WHERE deleted_at IS NULL AND pool_status = 0 AND convert_customer_id IS NULL AND (status IN ('new','contacted','') OR status IS NULL) AND next_followup_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_followup_tenant_lead_cursor ON crm_followup (tenant_id, lead_id, id DESC) WHERE deleted_at IS NULL;

-- indexes: business_object_options
CREATE INDEX IF NOT EXISTS idx_customer_option_cursor ON crm_customer (tenant_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_owner_option_cursor ON crm_customer (tenant_id, owner_user_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_name_prefix ON crm_customer (tenant_id, lower(name) text_pattern_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_company_prefix ON crm_customer (tenant_id, lower(company) text_pattern_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_customer_mobile_prefix ON crm_customer (tenant_id, lower(mobile) text_pattern_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_order_option_cursor ON crm_order (tenant_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_order_user_option_cursor ON crm_order (tenant_id, user_id, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_order_title_prefix ON crm_order (tenant_id, lower(title) text_pattern_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_order_number_prefix ON crm_order (tenant_id, lower(order_no) text_pattern_ops) WHERE deleted_at IS NULL;

-- indexes: opportunity_bounded_reads
CREATE INDEX IF NOT EXISTS idx_opportunity_customer_title_prefix ON crm_opportunity (tenant_id, customer_id, lower(title) text_pattern_ops) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_opportunity_open_stage_cursor ON crm_opportunity (tenant_id, stage_id, id DESC) INCLUDE (amount, probability, expected_close_date) WHERE deleted_at IS NULL AND status = 'open';
CREATE INDEX IF NOT EXISTS idx_opportunity_open_owner_stage_cursor ON crm_opportunity (tenant_id, owner_user_id, stage_id, id DESC) INCLUDE (amount, probability, expected_close_date) WHERE deleted_at IS NULL AND status = 'open';
CREATE INDEX IF NOT EXISTS idx_opportunity_open_calendar ON crm_opportunity (tenant_id, expected_close_date, id DESC) INCLUDE (stage_id, owner_user_id, amount, probability) WHERE deleted_at IS NULL AND status = 'open';
CREATE INDEX IF NOT EXISTS idx_opportunity_open_owner_calendar ON crm_opportunity (tenant_id, owner_user_id, expected_close_date, id DESC) INCLUDE (stage_id, amount, probability) WHERE deleted_at IS NULL AND status = 'open';
