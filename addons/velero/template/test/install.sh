#!/bin/bash

. ./scripts/common/common.sh
. ./addons/velero/template/base/install.tmpl.sh

# velero_should_wait_for_node_agent_daemonset gates the sc-139656 node-agent wait: it must
# only run when restic/node-agent is enabled, Velero is using the Local Volume Provider
# (Internal Storage, Host Path, or NFS), and the node-agent daemonset actually exists.
#
# kubectl is mocked per test to answer by resource kind so velero_using_local_volume_provider
# (which reads the default BackupStorageLocation and the velero-internal-snapshots PVC) can
# be exercised precisely instead of via a blanket always-succeeds stub.

function test_velero_should_wait_for_node_agent_daemonset_internal_storage() {
    local VELERO_NAMESPACE="velero"
    # shellcheck disable=SC2034
    local VELERO_DISABLE_RESTIC=""
    kubectl() {
        case "$*" in
            *"backupstoragelocation default"*)
                return 1
                ;;
            *"pvc velero-internal-snapshots"*)
                return 0
                ;;
            *"daemonset node-agent"*)
                return 0
                ;;
            *)
                return 1
                ;;
        esac
    }
    assertEquals "waits when restic enabled and using the Internal Storage (PVC-backed) destination" "0" \
        "$(velero_should_wait_for_node_agent_daemonset >/dev/null; echo $?)"
}

function test_velero_should_wait_for_node_agent_daemonset_host_path() {
    local VELERO_NAMESPACE="velero"
    # shellcheck disable=SC2034
    local VELERO_DISABLE_RESTIC=""
    kubectl() {
        case "$*" in
            *"get backupstoragelocation default -o jsonpath"*)
                echo "replicated.com/hostpath"
                return 0
                ;;
            *"backupstoragelocation default"*)
                return 0
                ;;
            *"pvc velero-internal-snapshots"*)
                return 1
                ;;
            *"daemonset node-agent"*)
                return 0
                ;;
            *)
                return 1
                ;;
        esac
    }
    assertEquals "waits when restic enabled and using the Host Path destination (sc-139656)" "0" \
        "$(velero_should_wait_for_node_agent_daemonset >/dev/null; echo $?)"
}

function test_velero_should_wait_for_node_agent_daemonset_nfs() {
    local VELERO_NAMESPACE="velero"
    # shellcheck disable=SC2034
    local VELERO_DISABLE_RESTIC=""
    kubectl() {
        case "$*" in
            *"get backupstoragelocation default -o jsonpath"*)
                echo "replicated.com/nfs"
                return 0
                ;;
            *"backupstoragelocation default"*)
                return 0
                ;;
            *"pvc velero-internal-snapshots"*)
                return 1
                ;;
            *"daemonset node-agent"*)
                return 0
                ;;
            *)
                return 1
                ;;
        esac
    }
    assertEquals "waits when restic enabled and using the NFS destination (sc-139656)" "0" \
        "$(velero_should_wait_for_node_agent_daemonset >/dev/null; echo $?)"
}

function test_velero_should_wait_for_node_agent_daemonset_restic_disabled() {
    local VELERO_NAMESPACE="velero"
    # shellcheck disable=SC2034
    local VELERO_DISABLE_RESTIC="1"
    kubectl() {
        return 0
    }
    assertEquals "does not wait when restic/node-agent is disabled" "1" \
        "$(velero_should_wait_for_node_agent_daemonset >/dev/null; echo $?)"
}

function test_velero_should_wait_for_node_agent_daemonset_not_using_local_volume_provider() {
    local VELERO_NAMESPACE="velero"
    # shellcheck disable=SC2034
    local VELERO_DISABLE_RESTIC=""
    kubectl() {
        case "$*" in
            *"get backupstoragelocation default -o jsonpath"*)
                echo "aws"
                return 0
                ;;
            *"backupstoragelocation default"*)
                return 0
                ;;
            *"pvc velero-internal-snapshots"*)
                return 1
                ;;
            *"daemonset node-agent"*)
                return 0
                ;;
            *)
                return 1
                ;;
        esac
    }
    assertEquals "does not wait for a default (non-LVP, object store) velero install" "1" \
        "$(velero_should_wait_for_node_agent_daemonset >/dev/null; echo $?)"
}

function test_velero_should_wait_for_node_agent_daemonset_no_daemonset() {
    local VELERO_NAMESPACE="velero"
    # shellcheck disable=SC2034
    local VELERO_DISABLE_RESTIC=""
    kubectl() {
        case "$*" in
            *"backupstoragelocation default"*)
                return 1
                ;;
            *"pvc velero-internal-snapshots"*)
                return 0
                ;;
            *"daemonset node-agent"*)
                return 1
                ;;
            *)
                return 1
                ;;
        esac
    }
    assertEquals "does not wait when the node-agent daemonset does not exist" "1" \
        "$(velero_should_wait_for_node_agent_daemonset >/dev/null; echo $?)"
}

# velero_print_lvp_migration_next_steps prints the next step after the Local Volume Provider
# migration: where the old snapshot data was kept and how to keep snapshots off the cluster.
function test_velero_print_lvp_migration_next_steps_not_migrated() {
    unset VELERO_LVP_MIGRATED VELERO_LVP_OLD_DESTINATION VELERO_LVP_OLD_DATA_LOCATION VELERO_LVP_BACKUP_DIR
    assertEquals "prints nothing when no migration ran" "" "$(velero_print_lvp_migration_next_steps 2>&1)"
}

function test_velero_print_lvp_migration_next_steps_nfs() {
    VELERO_LVP_MIGRATED=1
    VELERO_LVP_OLD_DESTINATION="Network File System (NFS)"
    VELERO_LVP_OLD_DATA_LOCATION="nfs.example.com:/exports/snapshots"
    VELERO_LVP_BACKUP_DIR="/root/kurl/kustomize/velero/lvp-migration-backup"
    local out
    out=$(velero_print_lvp_migration_next_steps 2>&1)
    assertContains "names the old destination" "$out" "instead of the Network File System (NFS) destination"
    assertContains "says where the old data was kept" "$out" "nfs.example.com:/exports/snapshots"
    assertContains "says where the old config was saved" "$out" "/root/kurl/kustomize/velero/lvp-migration-backup"
    assertContains "points at an external S3-compatible store" "$out" "external S3-compatible object store under Snapshots settings"
    unset VELERO_LVP_MIGRATED VELERO_LVP_OLD_DESTINATION VELERO_LVP_OLD_DATA_LOCATION VELERO_LVP_BACKUP_DIR
}

. shunit2
