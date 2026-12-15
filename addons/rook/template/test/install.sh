#!/bin/bash

. ./scripts/common/common.sh
. ./scripts/common/yaml.sh
. ./addons/rook/template/base/install.sh

function test_rook_should_skip_rook_install() {
    assertEquals 'rook_should_skip_rook_install "1.0.4" "1.6.11"' "Rook 1.0.4 is already installed, will not upgrade to 1.6.11" "$(rook_should_skip_rook_install "1.0.4" "1.6.11")"
    assertEquals 'rook_should_skip_rook_install "1.0.4" "1.6.11"' "0" "$(rook_should_skip_rook_install "1.0.4" "1.6.11" >/dev/null; echo $?)"
    assertEquals 'rook_should_skip_rook_install "1.4.3" "1.6.11"' "Rook 1.4.3 is already installed, will not upgrade to 1.6.11" "$(rook_should_skip_rook_install "1.4.3" "1.6.11")"
    assertEquals 'rook_should_skip_rook_install "1.4.3" "1.6.11"' "0" "$(rook_should_skip_rook_install "1.4.3" "1.6.11" >/dev/null; echo $?)"
    assertEquals 'rook_should_skip_rook_install "1.5.10" "1.6.11"' "" "$(rook_should_skip_rook_install "1.5.10" "1.6.11")"
    assertEquals 'rook_should_skip_rook_install "1.5.10" "1.6.11"' "1" "$(rook_should_skip_rook_install "1.5.10" "1.6.11" >/dev/null; echo $?)"
    assertEquals 'rook_should_skip_rook_install "1.5.12" "1.5.10"' "Rook 1.5.12 is already installed, will not downgrade to 1.5.10" "$(rook_should_skip_rook_install "1.5.12" "1.5.10")"
    assertEquals 'rook_should_skip_rook_install "1.5.12" "1.5.10"' "0" "$(rook_should_skip_rook_install "1.5.12" "1.5.10" >/dev/null; echo $?)"
    assertEquals 'rook_should_skip_rook_install "1.6.11" "1.4.3"' "Rook 1.6.11 is already installed, will not downgrade to 1.4.3" "$(rook_should_skip_rook_install "1.6.11" "1.4.3")"
    assertEquals 'rook_should_skip_rook_install "1.6.11" "1.4.3"' "0" "$(rook_should_skip_rook_install "1.6.11" "1.4.3" >/dev/null; echo $?)"
}

function test_rook_should_auth_allow_insecure_global_id_reclaim() {
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim ""' "1" "$(rook_should_auth_allow_insecure_global_id_reclaim "" >/dev/null; echo $?)"
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim "16.2.0"' "0" "$(rook_should_auth_allow_insecure_global_id_reclaim "16.2.0" >/dev/null; echo $?)"
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim "16.2.1"' "1" "$(rook_should_auth_allow_insecure_global_id_reclaim "16.2.1" >/dev/null; echo $?)"
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim "15.2.10"' "0" "$(rook_should_auth_allow_insecure_global_id_reclaim "15.2.10" >/dev/null; echo $?)"
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim "15.2.11"' "1" "$(rook_should_auth_allow_insecure_global_id_reclaim "15.2.11" >/dev/null; echo $?)"
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim "14.2.19"' "0" "$(rook_should_auth_allow_insecure_global_id_reclaim "14.2.19" >/dev/null; echo $?)"
    assertEquals 'rook_should_auth_allow_insecure_global_id_reclaim "14.2.20"' "1" "$(rook_should_auth_allow_insecure_global_id_reclaim "14.2.20" >/dev/null; echo $?)"
}

function test_rook_should_ignore_mgr_module_crash() {
    assertEquals 'rook_should_ignore_mgr_module_crash "1.9.12"' "1" "$(rook_should_ignore_mgr_module_crash "1.9.12" >/dev/null; echo $?)"
    assertEquals 'rook_should_ignore_mgr_module_crash "1.19.7"' "1" "$(rook_should_ignore_mgr_module_crash "1.19.7" >/dev/null; echo $?)"
    assertEquals 'rook_should_ignore_mgr_module_crash "1.20.0"' "0" "$(rook_should_ignore_mgr_module_crash "1.20.0" >/dev/null; echo $?)"
    assertEquals 'rook_should_ignore_mgr_module_crash "1.20.11"' "0" "$(rook_should_ignore_mgr_module_crash "1.20.11" >/dev/null; echo $?)"
    assertEquals 'rook_should_ignore_mgr_module_crash "1.21.1"' "0" "$(rook_should_ignore_mgr_module_crash "1.21.1" >/dev/null; echo $?)"
}

function test_rook_disable_rook_mgr_module() {
    # kubectl prints the module names for 'get' and the patch for 'patch'
    # shellcheck disable=SC2329 # called by rook_disable_rook_mgr_module
    function kubectl() {
        if [ "$3" = "get" ]; then
            printf '%s' "$MODULE_NAMES"
            return
        fi
        echo "${*:5}"
    }

    MODULE_NAMES=""
    assertEquals "no modules list" \
        "--type=merge -p {\"spec\":{\"mgr\":{\"modules\":[{\"name\":\"rook\",\"enabled\":false}]}}}" \
        "$(rook_disable_rook_mgr_module)"

    MODULE_NAMES=$'pg_autoscaler\n'
    assertEquals "list without rook" \
        "--type=json -p [{\"op\":\"add\",\"path\":\"/spec/mgr/modules/-\",\"value\":{\"name\":\"rook\",\"enabled\":false}}]" \
        "$(rook_disable_rook_mgr_module)"

    MODULE_NAMES=$'pg_autoscaler\nrook\n'
    assertEquals "list with rook second" \
        "--type=json -p [{\"op\":\"test\",\"path\":\"/spec/mgr/modules/1/name\",\"value\":\"rook\"},{\"op\":\"add\",\"path\":\"/spec/mgr/modules/1/enabled\",\"value\":false}]" \
        "$(rook_disable_rook_mgr_module)"

    unset -f kubectl
    unset MODULE_NAMES
}

function test_rook_block_pvc_workloads() {
    # shellcheck disable=SC2329 # called by rook_block_pvc_workloads
    function kubectl() {
        case "$*" in
            "get pv "*)
                printf '%s\n' "rook-ceph.rbd.csi.ceph.com default/kotsadmdata-kotsadm-0" \
                    "rook-ceph.rbd.csi.ceph.com app/data" \
                    "rook-ceph.rbd.csi.ceph.com app/data-bare" \
                    "rook-ceph.rbd.csi.ceph.com app/job-x-scratch" \
                    "ceph.rook.io/rook-ceph old/flex-data" \
                    "rook-ceph.cephfs.csi.ceph.com velero/velero-internal-snapshots"
                ;;
            "get pods "*)
                printf '%s\n' "default|kotsadm-0|StatefulSet|kotsadm|kotsadmdata=kotsadmdata-kotsadm-0 " \
                    "app|web-5d9f-abcde|ReplicaSet|web-5d9f|tmp= data=data " \
                    "app|bare|||data=data-bare " \
                    "app|job-x|Job|job|scratch= " \
                    "app|other-0|StatefulSet|other|data=unrelated " \
                    "old|db-0|StatefulSet|db|data=flex-data " \
                    "velero|node-agent-x|DaemonSet|node-agent|scratch=velero-internal-snapshots "
                ;;
            "-n app get replicaset web-5d9f "*)
                printf '%s' "Deployment/web"
                ;;
        esac
    }

    local workloads=
    workloads="$(rook_block_pvc_workloads)"
    assertEquals "lists the owners of pods that mount RBD volumes" "app Deployment/web
app Job/job
app Pod/bare
default StatefulSet/kotsadm
old StatefulSet/db" "$workloads"
    assertEquals "leaves out kURL add-ons" "app Deployment/web
app Job/job
app Pod/bare
old StatefulSet/db" "$(rook_block_pvc_apps "$workloads")"

    unset -f kubectl
}

function test_rook_should_fail_install_kubernetes_version() {
    # shellcheck disable=SC2034
    local EKCO_VERSION=
    # shellcheck disable=SC2034
    local ROOK_VERSION KUBERNETES_TARGET_VERSION_MINOR

    ROOK_VERSION=1.21.4 KUBERNETES_TARGET_VERSION_MINOR=31
    assertEquals "Rook 1.21 on Kubernetes 1.31" "0" "$(rook_should_fail_install >/dev/null 2>&1; echo $?)"
    ROOK_VERSION=1.21.4 KUBERNETES_TARGET_VERSION_MINOR=32
    assertEquals "Rook 1.21 on Kubernetes 1.32" "1" "$(rook_should_fail_install >/dev/null 2>&1; echo $?)"
    ROOK_VERSION=1.20.11 KUBERNETES_TARGET_VERSION_MINOR=31
    assertEquals "Rook 1.20 on Kubernetes 1.31" "1" "$(rook_should_fail_install >/dev/null 2>&1; echo $?)"
}

function test_rook_render_cluster_nodes_tmpl_yaml() {
    local tmpdir=
    tmpdir="$(mktemp -d)"
    touch "$tmpdir/kustomization.yaml"
    # shellcheck disable=SC2034
    local KUBERNETES_TARGET_VERSION_MINOR=27
    local nodes="- name: node1
  devices:
    - name: sda
- name: node2
  devices:
    - name: sda"
    rook_render_cluster_nodes_tmpl_yaml "$nodes" "addons/rook/template/base/cluster" "$tmpdir"
    assertEquals "should print rook nodes with proper indentation" "$(cat "$tmpdir/patches/cluster-nodes.yaml")" "---
apiVersion: ceph.rook.io/v1
kind: CephCluster
metadata:
  name: rook-ceph
  namespace: rook-ceph
spec:
  storage:
    useAllNodes: false
    useAllDevices: false
    nodes:
      - name: node1
        devices:
          - name: sda
      - name: node2
        devices:
          - name: sda"
    rm -rf "$tmpdir"
}

. shunit2
