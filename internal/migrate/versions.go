package migrate

// Only a fully migrated pre-baseline database can adopt the new version marker.
// No historical SQL is needed or executed.
func completedOldSchema(versions map[string]bool) bool {
	for _, name := range []string{
		"0001_example_migration.sql",
		"0002_zhparser_fulltext.sql",
		"0003_customer_mobile_unique.sql",
		"0004_add_tenant_id_to_entity_tables.sql",
		"0005_backfill_tenant_id.sql",
		"0006_strict_tenant_id.sql",
		"0007_model_cleanup.sql",
		"0008_quote_order_link.sql",
		"0009_recycle_legacy_records.sql",
		"0010_private_contract_attachments.sql",
		"0011_explicit_model_indexes.sql",
		"0012_child_enterprise_backfill.sql",
		"0013_model_field_cleanup.sql",
		"0014_legacy_tenant_compatibility.sql",
		"0015_legacy_tenant_enforcement.sql",
		"0016_actionable_reminders.sql",
		"0017_channel_task_workflow.sql",
		"0018_bounded_crm_reads.sql",
		"0019_pool_recycle_indexes.sql",
		"0020_acquisition_allocation.sql",
		"0021_customer_business_reads.sql",
		"0022_receipt_requests.sql",
		"0023_finance_workbench_reads.sql",
		"0024_lead_followup_workflow.sql",
		"0025_business_object_options.sql",
		"0026_opportunity_bounded_reads.sql",
		"0027_wecom_multi_corp_indexes.sql",
		"0028_wecom_archive_tenants.sql",
		"0029_wecom_provider_authorization.sql",
		"0030_wecom_callback_receipts.sql",
		"0031_plan_entitlement_quotas.sql",
		"0032_crm_permission_points.sql",
		"0033_account_session_versions.sql",
		"0034_platform_permission_points.sql",
		"0035_customer_pool_kind.sql",
		"0036_pool_stage.sql",
		"0037_customer_profile.sql",
		"0038_customer_visit.sql",
		"0039_visit_discussion.sql",
		"0040_deal_target.sql",
	} {
		if !versions[name] {
			return false
		}
	}
	return true
}
