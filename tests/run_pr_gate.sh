#!/usr/bin/env bash
# tests/run_pr_gate.sh — Fast PR gate for AWS OS Core completeness (PR #20).
# Does NOT invoke tests/run_all.sh.
# Never contacts a real DP, never modifies/uploads production R2.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

START_TS="$(date +%s)"
FAIL=0

PR_GATE_SCHEDULED=0
PR_GATE_RAN=0
PR_GATE_PASSED=0
PR_GATE_FAILED=0
PR_GATE_SKIPPED=0

AWS_FIELD_REGRESSION_GATE=FAIL
PRODUCTION_LIFECYCLE_ROUNDTRIP=FAIL
CLIENT_FINALIZATION_INTEGRATION=FAIL

run_step() {
  local name="$1"
  shift
  PR_GATE_SCHEDULED=$((PR_GATE_SCHEDULED + 1))
  echo "======== PR_GATE: ${name} ========"
  set +e
  "$@"
  local rc=$?
  set -e
  PR_GATE_RAN=$((PR_GATE_RAN + 1))
  if [[ "$rc" -eq 0 ]]; then
    PR_GATE_PASSED=$((PR_GATE_PASSED + 1))
    echo "OK ${name}"
    case "$name" in
      aws_field_fix) AWS_FIELD_REGRESSION_GATE=PASS ;;
      production_lifecycle_roundtrip) PRODUCTION_LIFECYCLE_ROUNDTRIP=PASS ;;
      client_finalization_integration) CLIENT_FINALIZATION_INTEGRATION=PASS ;;
    esac
    return 0
  fi
  PR_GATE_FAILED=$((PR_GATE_FAILED + 1))
  FAIL=1
  echo "FAIL ${name} (exit=${rc})"
  case "$name" in
    aws_field_fix) AWS_FIELD_REGRESSION_GATE=FAIL ;;
    production_lifecycle_roundtrip) PRODUCTION_LIFECYCLE_ROUNDTRIP=FAIL ;;
    client_finalization_integration) CLIENT_FINALIZATION_INTEGRATION=FAIL ;;
  esac
  return 0
}

# Immediately-required syntax / fixture checks
run_step "bash_n_roundtrip" bash -n tests/test_os_core_r2_roundtrip_integration.sh
run_step "bash_n_client_finalization" bash -n tests/test_client_finalization_local_fs_integration.sh
run_step "bash_n_run_pr_gate" bash -n tests/run_pr_gate.sh
run_step "bash_n_engineering_state_backup" bash -n scripts/engineering-state-backup.sh tests/test_engineering_state_backup.sh
run_step "bash_n_phase1_retry_resume" bash -n tests/test_phase1_retry_resume_regression.sh
run_step "bash_n_orphan_cleanup" bash -n tests/test_run_all_orphan_cleanup.sh
run_step "run_all_orphan_cleanup" bash tests/test_run_all_orphan_cleanup.sh
run_step "engineering_state_backup" bash tests/test_engineering_state_backup.sh
run_step "phase2_detached_handoff_identity" bash tests/test_phase2_detached_handoff_identity.sh
run_step "phase2_legacy_product_transition" bash tests/test_phase2_legacy_product_transition.sh
run_step "phase2_aella_login_shell" bash tests/test_phase2_login_shell_normalization.sh
run_step "phase2_shell_recovery_skew" python3 tests/test_phase2_shell_recovery_skew.py
run_step "phase2_bounded_diagnostics" python3 tests/test_phase2_bounded_diagnostics.py
run_step "phase2_download_proxy" python3 tests/test_phase2_download_proxy.py
run_step "phase2_progress_helper_publication" python3 tests/test_phase2_progress_helper_publication.py
run_step "phase2_audit_minimal" python3 tests/test_phase2_audit_minimal.py
run_step "phase2_phase1_shell_provenance" python3 tests/test_phase2_phase1_shell_provenance.py
run_step "phase2_legacy_stage_contract" bash tests/test_phase2_legacy_stage_contract.sh
run_step "phase2_product_replacement" python3 tests/test_phase2_product_replacement.py
run_step "phase2_product_transition_hook" bash tests/test_phase2_product_transition_hook.sh
run_step "phase2_prerequisite_builder" python3 tests/test_phase2_ubuntu_prerequisites.py
run_step "phase2_noble_index_bootstrap" python3 tests/test_phase2_prereq_noble_bootstrap.py
run_step "phase2_ssl_companion_sealed_refresh" python3 tests/test_phase2_ssl_companion_refresh.py
run_step "phase2_prerequisite_transaction" python3 tests/test_phase2_prereq_transaction.py
run_step "phase2_libssl_recovery" python3 tests/test_phase2_libssl_recovery.py
run_step "phase2_prerequisite_versions" bash tests/test_phase2_prereq_version_aware.sh
run_step "phase2_prerequisite_exit_codes" bash tests/test_phase2_prereq_dpkg_rc.sh
run_step "phase2_prerequisite_worker_contract" bash tests/test_phase2_prereq_worker_contract.sh
run_step "bringup_progress_status" python3 tests/test_bringup_progress_status.py
run_step "phase2_fresh_package_completion" bash tests/test_bringup_lifecycle_run_contract.sh
run_step "python_compile_fixture" python3 -m py_compile tests/lib/build_tiny_os_core_lifecycle_fixture.py
run_step "python_compile_os_core" python3 -m py_compile scripts/lib/os_core_package.py
run_step "python_compile_field_fix" python3 -m py_compile tests/test_aws_os_core_completeness_field_fix.py
run_step "python_compile_cross_hop" python3 -m py_compile tests/test_cross_hop_shared_package.py

# Permanent audit regressions: lifecycle ownership, public config/prompt flow,
# recovery exclusion, and all-hop evidence/reentry boundaries (hermetic only).
run_step "audit99_boundary_regressions" python3 -m unittest \
  tests.test_audit99_lifecycle tests.test_audit99_phase1 tests.test_audit99_operator
run_step "owner_notification_exact_line" python3 -m unittest tests.test_owner_notification_exact_line
# Preserve both open PRs: Phase 2 SIGPIPE and Python startup/four-hop monitor fixes.
run_step "phase2_cluster_status_sigpipe" bash tests/test_phase2_validate_cluster_eof_closure.sh
run_step "verified_audit_safety" bash tests/test_verified_audit_safety.sh
run_step "aud05_06_07_regression" bash tests/test_audit_05_06_07_regression.sh
run_step "consolidated_audit_behaviors" bash tests/test_consolidated_audit_behaviors.sh
run_step "field_e2e_document_contract" python3 tests/test_field_e2e_document_contract.py
run_step "selective_mirror_hermetic_classes" python3 -m unittest -q tests.test_selective_mirror.SelectivePlanTests tests.test_selective_mirror.SelectiveComponentPathTests
run_step "audit_phase2_ntp_long_status" bash tests/test_phase2_ntp_pipefail_large_output.sh
run_step "audit_preflight_json_large" bash tests/test_dp_preflight_internal_json_pipefail.sh
run_step "audit_host_pin_large" bash tests/test_client_mirror_pin_large_payload.sh
run_step "audit_host_pin_literal_boundary" bash tests/test_client_mirror_pin_gates.sh
run_step "audit_host_pin_curl_sources" bash tests/test_postmerge_hostpin_curl_source.sh
run_step "audit_host_pin_embedded_sources" bash tests/test_postmerge_hostpin_embedded_origin.sh
run_step "audit_mirror_private_key_tree" bash tests/test_mirror_client_private_key_scan_pipefail.sh
run_step "audit_mirror_full_mode_private_scan" bash tests/test_mirror_prereq_private_scan_pipefail.sh
run_step "audit_os_artifact_private_scan" bash tests/test_os_artifact_secret_scan_pipefail.sh
run_step "audit_os_orphan_log_scan" bash tests/test_os_orphan_log_scan_pipefail.sh
run_step "audit_os_python_inventory_report" bash tests/test_os_python_inventory_report_pipefail.sh
run_step "audit_phase1_ntp_long_output" bash tests/test_os_ntp_large_output_pipefail.sh
run_step "audit_critical_os_hold_long_output" bash tests/test_os_critical_holds_pipefail.sh
run_step "audit_migration_dirty_git_guard" bash tests/test_migrate_git_guard_pipefail.sh
run_step "audit_local_signing_large" bash tests/test_per_mirror_local_signing.sh
run_step "xenial_bionic_early_sitecustomize" python3 -m unittest tests.test_xenial_bionic_upgrader_env_order
run_step "offline_progress_complete_lines" python3 -m unittest tests.test_offline_progress_log_lines
run_step "menu7_cached_open_fixture" bash tests/test_menu7_cached_open.sh
run_step "login_shell_partial_rollback" bash tests/test_login_shell_partial_rollback.sh
run_step "phase1_retry_resume" bash tests/test_phase1_retry_resume_regression.sh
run_step "legacy_reconciliation" bash tests/test_xenial_legacy_state_reconciliation.sh
run_step "package_transition_evidence" bash tests/test_xenial_package_transition_evidence.sh
run_step "hop_reconciliation_meta" bash tests/test_hop_reconciliation_meta.sh

# Core PR #20 gates (authoritative)
run_step "aws_field_fix" \
  python3 -m unittest tests.test_aws_os_core_completeness_field_fix

run_step "cross_hop_shared_package" \
  python3 -m unittest tests.test_cross_hop_shared_package

run_step "production_lifecycle_roundtrip" \
  bash tests/test_os_core_r2_roundtrip_integration.sh

run_step "client_finalization_integration" \
  bash tests/test_client_finalization_local_fs_integration.sh

END_TS="$(date +%s)"
PR_GATE_DURATION_SECONDS=$((END_TS - START_TS))

echo "======== PR_GATE summary ========"
echo "PR_GATE_SCHEDULED=${PR_GATE_SCHEDULED}"
echo "PR_GATE_RAN=${PR_GATE_RAN}"
echo "PR_GATE_PASSED=${PR_GATE_PASSED}"
echo "PR_GATE_FAILED=${PR_GATE_FAILED}"
echo "PR_GATE_SKIPPED=${PR_GATE_SKIPPED}"
echo "AWS_FIELD_REGRESSION_GATE=${AWS_FIELD_REGRESSION_GATE}"
echo "PRODUCTION_LIFECYCLE_ROUNDTRIP=${PRODUCTION_LIFECYCLE_ROUNDTRIP}"
echo "CLIENT_FINALIZATION_INTEGRATION=${CLIENT_FINALIZATION_INTEGRATION}"
echo "PR_GATE_DURATION_SECONDS=${PR_GATE_DURATION_SECONDS}"

if [[ "$FAIL" -eq 0 && "$PR_GATE_FAILED" -eq 0 && "$PR_GATE_RAN" -eq "$PR_GATE_SCHEDULED" ]]; then
  echo "PR_GATE_RESULT=PASS"
  exit 0
fi
echo "PR_GATE_RESULT=FAIL"
exit 1
