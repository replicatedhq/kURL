# shellcheck disable=SC2148

function rook_pre_init() {
    local current_version
    current_version="$(rook_version)"

    export SKIP_ROOK_INSTALL
    if rook_should_skip_rook_install "$current_version" "$ROOK_VERSION" ; then
        SKIP_ROOK_INSTALL=1

        # If we do not upgrade Rook then the previous Rook version 1.0.4 is not compatible with Kubernetes 1.20+
        if [ "$KUBERNETES_TARGET_VERSION_MINOR" -ge 20 ] && [ "$current_version" = "1.0.4" ]; then
            export KUBERNETES_UPGRADE=0
            export KUBERNETES_VERSION
            KUBERNETES_VERSION=$(kubectl get nodes --sort-by='{.status.nodeInfo.kubeletVersion}' -o=jsonpath='{.items[0].status.nodeInfo.kubeletVersion}' | sed 's/^v*//')
            parse_kubernetes_target_version
            # There's no guarantee the packages from this version of Kubernetes are still available
            export SKIP_KUBERNETES_HOST=1
        fi
    fi

    if [ "${ROOK_BYPASS_UPGRADE_WARNING}" != "1" ]; then
        if [ "$SKIP_ROOK_INSTALL" != "1" ] && [ -n "$current_version" ] && [ "$current_version" != "$ROOK_VERSION" ]; then
            logWarn "WARNING: This installer will upgrade Rook to version ${ROOK_VERSION}."
            logWarn "Upgrading a Rook cluster is not without risk, including data loss."
            logWarn "The Rook cluster's storage may be unavailable for short periods during the upgrade process."
            log ""
            log "Would you like to continue? "
            if ! confirmN ; then
                logWarn "Will not upgrade rook-ceph cluster"
                SKIP_ROOK_INSTALL=1
            fi
        fi
    fi

    # check Rook prerequisites
    if rook_should_fail_install; then
        bail "Rook ${ROOK_VERSION} will not be installed due to failed preflight checks."
    fi

    # ignore a value from the environment
    ROOK_STOP_ADDONS=
    if [ "$SKIP_ROOK_INSTALL" != "1" ] && rook_upgrade_pending "$current_version" ; then
        rook_maybe_ask_to_stop_apps
    fi

    rook_prompt_migrate_from_longhorn

    rook_lvm2

    rook_modprobe_rbd
}

function rook_post_init() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}"

    # apply Prometheus ServiceMonitor CR and Ceph Grafana dashboard
    if [ -n "$PROMETHEUS_VERSION" ]; then
        echo "Rook Post-init: Installing Prometheus ServiceMonitor and Ceph Grafana Dashboard"
        kubectl -n monitoring apply -k "$src/monitoring/"
    fi

    if [ "$ROOK_DID_DISABLE_EKCO_OPERATOR" = "1" ]; then
        rook_enable_ekco_operator
    fi

    rook_restore_addons
    if [ -n "${ROOK_STOPPED_APPS:-}" ]; then
        logWarn "The Rook upgrade is complete. Start these workloads again if you stopped them:"
        echo "$ROOK_STOPPED_APPS" | sed 's/^/    /'
    fi
}

ROOK_CEPH_IMAGE=
ROOK_DID_DISABLE_EKCO_OPERATOR=0
function rook() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}"
    export ROOK_CEPH_IMAGE="docker.io/kurlsh/ceph:v20.2.4"

    if [ "$SKIP_ROOK_INSTALL" = "1" ]; then
        local version
        version=$(rook_version)
        echo "Rook $version is already installed, will not upgrade to ${ROOK_VERSION}"
        rook_object_store_output
        return 0
    fi

    rook_maybe_stop_addons

    # Disable EKCO updates
    # Disallow the EKCO operator from updating Rook custom resources during a Rook upgrade
    rook_disable_ekco_operator
    ROOK_DID_DISABLE_EKCO_OPERATOR=1

    # delete old clusterrolebinding
    # see issue https://github.com/rook/rook/issues/6448
    kubectl delete --ignore-not-found clusterrolebinding rook-ceph-system-psp-users

    # removed flex driver in v1.8.0
    # https://github.com/rook/rook/pull/8799
    kubectl delete --ignore-not-found crd volumes.rook.io

    rook_operator_crds_deploy
    rook_operator_deploy
    rook_set_ceph_pool_replicas
    rook_ready_spinner # creating the cluster before the operator is ready fails
    rook_csi_drivers_deploy

    if [ -n "$ROOK_MINIMUM_NODE_COUNT" ] && [ "$ROOK_MINIMUM_NODE_COUNT" -gt "1" ]; then
        # check if there is already a CephCluster - if there is, this code should manage it
        if ! kubectl get cephcluster -n rook-ceph rook-ceph >/dev/null 2>&1; then
            log "Rook minimumNodeCount parameter set to ${ROOK_MINIMUM_NODE_COUNT}. Ceph Cluster will be managed by EKCO."
            # The Rook 1.19 CSI RBAC is not removed here. The CSI pods have not moved to the new
            # ServiceAccounts yet, so the next run that manages the CephCluster removes it.
            return 0 # do not create a ceph cluster if it should instead be managed by ekco
        fi
    fi

    rook_cluster_deploy
    # start the add-ons before later add-ons check them. A multi-minor upgrade does it after its last step.
    if [ "${ROOK_UPGRADE_STEPPING:-}" != "1" ]; then
        rook_restore_addons
    fi

    rook_dashboard_ready_spinner
    export CEPH_DASHBOARD_URL=http://rook-ceph-mgr-dashboard.rook-ceph.svc.cluster.local:7000
    # Ceph v13+ requires login. Rook 1.0+ creates a secret in the rook-ceph namespace.
    local cephDashboardPassword
    cephDashboardPassword=$(kubectl -n rook-ceph get secret rook-ceph-dashboard-password -o jsonpath="{['data']['password']}" | base64 --decode)
    if [ -n "$cephDashboardPassword" ]; then
        export CEPH_DASHBOARD_USER=admin
        export CEPH_DASHBOARD_PASSWORD="$cephDashboardPassword"
    fi

    if ! kubectl -n rook-ceph get pod -l app=rook-ceph-rgw -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q Running ; then
        printf "\n\n%bRook Ceph 1.4+ requires a secondary, unformatted block device attached to the host.%b\n" "$GREEN" "$NC"
        printf "%bIf you are stuck waiting at this step for more than two minutes, you are either missing the device or it is already formatted.%b\n" "$GREEN" "$NC"
        printf "\t%b * If it is missing, attach it now and it will be picked up; or CTRL+C, attach, and re-start the installer%b\n" "$GREEN" "$NC"
        printf "\t%b * If the disk is attached, try wiping it using the recommended zap procedure: https://rook.io/docs/rook/v1.10/Storage-Configuration/ceph-teardown/?h=zap#zapping-devices%b\n\n" "$GREEN" "$NC"
    fi

    printf "checking for attached secondary block device (awaiting rook-ceph RGW pod)\n"
    spinnerPodRunning rook-ceph rook-ceph-rgw-rook-ceph-store
    kubectl -n rook-ceph apply -f "$src/cluster/object-user.yaml"
    rook_object_store_output

    echo "Awaiting rook-ceph object store health"
    if ! spinner_until 120 rook_rgw_is_healthy ; then
        bail "Failed to detect healthy rook-ceph object store"
    fi

    # migrate from Longhorn storage if applicable
    rook_maybe_migrate_from_longhorn

    # wait for all pods in the rook-ceph namespace to rollout
    log "Awaiting Rook rollout in rook-ceph namespace"
    rook_maybe_wait_for_rollout

    rook_csi_cleanup_legacy_rbac
}

function rook_join() {
    rook_lvm2
}

function rook_operator_crds_deploy() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}"
    local dst="${DIR}/kustomize/rook"

    mkdir -p "${dst}"
    cp "$src/crds.yaml" "$dst/crds.yaml"

    # Apply CRDs with server-side apply to avoid the error "metadata.annotations: Too long"
    # and to handle both new and existing CRDs in a single command
    kubectl apply --server-side --force-conflicts -f "$dst/crds.yaml"
}

function rook_operator_deploy() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}/operator"
    local dst="${DIR}/kustomize/rook/operator"

    mkdir -p "${DIR}/kustomize/rook"
    rm -rf "$dst"
    cp -r "$src" "$dst"

    if [ "$ROOK_HOSTPATH_REQUIRES_PRIVILEGED" = "1" ]; then
        insert_patches_strategic_merge "$dst/kustomization.yaml" patches/deployment-privileged.yaml
    fi

    if [ "$KUBERNETES_TARGET_VERSION_MINOR" -lt "17" ]; then
        bail "Kubernetes versions less than 1.17 unsupported"
    fi
    if [ "$IPV6_ONLY" = "1" ]; then
        sed -i "/\[global\].*/a\    ms bind ipv6 = true" "$dst/configmap-rook-config-override.yaml"
        sed -i "/\[global\].*/a\    ms bind ipv4 = false" "$dst/configmap-rook-config-override.yaml"
    fi

    # upgrade first before applying auth_allow_insecure_global_id_reclaim policy
    rook_maybe_auth_allow_insecure_global_id_reclaim

    # disable bluefs_buffered_io for rook ge 1.8.x
    # See:
    #   - https://github.com/rook/rook/issues/10160#issuecomment-1168303067
    #   - https://tracker.ceph.com/issues/54019
    rook_maybe_bluefs_buffered_io

    # apply CRDs separately with replace or create to avoid the error "metadata.annotations: Too long"
    for crd in "$dst"/*-crd.yaml; do
        if [ -f "$crd" ]; then
            local basename_crd
            basename_crd=$(basename "$crd")
            sed -i "/^- $basename_crd$/d" "$dst/kustomization.yaml"
            if ! kubectl replace -f "$crd" 2>/dev/null; then
                kubectl create -f "$crd"
            fi
        fi
    done

    kubectl -n rook-ceph apply -k "$dst/"
}

# rook_csi_drivers_deploy applies the CSI OperatorConfig, Driver CRs and driver RBAC. Rook 1.20+
# no longer creates them, so the add-on ships them in csi/. Older add-on versions have no csi/.
function rook_csi_drivers_deploy() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}/csi"
    local dst="${DIR}/kustomize/rook/csi"

    if [ ! -d "$src" ]; then
        return 0
    fi

    mkdir -p "${DIR}/kustomize/rook"
    rm -rf "$dst"
    cp -r "$src" "$dst"

    # rook_operator_deploy creates these CRDs just before, so wait until the API server serves them
    if ! kubectl wait --for condition=established --timeout=120s crd/drivers.csi.ceph.io crd/operatorconfigs.csi.ceph.io ; then
        bail "Timed out waiting for the ceph-csi-operator CRDs to be established"
    fi

    # On upgrade, the outgoing Rook operator can write its own CSI image set back over the one just
    # applied, so apply it again now that the new operator has rolled out
    kubectl -n rook-ceph apply -f "${DIR}/kustomize/rook/operator/configmap.yaml"

    kubectl -n rook-ceph apply -k "$dst/"
}

# rook_ceph_has_cephx_cve_fix succeeds when the Ceph version has the CVE-2025-30156 fix (v19.2.6+
# or v20.2.4+). Those versions report AUTH_INSECURE_SERVICE_* health errors until the daemon CephX
# keys are rotated.
function rook_ceph_has_cephx_cve_fix() {
    local ceph_major='' ceph_minor='' ceph_patch=''
    semverParse "$1"
    ceph_major="${major:-0}"
    ceph_minor="${minor:-0}"
    ceph_patch="${patch:-0}"

    if [ "$ceph_major" -ge 21 ]; then
        return 0
    fi
    if [ "$ceph_major" -eq 20 ]; then
        [ "$ceph_minor" -gt 2 ] || { [ "$ceph_minor" -eq 2 ] && [ "$ceph_patch" -ge 4 ]; }
        return
    fi
    if [ "$ceph_major" -eq 19 ]; then
        [ "$ceph_minor" -gt 2 ] || { [ "$ceph_minor" -eq 2 ] && [ "$ceph_patch" -ge 6 ]; }
        return
    fi
    return 1
}

# rook_daemon_keys_rotated succeeds once Rook reports the admin, mon, mgr and OSD CephX keys, and
# the MDS and RGW keys of every CephFilesystem and CephObjectStore, at generation 2 or later.
function rook_daemon_keys_rotated() {
    local generations=
    generations="$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.cephx.admin.keyGeneration} {.status.cephx.mon.keyGeneration} {.status.cephx.mgr.keyGeneration} {.status.cephx.osd.keyGeneration}')" || return 1
    local generation=
    local count=0
    for generation in $generations; do
        [ "$generation" -ge 2 ] || return 1
        count=$((count+1))
    done
    [ "$count" -eq 4 ] || return 1

    # Rook rotates the MDS and RGW keys after the CephCluster keys, using the same CephCluster
    # setting. An object with no generation in its status has not been rotated yet.
    local objects=
    objects="$(kubectl -n rook-ceph get cephfilesystems.ceph.rook.io,cephobjectstores.ceph.rook.io -o jsonpath='{range .items[*]}{.metadata.name}={.status.cephx.daemon.keyGeneration}{"\n"}{end}')" || return 1
    local object=
    while read -r object; do
        [ -n "$object" ] || continue
        generation="${object#*=}"
        { [ -n "$generation" ] && [ "$generation" -ge 2 ]; } || return 1
    done <<< "$objects"
}

# rook_daemon_key_rotation_pending succeeds when the CephCluster asks for daemon key generation 2 or
# later and Rook has not finished rotating the keys yet.
function rook_daemon_key_rotation_pending() {
    local desired=
    desired="$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.spec.security.cephx.daemon.keyGeneration}')" || return 1
    [ "${desired:-0}" -ge 2 ] || return 1
    ! rook_daemon_keys_rotated
}

# rook_wait_for_daemon_key_rotation waits for Rook to finish rotating the daemon CephX keys, then
# restarts the toolbox. The toolbox only picks up the rotated admin keyring after a delay, and
# 'kurl rook wait-for-health' runs ceph commands in it.
function rook_wait_for_daemon_key_rotation() {
    log "Awaiting Ceph daemon CephX key rotation"
    if ! spinner_until 1200 rook_daemon_keys_rotated ; then
        kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.cephx}' || true
        bail "Timed out waiting for Rook to rotate the Ceph daemon CephX keys"
    fi

    # Failed and Succeeded pods, such as evicted ones, are not deleted by the rollout, so leave them out
    local old_toolbox_pods=
    old_toolbox_pods="$(kubectl -n rook-ceph get pods -l app=rook-ceph-tools --field-selector=status.phase!=Failed,status.phase!=Succeeded -o name)" \
        || bail "Unable to list the rook-ceph-tools pods"
    kubectl -n rook-ceph rollout restart deployment/rook-ceph-tools
    if ! kubectl -n rook-ceph rollout status deployment/rook-ceph-tools --timeout=300s ; then
        bail "Timed out waiting for the rook-ceph-tools deployment to restart"
    fi
    # 'kubectl exec deploy/rook-ceph-tools' can pick an old pod while it terminates, and that pod
    # still has the old admin keyring. A pod stuck terminating, for example on a NotReady node, should
    # not stop the upgrade; the health check after this fails if the toolbox still uses the old keyring.
    if [ -n "$old_toolbox_pods" ]; then
        # shellcheck disable=SC2086 # one argument per pod
        if ! kubectl -n rook-ceph wait --for=delete --timeout=300s $old_toolbox_pods ; then
            logWarn "Timed out waiting for the old rook-ceph-tools pods to terminate"
        fi
    fi
}

# rook_csi_cleanup_legacy_rbac deletes the CSI ServiceAccounts and RBAC that Rook 1.19 created and
# Rook 1.20+ no longer uses. It runs only once no pod in rook-ceph runs as one of the old
# ServiceAccounts, so the CSI pods must have rolled onto the new ones first. It keeps the
# ceph-csi-controller-manager ServiceAccount. Rook 1.20+ runs the ceph-csi-operator as ceph-csi, but
# the operator Deployment still has that name and a chart change could bring the ServiceAccount back.
function rook_csi_cleanup_legacy_rbac() {
    if [ ! -d "${DIR}/addons/rook/${ROOK_VERSION}/csi" ]; then
        return 0
    fi

    local legacy_sas=(
        ceph-csi-cephfs-ctrlplugin-sa ceph-csi-cephfs-nodeplugin-sa
        ceph-csi-nfs-ctrlplugin-sa ceph-csi-nfs-nodeplugin-sa ceph-csi-nvmeof-ctrlplugin-sa
        ceph-csi-nvmeof-nodeplugin-sa ceph-csi-rbd-ctrlplugin-sa ceph-csi-rbd-nodeplugin-sa
        rook-csi-cephfs-plugin-sa rook-csi-cephfs-provisioner-sa rook-csi-rbd-plugin-sa
        rook-csi-rbd-provisioner-sa
    )

    local pod_sas=
    if ! pod_sas="$(kubectl -n rook-ceph get pods -o jsonpath='{range .items[*]}{.spec.serviceAccountName}{"\n"}{end}')" ; then
        logWarn "Unable to list rook-ceph pods, not removing the Rook 1.19 CSI ServiceAccounts and RBAC"
        return 0
    fi
    local sa=
    for sa in "${legacy_sas[@]}"; do
        if echo "$pod_sas" | grep -qxF "$sa" ; then
            logWarn "Pods in rook-ceph still run as ServiceAccount $sa, not removing the Rook 1.19 CSI ServiceAccounts and RBAC"
            return 0
        fi
    done

    local driver=
    for driver in cephfs nfs nvmeof rbd; do
        kubectl delete --ignore-not-found clusterrolebinding "ceph-csi-${driver}-ctrlplugin-crb" "ceph-csi-${driver}-nodeplugin-crb"
        kubectl delete --ignore-not-found clusterrole "ceph-csi-${driver}-ctrlplugin-cr" "ceph-csi-${driver}-nodeplugin-cr"
        kubectl -n rook-ceph delete --ignore-not-found rolebinding "ceph-csi-${driver}-ctrlplugin-rb" "ceph-csi-${driver}-nodeplugin-rb"
        kubectl -n rook-ceph delete --ignore-not-found role "ceph-csi-${driver}-ctrlplugin-r" "ceph-csi-${driver}-nodeplugin-r"
    done
    kubectl delete --ignore-not-found clusterrolebinding cephfs-csi-nodeplugin-role cephfs-csi-provisioner-role rbd-csi-nodeplugin rbd-csi-provisioner-role
    kubectl delete --ignore-not-found clusterrole cephfs-csi-nodeplugin cephfs-external-provisioner-runner rbd-csi-nodeplugin rbd-external-provisioner-runner
    kubectl -n rook-ceph delete --ignore-not-found rolebinding cephfs-csi-provisioner-role-cfg rbd-csi-provisioner-role-cfg
    kubectl -n rook-ceph delete --ignore-not-found role cephfs-external-provisioner-cfg rbd-external-provisioner-cfg
    kubectl -n rook-ceph delete --ignore-not-found serviceaccount "${legacy_sas[@]}"
}

function rook_cluster_deploy() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}/cluster"
    local dst="${DIR}/kustomize/rook/cluster"

    mkdir -p "${DIR}/kustomize/rook"
    rm -rf "$dst"
    cp -r "$src" "$dst"

    # resources
    render_yaml_file_2 "$src/tmpl-rbd-storageclass.yaml" > "$dst/rbd-storageclass.yaml"
    insert_resources "$dst/kustomization.yaml" rbd-storageclass.yaml

    # conditional cephfs
    if [ "${ROOK_SHARED_FILESYSTEM_DISABLED}" != "1" ]; then
        mkdir -p "$dst/cephfs"
        touch "$dst/cephfs/kustomization.yaml"
        insert_resources "$dst/cephfs/kustomization.yaml" cephfs-storageclass.yaml
        insert_resources "$dst/cephfs/kustomization.yaml" filesystem.yaml
        insert_patches_strategic_merge "$dst/cephfs/kustomization.yaml" patches/cephfs-storageclass.yaml
        render_yaml_file_2 "$src/cephfs/patches/tmpl-filesystem.yaml" > "$dst/cephfs/patches/filesystem.yaml"
        insert_patches_strategic_merge "$dst/cephfs/kustomization.yaml" patches/filesystem.yaml

        # MDS pod anti-affinity rules prevent them from co-scheduling on single-node installations
        local ready_node_count
        ready_node_count="$(kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready')"
        if [ "$ready_node_count" -le "1" ]; then
            insert_patches_strategic_merge "$dst/cephfs/kustomization.yaml" patches/filesystem-singlenode.yaml
        fi

        render_yaml_file_2 "$src/cephfs/patches/tmpl-filesystem-Json6902.yaml" > "$dst/cephfs/patches/filesystem-Json6902.yaml"
        insert_patches_json_6902 "$dst/cephfs/kustomization.yaml" patches/filesystem-Json6902.yaml ceph.rook.io v1 CephFilesystem rook-shared-fs rook-ceph

        insert_bases "$dst/kustomization.yaml" cephfs
    fi

    # patches
    render_yaml_file "$src/patches/tmpl-cluster.yaml" > "$dst/patches/cluster.yaml"
    insert_patches_strategic_merge "$dst/kustomization.yaml" patches/cluster.yaml
    if [ -n "$ROOK_NODES" ]; then
        rook_render_cluster_nodes_tmpl_yaml "$ROOK_NODES" "$src" "$dst"
    fi
    render_yaml_file "$src/patches/tmpl-object.yaml" > "$dst/patches/object.yaml"
    insert_patches_strategic_merge "$dst/kustomization.yaml" patches/object.yaml
    render_yaml_file_2 "$src/patches/tmpl-rbd-storageclass.yaml" > "$dst/patches/rbd-storageclass.yaml"
    insert_patches_strategic_merge "$dst/kustomization.yaml" patches/rbd-storageclass.yaml

    # Don't redeploy cluster - ekco may have made changes based on num of nodes in cluster
    # This must come after the yaml is rendered as it relies on dst.
    if kubernetes_resource_exists rook-ceph cephcluster rook-ceph ; then
        echo "Cluster rook-ceph already deployed"
        rook_cluster_deploy_upgrade

        # if we are enabling the shared filesystem for the first time, we need to create the filesystem
        if [ "${ROOK_SHARED_FILESYSTEM_DISABLED}" != "1" ] && ! kubernetes_resource_exists rook-ceph cephfilesystem rook-shared-fs ; then
            kubectl -n rook-ceph apply -k "$dst/cephfs/"
        fi
        return 0
    fi

    kubectl -n rook-ceph apply -k "$dst/"
}

function rook_cluster_deploy_upgrade() {
    # Prior to calling this function the following steps have been taken in the upgrade process:
    # 1. https://rook.io/docs/rook/v1.6/ceph-upgrade.html#1-update-common-resources-and-crds
    #    rook_operator_crds_deploy
    #    rook_operator_deploy
    # 2. https://rook.io/docs/rook/v1.5/ceph-upgrade.html#2-update-ceph-csi-versions
    #    Not needed, using default CSI images
    # 3. https://rook.io/docs/rook/v1.6/ceph-upgrade.html#3-update-the-rook-operator
    #    rook_operator_deploy

    local ceph_image="docker.io/kurlsh/ceph:v20.2.4"
    local ceph_version=
    ceph_version="$(echo "${ceph_image}" | awk 'BEGIN { FS=":v" } ; {print $2}')"

    if rook_ceph_version_deployed "${ceph_version}" ; then
        echo "Cluster rook-ceph up to date"
        # a previous run may have timed out while Rook was still rotating the daemon CephX keys
        if rook_daemon_key_rotation_pending ; then
            rook_wait_for_daemon_key_rotation
        fi
        rook_patch_insecure_clients

        if [ -n "$ROOK_NODES" ]; then
            rook_patch_cephcluster_nodes
        fi

        rook_cluster_deploy_upgrade_flexvolumes_to_csi
        return 0
    fi

    if kubernetes_resource_exists rook-ceph cephfilesystem rook-shared-fs ; then
        # When upgrading we need both MDS pods and anti-affinity rules prevent them from co-scheduling on single-node installations
        local ready_node_count
        ready_node_count="$(kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready')"
        if [ "$ready_node_count" -le "1" ]; then
            rook_cephfilesystem_patch_singlenode
        fi
    fi

    # 4. https://rook.io/docs/rook/v1.6/ceph-upgrade.html#4-wait-for-the-upgrade-to-complete
    echo "Awaiting rook-ceph operator"
    if ! "$DIR"/bin/kurl rook wait-for-rook-version "$ROOK_VERSION" --timeout=1200 ; then
        logWarn "Timeout waiting for Rook version rolled out"
        logStep "Checking Rook versions and replicas"
        kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{.metadata.name}{"  \treq/upd/avl: "}{.spec.replicas}{"/"}{.status.updatedReplicas}{"/"}{.status.readyReplicas}{"  \trook-version="}{.metadata.labels.rook-version}{"\n"}{end}'
        local rook_versions=
        rook_versions="$(kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"rook-version="}{.metadata.labels.rook-version}{"\n"}{end}' | sort | uniq)"
        if [ -n "${rook_versions}" ] && [ "$(echo "${rook_versions}" | wc -l)" -gt "1" ]; then
            logWarn "Detected multiple Rook versions"
            logWarn "${rook_versions}"
            logWarn "Failed to verify the Rook upgrade, multiple Rook versions detected"
        fi
    fi

    # 5. https://rook.io/docs/rook/v1.6/ceph-upgrade.html#5-verify-the-updated-cluster
    echo "Awaiting Ceph healthy"

    # A previous run may have stopped after asking Rook to rotate the daemon CephX keys. The daemons
    # already on the new Ceph version report AUTH_INSECURE_SERVICE_* health errors until the rotation
    # finishes, so wait for it before checking health.
    if rook_daemon_key_rotation_pending ; then
        rook_wait_for_daemon_key_rotation
    fi

    # CRD changes makes rook to restart and it takes time to reconcile
    if ! rook_wait_for_health 300 ; then
        kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
        rook_print_ceph_crashes
        bail "Refusing to update cluster rook-ceph, Ceph is not healthy"
    fi

    # https://rook.io/docs/rook/v1.6/ceph-upgrade.html#ceph-version-upgrades
    logStep "Upgrading rook-ceph cluster"

    # https://rook.io/docs/rook/v1.6/ceph-upgrade.html#1-update-the-main-ceph-daemons

    # Rook says to disable the rook mgr module before Ceph v20. Upgrades do not apply cluster.yaml again.
    # https://rook.io/docs/rook/v1.20/Upgrade/ceph-upgrade/#disable-the-rook-mgr-module
    if ! rook_disable_rook_mgr_module ; then
        bail "Failed to disable the rook mgr module in the CephCluster spec"
    fi
    # The operator disables it in the background, so wait before the image change below.
    log "Awaiting the rook mgr module to be disabled"
    if ! spinner_until 300 rook_mgr_module_disabled ; then
        kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.spec.mgr.modules}{"\n"}' || true
        kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mgr module ls || true
        bail "The rook mgr module is still enabled after 5 minutes, or Ceph could not be queried"
    fi

    # Ceph v19.2.6+ and v20.2.4+ raise AUTH_INSECURE_SERVICE_KEY_TYPE and AUTH_INSECURE_SERVICE_TICKETS
    # health errors (CVE-2025-30156) until the core daemon CephX keys are rotated to AES256K, so ask
    # Rook to rotate them in the same rollout as the Ceph image. CSI keys stay on AES because host
    # kernels older than 7.0 cannot mount with AES256K keys. Upstream cluster.yaml sets the same
    # keyType for new installs. Setting it does not rotate the existing CSI keys.
    # https://rook.io/docs/rook/latest/Storage-Configuration/Advanced/cephx-key-rotation/#quick-resolution-guide
    local daemon_key_generation=
    daemon_key_generation="$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.spec.security.cephx.daemon.keyGeneration}')"
    if rook_ceph_has_cephx_cve_fix "${ceph_version}" && [ "${daemon_key_generation:-0}" -lt 2 ]; then
        kubectl -n rook-ceph patch cephcluster/rook-ceph --type=merge -p '{"spec":{"cephVersion":{"image":"'"${ceph_image}"'"},"security":{"cephx":{"daemon":{"keyRotationPolicy":"KeyGeneration","keyGeneration":2},"csi":{"keyType":"aes"}}}}}'
    else
        kubectl -n rook-ceph patch cephcluster/rook-ceph --type='json' -p='[{"op": "replace", "path": "/spec/cephVersion/image", "value":"'"${ceph_image}"'"}]'
    fi

    # https://rook.io/docs/rook/v1.6/ceph-upgrade.html#2-wait-for-the-daemon-pod-updates-to-complete
    if ! "$DIR"/bin/kurl rook wait-for-ceph-version "${ceph_version}-0" --timeout=1200 ; then
        logWarn "Timeout waiting for Ceph version to be rolled out"
        log "Checking Ceph versions and replicas"
        kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{.metadata.name}{"  \treq/upd/avl: "}{.spec.replicas}{"/"}{.status.updatedReplicas}{"/"}{.status.readyReplicas}{"  \tceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}'
        local ceph_versions_found=
        ceph_versions_found="$(kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"ceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}' | sort | uniq)"
        # Fail when more than one version is found
        if [ -n "${ceph_versions_found}" ] && [ "$(echo "${ceph_versions_found}" | wc -l)" -gt "1" ]; then
            logWarn "Detected multiple Ceph versions"
            logWarn "${ceph_versions_found}"
            logWarn "Failed to verify the Ceph upgrade, multiple Ceph versions detected"
        fi

        if [[ "$(echo "${ceph_versions_found}")" == *"${ceph_version}"* ]]; then
            logWarn "Ceph version found ${ceph_versions_found}. New Ceph version ${ceph_version} failed to deploy"
        fi
        bail "New Ceph version failed to deploy"
    fi

    if rook_daemon_key_rotation_pending ; then
        rook_wait_for_daemon_key_rotation
    fi

    rook_patch_insecure_clients

    if [ -n "$ROOK_NODES" ]; then
        rook_patch_cephcluster_nodes
    fi

    # https://rook.io/docs/rook/v1.6/ceph-upgrade.html#3-verify-the-updated-cluster

    echo "Awaiting Ceph healthy"

    if ! rook_wait_for_health 300 ; then
        kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
        rook_print_ceph_crashes
        bail "Failed to verify the updated cluster, Ceph is not healthy"
    fi

    kubectl -n rook-ceph delete --ignore-not-found priorityclass rook-critical

    logStep "Checking if the Rook-Ceph cluster upgrade completed successfully"
    rook_verify_updated_cluster
    logSuccess "Rook-Ceph cluster upgraded successfully"
}

# rook_wait_for_health waits up to the given number of seconds for Ceph to be healthy.
function rook_wait_for_health() {
    local timeout="$1"
    if rook_should_ignore_mgr_module_crash "$ROOK_VERSION" ; then
        "$DIR"/bin/kurl rook wait-for-health "$timeout" --ignore-checks RECENT_MGR_MODULE_CRASH
        return
    fi
    "$DIR"/bin/kurl rook wait-for-health "$timeout"
}

# rook_print_ceph_crashes prints the crashes Ceph has recorded, with their stack traces.
function rook_print_ceph_crashes() {
    kubectl -n rook-ceph exec deploy/rook-ceph-tools -- bash -c 'ceph crash ls || exit 1; for id in $(ceph crash ls | tail -n +2 | cut -d " " -f1); do ceph crash info "$id" || true; done' || logWarn "Failed to print the Ceph crashes"
}

# rook_should_ignore_mgr_module_crash succeeds for Rook 1.20 and later. Upgrading from 1.19 restarts
# the API server while the rook mgr module is on, and Ceph keeps the crash warning for two weeks.
# Later versions ignore it too, since one run can upgrade through several minor versions.
function rook_should_ignore_mgr_module_crash() {
    local rook_version="$1"
    semverCompare "$rook_version" "1.20.0"
    [ "$SEMVER_COMPARE_RESULT" -ge 0 ]
}

# Before to finish end report that the upgrade was done with success ensure that
# only on rook version is found and the ceph status
# https://rook.io/docs/rook/v1.9/ceph-upgrade.html#3-verify-the-updated-cluster
function rook_verify_updated_cluster() {
    log "Verifying Rook Version Deployed"
    if ! "$DIR"/bin/kurl rook wait-for-rook-version "$ROOK_VERSION" --timeout=1200 ; then
        logWarn "Timeout awaiting Rook version"
        log "Rook versions and replicas"
        kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{.metadata.name}{"  \treq/upd/avl: "}{.spec.replicas}{"/"}{.status.updatedReplicas}{"/"}{.status.readyReplicas}{"  \trook-version="}{.metadata.labels.rook-version}{"\n"}{end}'
        local rook_versions=
        rook_versions="$(kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"rook-version="}{.metadata.labels.rook-version}{"\n"}{end}' | sort | uniq)"
        if [ -n "${rook_versions}" ] && [ "$(echo "${rook_versions}" | wc -l)" -gt "1" ]; then
            logWarn "Detected multiple Rook versions"
            logWarn "${rook_versions}"
            bail "Failed to verify the Rook upgrade, multiple Rook versions detected"
        fi
    fi

    log "Verifying Ceph version ${ceph_version} deployed"
    if ! "$DIR"/bin/kurl rook wait-for-ceph-version "${ceph_version}-0" --timeout=1200 ; then
        logWarn "Timeout waiting for Ceph version to be rolled out"
        log "Checking Ceph versions and replicas"
        kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{.metadata.name}{"  \treq/upd/avl: "}{.spec.replicas}{"/"}{.status.updatedReplicas}{"/"}{.status.readyReplicas}{"  \tceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}'
        local ceph_versions_found=
        ceph_versions_found="$(kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"ceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}' | sort | uniq)"
        if [ -n "${ceph_versions_found}" ] && [ "$(echo "${ceph_versions_found}" | wc -l)" -gt "1" ]; then
            logWarn "Detected multiple Ceph versions"
            logWarn "${ceph_versions_found}"
            bail "Failed to verify the Ceph upgrade, multiple Ceph versions detected"
        fi

        if [[ "$(echo "${ceph_versions_found}")" == *"${ceph_version}"* ]]; then
            bail "Ceph version found ${ceph_versions_found}. New Ceph version ${ceph_version} failed to deploy"
        fi
        bail "New Ceph version ${ceph_version} failed to deploy"
    fi

    log "Verifying Ceph status"
    if ! rook_wait_for_health 300 ; then
        kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
        rook_print_ceph_crashes
        bail "Failed to verify the updated cluster, Ceph is not healthy"
    fi
}


# rook_cluster_deploy_upgrade_flexvolumes_to_csi will check if the previous storageclass is using
# the flex volume provisioner (if this is an upgrade from 1.0.4) and will deploy a new storageclass
# with the CSI provisioner following this guide:
# https://rook.io/docs/rook/v1.7/flex-to-csi-migration.html
function rook_cluster_deploy_upgrade_flexvolumes_to_csi() {
    local src="$DIR/addons/rook/$ROOK_VERSION/cluster"
    local dst="$DIR/kustomize/rook/cluster"

    local src_sc="${STORAGE_CLASS:-default}"
    local tmp_sc=rook-ceph-tmp

    local rook_did_scale_down_ekco=0
    local rook_did_scale_down_prometheus=0

    # if the "default" storage class exists and it is still using the flex volume provisioner
    if [ "$(kubectl get sc "$src_sc" --ignore-not-found -o jsonpath='{.provisioner}')" = "ceph.rook.io/block" ]; then
        # patch the existing storage class to not be the default
        kubectl patch storageclass "$src_sc" -p '{"metadata": {"annotations":{"storageclass.kubernetes.io/is-default-class":"false"}}}'

        # deploy a new storage class with the CSI provisioner
        rook_cluster_deploy_upgrade_create_storageclass "$tmp_sc"

        if [ "$rook_did_scale_down_ekco" != "1" ]; then
            rook_scale_down_ekco
        fi
        if [ "$rook_did_scale_down_prometheus" != "1" ]; then
            rook_scale_down_prometheus
        fi

        # run the actual flex volumes to csi volumes migration
        rook_cluster_deploy_upgrade_pvmigrator "$src_sc" "$tmp_sc"

        kubectl delete sc "$src_sc"
    fi

    # if there is still a temp storage class, it means we have not finished the migration
    if kubectl get sc "$tmp_sc" >/dev/null 2>&1 ; then
        # migrate a second time effectively renaming the temp storageclass back to "default"
        rook_cluster_deploy_upgrade_create_storageclass "$src_sc"

        if [ "$rook_did_scale_down_ekco" != "1" ]; then
            rook_scale_down_ekco
        fi
        if [ "$rook_did_scale_down_prometheus" != "1" ]; then
            rook_scale_down_prometheus
        fi

        rook_cluster_deploy_upgrade_pvmigrator "$tmp_sc" "$src_sc"

        # delete the temp storageclass
        kubectl delete sc "$tmp_sc"
    fi

    if [ "$rook_did_scale_down_ekco" = "1" ]; then
        rook_scale_up_ekco
    fi
    if [ "$rook_did_scale_down_prometheus" = "1" ]; then
        rook_scale_up_prometheus
    fi
}

# rook_cluster_deploy_upgrade_create_storageclass will render the necessary resources and create a
# storageclass
function rook_cluster_deploy_upgrade_create_storageclass() {
    local dst_sc="$1"

    local kustomize_dir="$dst/rbd-storageclass-$dst_sc"

    mkdir -p "$kustomize_dir/patches/"
    echo "" > "$kustomize_dir/kustomization.yaml" # clear the file
    local o_storage_class="$STORAGE_CLASS"
    export STORAGE_CLASS="$dst_sc"
    render_yaml_file_2 "$src/tmpl-rbd-storageclass.yaml" > "$dst/rbd-storageclass.yaml"
    render_yaml_file_2 "$src/patches/tmpl-rbd-storageclass.yaml" > "$dst/patches/rbd-storageclass.yaml"
    STORAGE_CLASS="$o_storage_class" # restore the original value
    cp "$dst/rbd-storageclass.yaml" "$kustomize_dir/rbd-storageclass.yaml"
    cp "$dst/patches/rbd-storageclass.yaml" "$kustomize_dir/patches/rbd-storageclass.yaml"
    insert_resources "$kustomize_dir/kustomization.yaml" rbd-storageclass.yaml
    insert_patches_strategic_merge "$kustomize_dir/kustomization.yaml" patches/rbd-storageclass.yaml
    kubectl apply -k "$kustomize_dir/"
}

# rook_cluster_deploy_upgrade_pvmigrator will invoke the kurl rook flexvolume-to-csi command to run
# the actual flex volumes to csi volumes migration
function rook_cluster_deploy_upgrade_pvmigrator() {
    local src_sc="$1"
    local dst_sc="$2"

    logStep "Migrating Rook Flex volumes to CSI volumes"

    if [ -z "${BIN_ROOK_PVMIGRATOR:-}" ]; then
        logFail "BIN_ROOK_PVMIGRATOR environment variable is not set."
        logFail "Please set BIN_ROOK_PVMIGRATOR to the path of the rook-pv-migrator binary."
        logFail "You can download the binary from https://github.com/ceph/persistent-volume-migrator."
        logFail "For example, if you are running kURL on a node with the binary in /usr/local/bin/rook-pv-migrator,"
        logFail "you can set BIN_ROOK_PVMIGRATOR=/usr/local/bin/rook-pv-migrator and run the script again."
        return 1
    fi

    local node_name=
    node_name="$(get_local_node_name)"
    local bin_path=
    bin_path="$(realpath "$BIN_ROOK_PVMIGRATOR")"

    local migrator_image=
    local manifest="$DIR/addons/rook/$ROOK_VERSION/Manifest"
    if ! migrator_image="$(awk '$1 == "image" && $2 == "rook-ceph" {print $3; exit}' "$manifest")" || [ -z "$migrator_image" ]; then
        logFail "Cannot determine the Rook migration image from $manifest."
        return 1
    fi

    ( set -x;
    "$BIN_KURL" rook flexvolume-to-csi \
        --source-sc "$src_sc" \
        --destination-sc "$dst_sc" \
        --node "$node_name" \
        --pv-migrator-bin-path "$bin_path" \
        --ceph-migrator-image "$migrator_image" )
    logSuccess "Rook Flex volumes to CSI volumes migrated successfully"
}

# kURL add-on workloads that can use a Rook block volume. kURL stops and restarts these itself.
ROOK_BLOCK_PVC_ADDONS="default StatefulSet/kotsadm
default StatefulSet/kotsadm-rqlite
default StatefulSet/kotsadm-minio
default StatefulSet/kotsadm-postgres
${MINIO_NAMESPACE:-minio} Deployment/minio
${MINIO_NAMESPACE:-minio} StatefulSet/ha-minio
kurl Deployment/registry
logging StatefulSet/es-cluster
monitoring StatefulSet/prometheus-k8s"

# On a single node, a mapped RBD volume can stop the restarted OSD from starting, since the OSD reads
# every block device while it starts (https://github.com/rook/rook/issues/18483).

# rook_maybe_ask_to_stop_apps asks the user to stop their workloads that use RBD volumes. It does
# not change the cluster, so the user can press Ctrl+C and run the script again.
function rook_maybe_ask_to_stop_apps() {
    ROOK_STOP_ADDONS=
    ROOK_APPS_RUNNING=
    local nodes='' i
    for i in $(seq 1 12); do
        if nodes="$(kubectl get nodes --no-headers 2>/dev/null)"; then
            break
        fi
        if [ "$i" = "12" ]; then
            bail "Failed to list the Kubernetes nodes"
        fi
        sleep 5
    done
    if [ "$(echo "$nodes" | grep -c .)" -ne 1 ]; then
        return 0
    fi
    ROOK_STOP_ADDONS=1

    local workloads=
    workloads="$(rook_block_pvc_workloads)" || bail "Failed to list the workloads that use Rook block volumes"
    local user_workloads=
    user_workloads="$(rook_block_pvc_apps "$workloads")"
    if [ -n "$user_workloads" ]; then
        rook_ask_to_stop_apps "$user_workloads"
    fi
}

# rook_maybe_stop_addons stops the kURL add-ons and ekco before Rook changes the cluster. It
# does nothing unless rook_maybe_ask_to_stop_apps ran first.
function rook_maybe_stop_addons() {
    if [ "${ROOK_STOP_ADDONS:-}" != "1" ]; then
        return 0
    fi

    local workloads=
    workloads="$(rook_block_pvc_workloads)" || bail "Failed to list the workloads that use Rook block volumes"

    # a controller may have started them again since the user confirmed
    local user_workloads=
    user_workloads="$(rook_block_pvc_apps "$workloads")"
    if [ -n "$user_workloads" ] && [ -z "${ROOK_APPS_RUNNING:-}" ]; then
        logFail "These workloads use Rook block volumes again:"
        echo "$user_workloads" | sed 's/^/    /'
        bail "Stop them, then run this script again"
    fi

    rook_stop_addons "$workloads"
    rook_scale_down_ekco
    # a multi-minor upgrade calls rook() again later
    ROOK_STOP_ADDONS=

    log "Waiting for the kURL add-ons that use Rook block volumes to stop"
    if ! spinner_until 300 rook_block_pvc_addons_stopped ; then
        workloads="$(rook_block_pvc_workloads)" || bail "Failed to list the workloads that use Rook block volumes"
        logFail "These kURL add-ons still use Rook block volumes:"
        grep -xF -f <(echo "$ROOK_BLOCK_PVC_ADDONS") <<< "$workloads" | sed 's/^/    /' || true
        bail "The kURL add-ons did not stop"
    fi

    if [ -n "${ROOK_APPS_RUNNING:-}" ]; then
        return 0
    fi
    log "Waiting for Rook block volumes to be unmapped from this node"
    if ! spinner_until 300 rook_rbd_devices_unmapped ; then
        bail "Rook block volumes are still mapped on this node ($(ls /sys/bus/rbd/devices | tr '\n' ' ')). Stop the workloads that use them, then run this script again."
    fi
}

# rook_ask_to_stop_apps asks the user to stop the given workloads and waits until they are
# gone. When it cannot prompt, it warns and continues.
function rook_ask_to_stop_apps() {
    local user_workloads="$1"
    ROOK_STOPPED_APPS="$user_workloads"
    while [ -n "$user_workloads" ]; do
        logWarn "This node runs the only Ceph OSD, and the Rook upgrade restarts it."
        logWarn "While the OSD is down, I/O to Rook block volumes hangs, and if one is still in use the OSD can fail to start again."
        logWarn "Stop these workloads, for example by scaling them to 0 replicas. kURL stops its own add-ons."
        echo "$user_workloads" | sed 's/^/    /'
        logWarn "You can stop them from another terminal, or press Ctrl+C, stop them, and run this script again."
        logWarn "Start them again after the upgrade is complete."
        if [ "$ASSUME_YES" = "1" ] ; then
            logWarn "The installer was told to accept all prompts, so the upgrade continues with these workloads running."
            ROOK_APPS_RUNNING=1
            return 0
        fi
        if ! prompts_can_prompt ; then
            logWarn "This shell cannot prompt, so the upgrade continues with these workloads running."
            ROOK_APPS_RUNNING=1
            return 0
        fi
        printf "Have you stopped these workloads? "
        if ! confirmN ; then
            bail "Stop the workloads listed above, then run this script again"
        fi
        spinner_until 120 rook_block_pvc_apps_stopped || true
        local workloads=
        workloads="$(rook_block_pvc_workloads)" || bail "Failed to list the workloads that use Rook block volumes"
        user_workloads="$(rook_block_pvc_apps "$workloads")"
    done
}

# rook_block_pvc_workloads prints "<namespace> <kind>/<name>" for each workload with a pod that mounts a
# Rook RBD volume. It prints a Deployment instead of its ReplicaSet, and Pod/<name> for a bare pod.
function rook_block_pvc_workloads() {
    local pvs=
    pvs="$(kubectl get pv -o jsonpath='{range .items[*]}{.spec.csi.driver}{.spec.flexVolume.driver} {.spec.claimRef.namespace}/{.spec.claimRef.name}{"\n"}{end}')" || return 1
    local claims=
    claims="$(echo "$pvs" | awk '$1 ~ /\.rbd\.csi\.ceph\.com$/ || $1 ~ /^(ceph\.)?rook\.io\// {print $2}')"
    if [ -z "$claims" ]; then
        return 0
    fi

    # volumes print as <volume>=<claim>. A generic ephemeral volume's claim is named <pod>-<volume>.
    local pods=
    pods="$(kubectl get pods --all-namespaces --field-selector=status.phase!=Succeeded,status.phase!=Failed \
        -o jsonpath='{range .items[*]}{.metadata.namespace}|{.metadata.name}|{.metadata.ownerReferences[0].kind}|{.metadata.ownerReferences[0].name}|{range .spec.volumes[*]}{.name}={.persistentVolumeClaim.claimName} {end}{"\n"}{end}')" || return 1

    local ns pod kind name volumes volume pvc owner
    while IFS='|' read -r ns pod kind name volumes; do
        for volume in $volumes; do
            pvc="${volume#*=}"
            if [ -z "$pvc" ]; then
                pvc="$pod-${volume%%=*}"
            fi
            if ! grep -qxF "$ns/$pvc" <<< "$claims"; then
                continue
            fi
            if [ -z "$kind" ]; then
                echo "$ns Pod/$pod"
            elif [ "$kind" = "ReplicaSet" ]; then
                owner="$(kubectl -n "$ns" get replicaset "$name" -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}' 2>/dev/null || true)"
                if [ -z "$owner" ] || [ "$owner" = "/" ]; then
                    owner="ReplicaSet/$name"
                fi
                echo "$ns $owner"
            else
                echo "$ns $kind/$name"
            fi
            break
        done
    done <<< "$pods" | sort -u
}

# rook_block_pvc_apps prints the given workloads that are not kURL add-ons.
function rook_block_pvc_apps() {
    local workloads="$1"
    local workload
    while read -r workload; do
        if [ -n "$workload" ] && ! grep -qxF "$workload" <<< "$ROOK_BLOCK_PVC_ADDONS"; then
            echo "$workload"
        fi
    done <<< "$workloads"
}

function rook_block_pvc_apps_stopped() {
    local workloads=
    workloads="$(rook_block_pvc_workloads)" || return 1
    [ -z "$(rook_block_pvc_apps "$workloads")" ]
}

# rook_block_pvc_addons_stopped succeeds when no pod of a kURL add-on mounts an RBD volume.
function rook_block_pvc_addons_stopped() {
    local workloads=
    workloads="$(rook_block_pvc_workloads)" || return 1
    [ "$(rook_block_pvc_apps "$workloads")" = "$workloads" ]
}

function rook_rbd_devices_unmapped() {
    [ -z "$(ls -A /sys/bus/rbd/devices 2>/dev/null)" ]
}

# rook_stop_addons scales the kURL add-ons in the given list to 0. It saves their
# replica counts in a ConfigMap first, so a later run can restore them if this one fails.
function rook_stop_addons() {
    local workloads="$1"
    local scaled='' ns ref replicas
    while read -r ns ref; do
        if [ -z "$ns" ] || [ "$ref" = "StatefulSet/prometheus-k8s" ] || ! grep -qxF "$ns $ref" <<< "$ROOK_BLOCK_PVC_ADDONS"; then
            continue
        fi
        replicas="$(kubectl -n "$ns" get "$ref" -o jsonpath='{.spec.replicas}' 2>/dev/null || true)"
        if [ "${replicas:-0}" -gt 0 ]; then
            scaled="${scaled}${ns} ${ref} ${replicas}"$'\n'
        fi
    done <<< "$workloads"
    # kotsadm cannot work without rqlite, so stop it first
    if grep -q "^default StatefulSet/kotsadm-rqlite " <<< "$scaled" && kubernetes_resource_exists default deployment kotsadm ; then
        replicas="$(kubectl -n default get deployment kotsadm -o jsonpath='{.spec.replicas}')"
        if [ "${replicas:-0}" -gt 0 ]; then
            scaled="default Deployment/kotsadm ${replicas}"$'\n'"${scaled}"
        fi
    fi
    if kubernetes_resource_exists monitoring prometheus k8s ; then
        replicas="$(kubectl -n monitoring get prometheus k8s -o jsonpath='{.spec.replicas}')"
        if [ "${replicas:-0}" -gt 0 ]; then
            scaled="${scaled}monitoring Prometheus/k8s ${replicas}"$'\n'
        fi
    fi
    if [ -z "$scaled" ]; then
        return 0
    fi

    # keep the counts from an earlier run, since those workloads may already be at 0
    local saved=
    saved="$(kubectl -n kurl get configmap rook-upgrade-scaled-down -o jsonpath='{.data.workloads}' 2>/dev/null || true)"
    while read -r ns ref replicas; do
        if [ -n "$ns" ] && ! grep -q "^$ns $ref " <<< "$saved"; then
            saved="${saved}${ns} ${ref} ${replicas}"$'\n'
        fi
    done <<< "$scaled"
    kubectl -n kurl create configmap rook-upgrade-scaled-down --from-literal=workloads="$saved" --dry-run=client -o yaml | kubectl apply -f -

    while read -r ns ref replicas; do
        if [ -z "$ns" ]; then
            continue
        fi
        log "Scaling down $ns $ref"
        if [ "$ref" = "Prometheus/k8s" ]; then
            kubectl -n "$ns" patch prometheus k8s --type=merge -p '{"spec":{"replicas":0}}'
        else
            kubectl -n "$ns" scale "$ref" --replicas=0
        fi
    done <<< "$scaled"
}

# rook_restore_addons restores the replica counts saved by rook_stop_addons.
function rook_restore_addons() {
    if ! kubernetes_resource_exists kurl configmap rook-upgrade-scaled-down ; then
        return 0
    fi
    local saved=
    saved="$(kubectl -n kurl get configmap rook-upgrade-scaled-down -o jsonpath='{.data.workloads}')"
    local ns ref replicas failed='' err=
    while read -r ns ref replicas; do
        if [ -z "$ns" ]; then
            continue
        fi
        if [ "$ref" = "Prometheus/k8s" ]; then
            ref="prometheus/k8s"
        fi
        if ! err="$(kubectl -n "$ns" get "$ref" 2>&1 >/dev/null)"; then
            # nothing to restore for a deleted workload
            if grep -q "NotFound" <<< "$err"; then
                continue
            fi
            logWarn "Failed to get $ns $ref, the next run will try again: $err"
            failed="${failed}${ns} ${ref} ${replicas}"$'\n'
            continue
        fi
        log "Scaling up $ns $ref to $replicas"
        if [ "$ref" = "prometheus/k8s" ]; then
            kubectl -n "$ns" patch prometheus k8s --type=merge -p "{\"spec\":{\"replicas\":$replicas}}" && continue
        else
            kubectl -n "$ns" scale "$ref" --replicas="$replicas" && continue
        fi
        logWarn "Failed to scale up $ns $ref, the next run will try again"
        failed="${failed}${ns} ${ref} ${replicas}"$'\n'
    done <<< "$saved"

    # keep the failed ones for the next run
    if [ -n "$failed" ]; then
        kubectl -n kurl create configmap rook-upgrade-scaled-down --from-literal=workloads="$failed" --dry-run=client -o yaml | kubectl apply -f -
    else
        kubectl -n kurl delete configmap rook-upgrade-scaled-down
    fi
}

# rook_upgrade_pending succeeds when this run will restart the Rook daemons: the Rook version
# changes, or an earlier run updated Rook but not Ceph.
function rook_upgrade_pending() {
    local current_version="$1"
    if [ -z "$current_version" ]; then
        return 1
    fi
    local err=
    if ! err="$(kubectl -n rook-ceph get cephcluster rook-ceph 2>&1 >/dev/null)"; then
        if grep -q "NotFound" <<< "$err"; then
            return 1
        fi
        bail "Failed to get the rook-ceph CephCluster: $err"
    fi
    if [ "$current_version" != "$ROOK_VERSION" ]; then
        return 0
    fi
    local ceph_version=
    ceph_version="$(echo "docker.io/kurlsh/ceph:v20.2.4" | awk 'BEGIN { FS=":v" } ; {print $2}')"
    ! rook_ceph_version_deployed "$ceph_version"
}

# rook_scale_down_ekco will scale down ekco to 0 replicas
function rook_scale_down_ekco() {
    if ! kubernetes_resource_exists kurl deployment ekc-operator ; then
        return
    fi

    if [ "$(kubectl -n kurl get deployments ekc-operator -o jsonpath='{.spec.replicas}')" = "0" ]; then
        return
    fi

    kubectl -n kurl scale deployment ekc-operator --replicas=0
    rook_did_scale_down_ekco=1 # local to caller
    log "Waiting for ekco pods to be removed"
    if ! spinner_until 120 ekco_pods_gone; then
        logFail "Unable to scale down ekco operator"
        return 1
    fi
}

# rook_scale_up_ekco will scale up ekco to 1 replica
function rook_scale_up_ekco() {
    if ! kubernetes_resource_exists kurl deployment ekc-operator ; then
        return
    fi

    kubectl -n kurl scale deployment ekc-operator --replicas=1
}

# rook_scale_down_prometheus will scale down prometheus to 0 replicas
function rook_scale_down_prometheus() {
    if ! kubernetes_resource_exists monitoring prometheus k8s ; then
        return
    fi

    if [ "$(kubectl -n monitoring get prometheus k8s -o jsonpath='{.spec.replicas}')" = "0" ]; then
        return
    fi

    kubectl -n monitoring patch prometheus k8s --type='json' --patch '[{"op": "replace", "path": "/spec/replicas", value: 0}]'
    rook_did_scale_down_prometheus=1 # local to caller
    log "Waiting for prometheus pods to be removed"
    if ! spinner_until 300 prometheus_pods_gone; then
        logFail "Unable to scale down prometheus"
        return 1
    fi
}

# rook_scale_up_prometheus will scale up prometheus replicas to 2
function rook_scale_up_prometheus() {
    if ! kubernetes_resource_exists monitoring prometheus k8s ; then
        return
    fi

    kubectl -n monitoring patch prometheus k8s --type='json' --patch '[{"op": "replace", "path": "/spec/replicas", value: 2}]'
}

function rook_dashboard_ready_spinner() {
    echo "Awaiting rook-ceph dashboard password"

    spinner_until 300 kubernetes_resource_exists rook-ceph secret rook-ceph-dashboard-password
}

function rook_ready_spinner() {
    echo "Awaiting rook-ceph pods"

    spinner_until 60 kubernetes_resource_exists rook-ceph deployment rook-ceph-operator
    spinner_until 60 kubernetes_resource_exists rook-ceph daemonset rook-discover
    spinner_until 300 deployment_fully_updated rook-ceph rook-ceph-operator
    spinner_until 60 daemonset_fully_updated rook-ceph rook-discover
}

# rook_ceph_version_deployed check that there is only one ceph-version reported across the cluster
function rook_ceph_version_deployed() {
    local ceph_version="$1"
    # wait for our version to start reporting
    if ! kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"ceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}' | grep -q "${ceph_version}" ; then
        return 1
    fi
    # wait for our version to be the only one reporting
    if [ "$(kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"ceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}' | sort | uniq | wc -l)" != "1" ]; then
        return 1
    fi
    # sanity check
    if ! kubectl -n rook-ceph get deployment -l rook_cluster=rook-ceph -o jsonpath='{range .items[*]}{"ceph-version="}{.metadata.labels.ceph-version}{"\n"}{end}' | grep -q "${ceph_version}" ; then
        return 1
    fi
    return 0
}

# CEPH_POOL_REPLICAS is undefined when this function is called unless set explicitly with a flag.
# If set by flag use that value.
# Else if the replicapool cephbockpool CR in the rook-ceph namespace is found, set CEPH_POOL_REPLICAS to that.
# Then increase up to 3 based on the number of ready nodes found.
# The ceph-pool-replicas flag will override any value set here.
function rook_set_ceph_pool_replicas() {
    if [ -n "$CEPH_POOL_REPLICAS" ]; then
        return 0
    fi
    CEPH_POOL_REPLICAS=1
    set +e
    local discoveredCephPoolReplicas
    discoveredCephPoolReplicas=$(kubectl -n rook-ceph get cephblockpool replicapool -o jsonpath="{.spec.replicated.size}" 2>/dev/null)
    if [ -n "$discoveredCephPoolReplicas" ]; then
        CEPH_POOL_REPLICAS="$discoveredCephPoolReplicas"
    fi
    local readyNodeCount
    readyNodeCount=$(kubectl get nodes 2>/dev/null | grep -c ' Ready')
    if [ "$readyNodeCount" -gt "$CEPH_POOL_REPLICAS" ] && [ "$readyNodeCount" -le "3" ]; then
        CEPH_POOL_REPLICAS="$readyNodeCount"
    fi
    set -e
}

function rook_object_store_output() {
    # Rook operator creates this secret from the user CRD just applied
    if ! spinner_until 300 kubernetes_resource_exists rook-ceph secret rook-ceph-object-user-rook-ceph-store-kurl ; then
        kubectl -n rook-ceph get cephobjectstoreuser rook-ceph-store-kurl -o yaml || true
        bail "Timed out waiting for the rook-ceph object store user secret"
    fi

    # create the docker-registry bucket through the S3 API
    export OBJECT_STORE_ACCESS_KEY
    OBJECT_STORE_ACCESS_KEY=$(kubectl -n rook-ceph get secret rook-ceph-object-user-rook-ceph-store-kurl -o yaml | grep AccessKey | head -1 | awk '{print $2}' | base64 --decode)
    export OBJECT_STORE_SECRET_KEY
    OBJECT_STORE_SECRET_KEY=$(kubectl -n rook-ceph get secret rook-ceph-object-user-rook-ceph-store-kurl -o yaml | grep SecretKey | head -1 | awk '{print $2}' | base64 --decode)
    export OBJECT_STORE_CLUSTER_IP
    OBJECT_STORE_CLUSTER_IP=$(kubectl -n rook-ceph get service rook-ceph-rgw-rook-ceph-store | tail -n1 | awk '{ print $3}')
    export OBJECT_STORE_CLUSTER_HOST="http://rook-ceph-rgw-rook-ceph-store.rook-ceph"
    # same as OBJECT_STORE_CLUSTER_IP for IPv4, wrapped in brackets for IPv6
    export OBJECT_STORE_CLUSTER_IP_BRACKETED
    OBJECT_STORE_CLUSTER_IP_BRACKETED=$("$DIR"/bin/kurl netutil format-ip-address "$OBJECT_STORE_CLUSTER_IP")
}

# deprecated, use object_store_create_bucket
function rook_create_bucket() {
    local bucket=$1
    local acl="x-amz-acl:private"
    local d
    d=$(LC_TIME="en_US.UTF-8" TZ="UTC" date +"%a, %d %b %Y %T %z")
    local string="PUT\n\n\n${d}\n${acl}\n/${bucket}"
    local sig
    sig=$(echo -en "${string}" | openssl dgst -sha1 -hmac "${OBJECT_STORE_SECRET_KEY}" -binary | base64)

    curl -X PUT  \
        --globoff \
        --noproxy "*" \
        -H "Host: $OBJECT_STORE_CLUSTER_IP" \
        -H "Date: $d" \
        -H "$acl" \
        -H "Authorization: AWS $OBJECT_STORE_ACCESS_KEY:$sig" \
        "http://$OBJECT_STORE_CLUSTER_IP_BRACKETED/$bucket" >/dev/null
}

function rook_rgw_is_healthy() {
    curl --globoff --noproxy "*" --fail --silent --insecure "http://${OBJECT_STORE_CLUSTER_IP_BRACKETED}" > /dev/null
}

function rook_version() {
    kubectl -n rook-ceph get deploy rook-ceph-operator -oyaml 2>/dev/null \
        | grep ' image: ' \
        | awk -F':' 'NR==1 { print $3 }' \
        | sed 's/v\([^-]*\).*/\1/'
}

function rook_lvm2() {
    local src="${DIR}/addons/rook/${ROOK_VERSION}"
    if commandExists lvm; then
        return
    fi

    if ! host_packages_shipped ; then
        ensure_host_package lvm2 lvm2
    else
        install_host_archives "$src" lvm2
    fi
}

function rook_patch_insecure_clients {
    echo "Patching allowance of insecure rook clients"

    # upgrade first before applying auth_allow_insecure_global_id_reclaim policy
    if kubectl -n rook-ceph get configmap rook-config-override -ojsonpath='{.data.config}' | grep -q 'auth_allow_insecure_global_id_reclaim = true' ; then
        local dst="${DIR}/kustomize/rook/operator"
        sed -i 's/auth_allow_insecure_global_id_reclaim = true/auth_allow_insecure_global_id_reclaim = false/' "$dst/configmap-rook-config-override.yaml"
        kubectl -n rook-ceph apply -f "$dst/configmap-rook-config-override.yaml"
    fi

    # Disabling rook global_id reclaim
    kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph config set mon auth_allow_insecure_global_id_reclaim false

    # restart all mons waiting for ok-to-stop
    for mon in $(kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph health detail | grep 'mon\.[a-z][a-z]* has auth_allow_insecure_global_id_reclaim' | grep -o 'mon\.[a-z][a-z]*') ; do
        echo "Awaiting $mon ok-to-stop"
        if ! spinner_until 120 kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mon ok-to-stop "$mon" >/dev/null 2>&1 ; then
            logWarn "Failed to detect mon $mon ok-to-stop"
        else
            local mon_id mon_pod
            mon_id="$(echo "$mon" | awk -F'.' '{ print $2 }')"
            mon_pod="$(kubectl -n rook-ceph get pods -l ceph_daemon_type=mon -l mon="$mon_id" --no-headers | awk '{ print $1 }')"
            kubectl -n rook-ceph delete pod "$mon_pod"
        fi
    done

    # Checking to ensure ceph status
    if ! spinner_until 120 rook_clients_secure; then
        logWarn "Mon is still allowing insecure clients"
    fi
}

# rook_disable_rook_mgr_module disables the rook module in the CephCluster spec. It changes only that
# entry, since older installs list other modules, such as pg_autoscaler.
function rook_disable_rook_mgr_module() {
    local names=
    names="$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{range .spec.mgr.modules[*]}{.name}{"\n"}{end}')" || return 1
    if [ -z "$names" ]; then
        kubectl -n rook-ceph patch cephcluster/rook-ceph --type=merge -p '{"spec":{"mgr":{"modules":[{"name":"rook","enabled":false}]}}}'
        return
    fi
    local line=
    line="$(echo "$names" | grep -n -x -m 1 rook | cut -d: -f1)"
    if [ -z "$line" ]; then
        kubectl -n rook-ceph patch cephcluster/rook-ceph --type=json -p '[{"op":"add","path":"/spec/mgr/modules/-","value":{"name":"rook","enabled":false}}]'
        return
    fi
    # the test op fails the patch if the list changed since it was read
    local path="/spec/mgr/modules/$((line - 1))"
    kubectl -n rook-ceph patch cephcluster/rook-ceph --type=json -p '[{"op":"test","path":"'"$path"'/name","value":"rook"},{"op":"add","path":"'"$path"'/enabled","value":false}]'
}

# rook_mgr_module_disabled succeeds when Ceph reports the rook mgr module off. A query error fails.
function rook_mgr_module_disabled() {
    local modules=
    modules="$(kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mgr module ls -f json 2>/dev/null)" || return 1
    modules="$(echo "$modules" | grep -o '"enabled_modules": *\[[^]]*\]')" || return 1
    ! echo "$modules" | grep -q '"rook"'
}

function rook_clients_secure {
    if kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph health detail | grep -q AUTH_INSECURE_GLOBAL_ID_RECLAIM ; then
        return 1
    fi
    return 0
}

# do not downgrade rook or upgrade more than one minor version at a time
function rook_should_skip_rook_install() {
    local current_version="$1"
    local next_version="$2"

    local current_version_minor='' current_version_patch=''
    local next_version_minor='' next_version_patch=''

    semverParse "${current_version}"
    current_version_minor="${minor}"
    current_version_patch="${patch}"

    semverParse "${next_version}"
    next_version_minor="${minor}"
    next_version_patch="${patch}"

    if [ -n "${current_version}" ]; then
        if [ "${current_version_minor}" != "${next_version_minor}" ]; then
            if [ "${current_version_minor}" -gt "${next_version_minor}" ]; then
                echo "Rook ${current_version} is already installed, will not downgrade to ${next_version}"
                return 0
            # only upgrades from prior minor versions supported
            elif [ "${current_version_minor}" -lt "$((next_version_minor-1))" ]; then
                echo "Rook ${current_version} is already installed, will not upgrade to ${next_version}"
                return 0
            fi
        elif [ "${current_version_patch}" -gt "${next_version_patch}" ]; then
            echo "Rook ${current_version} is already installed, will not downgrade to ${next_version}"
            return 0
        fi
    fi
    return 1
}

function rook_should_fail_install() {
    # Beginning with Rook 1.8, certain old kernels are not supported
    local kernel_version=
    kernel_version=$(uname -r)


    # Centos 7.4.1708 Kernel is not supported: 3.10.0-693.el7.x86_64
    if [[ "$kernel_version" == *"3.10.0-693"* ]] ; then
        logFail "Rook Pre-init: ${LSB_DIST}-${DIST_VERSION} Kernel $kernel_version is not supported."
        return 0
    fi

    # Check compatibility with EKCO add-on
    if [ -n "$EKCO_VERSION" ]; then
        semverParse "$EKCO_VERSION"
        local ekco_minor_version="${minor}"
        if [ "$ekco_minor_version" -lt 23 ]; then
            logFail "Rook Pre-init: Rook ${ROOK_VERSION} is only compatible with EKCO add-on version 0.23.0 and above."
            return 0
        fi
    fi

    # Rook 1.18+ requires Kubernetes 1.31+
    local rook_version_minor=
    rook_version_minor="$(echo "$ROOK_VERSION" | cut -d. -f2)"
    if [ "$rook_version_minor" -ge "18" ] && [ "$KUBERNETES_TARGET_VERSION_MINOR" -lt "31" ]; then
        logFail "Rook Pre-init: Rook ${ROOK_VERSION} requires Kubernetes 1.31 or later."
        return 0
    fi

    # Rook 1.21+ requires Kubernetes 1.32+
    if [ "$rook_version_minor" -ge "21" ] && [ "$KUBERNETES_TARGET_VERSION_MINOR" -lt "32" ]; then
        logFail "Rook Pre-init: Rook ${ROOK_VERSION} requires Kubernetes 1.32 or later."
        return 0
    fi

    return 1
}

function rook_maybe_bluefs_buffered_io() {
    local dst="${DIR}/kustomize/rook/operator"

    semverParse "$ROOK_VERSION"
    local rook_major_version="$major"
    local rook_minor_version="$minor"
    if [ "$rook_major_version" = "1" ] && [ "$rook_minor_version" -ge "8" ]; then
        sed -i "/\[global\].*/a\    bluefs_buffered_io = false" "$dst/configmap-rook-config-override.yaml"
    fi
}

function rook_maybe_auth_allow_insecure_global_id_reclaim() {
    local dst="${DIR}/kustomize/rook/operator"

    if ! kubectl -n rook-ceph get cephcluster rook-ceph >/dev/null 2>&1 ; then
        # rook ceph not deployed, do not allow since not upgrading
        return
    fi

    local ceph_version
    ceph_version="$(rook_detect_ceph_version)"
    if rook_should_auth_allow_insecure_global_id_reclaim "$ceph_version" ; then
        sed -i 's/auth_allow_insecure_global_id_reclaim = false/auth_allow_insecure_global_id_reclaim = true/' "$dst/configmap-rook-config-override.yaml"
        return
    fi
}

function rook_should_auth_allow_insecure_global_id_reclaim() {
    local ceph_version="$1"

    if [ -z "$ceph_version" ]; then
        # rook ceph not deployed, do not allow since not upgrading
        return 1
    fi

    # https://docs.ceph.com/en/latest/security/CVE-2021-20288/
    semverParse "$ceph_version"
    local ceph_version_major="$major"
    local ceph_version_patch="$patch"

    case "$ceph_version_major" in
    # Pacific v16.2.1 (and later)
    "16")
        if [ "$ceph_version_patch" -lt "1" ]; then
            return 0
        fi
        ;;
    # Octopus v15.2.11 (and later)
    "15")
        if [ "$ceph_version_patch" -lt "11" ]; then
            return 0
        fi
        ;;
    # Nautilus v14.2.20 (and later)
    "14")
        if [ "$ceph_version_patch" -lt "20" ]; then
            return 0
        fi
        ;;
    esac

    return 1
}

function rook_detect_ceph_version() {
    local ceph_version=
    ceph_version="$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.version.version}' 2>/dev/null | awk -F'-' '{ print $1 }')"
    if [ -n "$ceph_version" ]; then
        echo "$ceph_version"
        return
    fi
    # if cephcluster not found, try to detect ceph version from the metadata
    kubectl -n rook-ceph get deployment rook-ceph-mgr-a -o jsonpath='{.metadata.labels.ceph-version}' 2>/dev/null | awk -F'-' '{ print $1 }'
}

# rook_cephfilesystem_patch_singlenode will change the
# requiredDuringSchedulingIgnoredDuringExecution podAntiAffinity rule to the more lenient
# preferredDuringSchedulingIgnoredDuringExecution equivalent. This will allow Rook to continue with
# the upgrade.
function rook_cephfilesystem_patch_singlenode() {
    if ! kubectl -n rook-ceph get cephfilesystem rook-shared-fs -o jsonpath='{.spec.metadataServer.placement.podAntiAffinity}' | grep -q requiredDuringSchedulingIgnoredDuringExecution ; then
        # already patched
        return
    fi

    local src="$DIR/addons/rook/$ROOK_VERSION/cluster"
    rook_cephfilesystem_patch "$src/cephfs/patches/filesystem-singlenode.yaml"
}

function rook_cephfilesystem_patch() {
    local patch="$1"

    local cephfs_generation mds_observedgeneration cephfs_nextgeneration

    cephfs_generation="$(kubectl -n rook-ceph get cephfilesystem rook-shared-fs -o jsonpath='{.metadata.generation}')"
    mds_observedgeneration="$(rook_mds_deployments_observedgeneration)"

    kubectl -n rook-ceph patch cephfilesystem rook-shared-fs --type merge --patch "$(cat "$patch")"

    cephfs_nextgeneration="$(kubectl -n rook-ceph get cephfilesystem rook-shared-fs -o jsonpath='{.metadata.generation}')"
    if [ "$cephfs_generation" = "$cephfs_nextgeneration" ]; then
        # no change
        return
    fi

    echo "Awaiting Rook MDS deployments to roll out"
    if ! spinner_until 1200 rook_mds_deployments_updated "$mds_observedgeneration" ; then
        kubectl -n rook-ceph get deploy -l app=rook-ceph-mds
        bail "Refusing to update cluster rook-ceph, MDS deployments did not roll out"
    fi

    echo "Awaiting Rook MDS deployments up-to-date"
    if ! spinner_until 1200 rook_mds_deployments_uptodate ; then
        kubectl -n rook-ceph get deploy -l app=rook-ceph-mds
        bail "Refusing to update cluster rook-ceph, MDS deployments not up-to-date"
    fi

    # allow the mds daemon to come up
    sleep 60

    echo "Awaiting Rook MDS daemons ok-to-stop"
    if ! spinner_until 1200 rook_mds_daemons_oktostop ; then
        kubectl -n rook-ceph exec deployment/rook-ceph-tools -- ceph mds ok-to-stop a
        kubectl -n rook-ceph exec deployment/rook-ceph-tools -- ceph mds ok-to-stop b
        bail "Refusing to update cluster rook-ceph, MDS daemons not ok-to-stop"
    fi

    echo "Awaiting Ceph healthy"
    if ! rook_wait_for_health 1200 ; then
        kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status
        rook_print_ceph_crashes
        bail "Refusing to update cluster rook-ceph, Ceph is not healthy"
    fi
}

function rook_mds_deployments_uptodate() {
    local replicas ready_replicas updated_replicas
    replicas="$(kubectl -n rook-ceph get deploy -l app=rook-ceph-mds -o jsonpath='{.items[*].status.replicas}')"
    ready_replicas="$(kubectl -n rook-ceph get deploy -l app=rook-ceph-mds -o jsonpath='{.items[*].status.readyReplicas}')"
    updated_replicas="$(kubectl -n rook-ceph get deploy -l app=rook-ceph-mds -o jsonpath='{.items[*].status.updatedReplicas}')"
    [ -n "$replicas" ] && [ "$replicas" = "$ready_replicas" ] && [ "$replicas" = "$updated_replicas" ]
}

function rook_mds_deployments_updated() {
    local previous="$1"
    for line in $previous; do
        if rook_mds_deployments_observedgeneration | grep -q "$line" ; then
            return 1
        fi
    done
    return 0
}

function rook_mds_deployments_observedgeneration() {
    kubectl -n rook-ceph get deploy -l app=rook-ceph-mds -o jsonpath='{range .items[*]}{.metadata.name}={.status.observedGeneration}{"\n"}{end}'
}

function rook_mds_daemons_oktostop() {
    local ids=
    ids="$(kubectl -n rook-ceph get deploy -l app=rook-ceph-mds -oname | sed 's/.*-rook-shared-fs-\(.*\)/\1/')"
    for id in $ids; do
        if ! kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph mds ok-to-stop "$id" >/dev/null 2>&1 ; then
            return 1
        fi
    done
    return 0
}

# if longhorn is installed but is not specified in the kURL spec, migrate data to Rook.
function rook_maybe_migrate_from_longhorn() {
    if [ -z "$LONGHORN_VERSION" ]; then
        if kubectl get ns | grep -q longhorn-system; then
            local rook_storage_class="${STORAGE_CLASS:-default}"

            # show validation errors from pvmigrate if there are errors, rook_maybe_longhorn_migration_checks() will bail
            rook_maybe_longhorn_migration_checks "$rook_storage_class"

            longhorn_to_sc_migration "$rook_storage_class" "1"
            migrate_minio_to_rgw
            DID_MIGRATE_LONGHORN_PVCS=1 # used to automatically delete longhorn if object store data was also migrated
        fi
    fi
}

function rook_maybe_longhorn_migration_checks() {
    echo "Running Longhorn to Rook migration checks ..."

    if ! rook_is_healthy_to_upgrade; then
        bail "Cannot migrate from Longhorn to Rook. Rook Ceph is unhealthy."
    fi

    log "Awaiting 2 minutes to check Longhorn Pod(s) are Running"
    if ! spinner_until 120 check_for_running_pods longhorn-system; then
        logFail "Longhorn has unhealthy Pod(s). Check the namespace longhorn-system"
        bail "Cannot migrate from Longhorn to Rook. Longhorn is unhealthy."
    fi

    local rook_storage_class="$1"

    # get the list of StorageClasses that use longhorn
    local longhorn_scs
    local longhorn_default_sc
    longhorn_scs=$(kubectl get storageclass | grep longhorn | grep -v '(default)' | awk '{ print $1}') # any non-default longhorn StorageClasses
    longhorn_default_sc=$(kubectl get storageclass | grep longhorn | grep '(default)' | awk '{ print $1}') # any default longhorn StorageClasses

    local longhorn_scs_pvmigrate_dryrun_output
    local longhorn_default_sc_pvmigrate_dryrun_output
    for longhorn_sc in $longhorn_scs
    do
        # run validation checks for non default Longhorn storage classes
        if longhorn_scs_pvmigrate_dryrun_output=$($BIN_PVMIGRATE --source-sc "$longhorn_sc" --dest-sc "$rook_storage_class" --rsync-image "$KURL_UTIL_IMAGE" --preflight-validation-only 2>&1) ; then
            longhorn_scs_pvmigrate_dryrun_output=""
        else
            break
        fi
    done

    if [ -n "$longhorn_default_sc" ] ; then
        # run validation checks for Rook default storage class
        if longhorn_default_sc_pvmigrate_dryrun_output=$($BIN_PVMIGRATE --source-sc "$longhorn_default_sc" --dest-sc "$rook_storage_class" --rsync-image "$KURL_UTIL_IMAGE" --preflight-validation-only 2>&1) ; then
            longhorn_default_sc_pvmigrate_dryrun_output=""
        fi
    fi

    if [ -n "$longhorn_scs_pvmigrate_dryrun_output" ] || [ -n "$longhorn_default_sc_pvmigrate_dryrun_output" ] ; then
        log "$longhorn_scs_pvmigrate_dryrun_output"
        log "$longhorn_default_sc_pvmigrate_dryrun_output"
        longhorn_restore_migration_replicas
        bail "Cannot upgrade from Longhorn to Rook due to previous error."
    fi

    echo "Longhorn to Rook migration checks completed."
}

# shows a prompt asking users for confirmation before starting to migrate data from Longhorn.
function rook_prompt_migrate_from_longhorn() {
    # skip on new install or when Longhorn is specified in the kURL spec
    if [ -z "$CURRENT_KUBERNETES_VERSION" ] || [ -n "$LONGHORN_VERSION" ]; then
        return 0
    fi

    # do not proceed if Longhorn is not installed
    if ! kubectl get ns | grep -q longhorn-system; then
        return 0
    fi

    local rook_storage_class="${STORAGE_CLASS:-default}"
    logWarn "    Detected Longhorn is running in the cluster. Data migration will be initiated to move data from Longhorn to storage class $rook_storage_class."
    logWarn "    As part of this, all pods mounting PVCs will be stopped, taking down the application."
    logWarn "    It is recommended to take a snapshot or otherwise back up your data before proceeding."

    semverParse "$KUBERNETES_VERSION"
    if [ "$minor" -gt 24 ] ; then
        logFail "    It appears that the Kubernetes version you are attempting to install ($KUBERNETES_VERSION) is incompatible with the version of Longhorn currently installed"
        logFail "    on your cluster. As a result, it is not possible to migrate data from Longhorn to Rook. To successfully migrate data, please choose a Kubernetes"
        logFail "    version that is compatible with the version of Longhorn running on your cluster (note: Longhorn is compatible with Kubernetes versions up to and"
        logFail "    including 1.24)."
        bail "Not migrating"
    fi

    log "Would you like to continue? "
    if ! confirmN; then
        bail "Not migrating"
    fi

    local nodes=
    nodes=$(kubectl get nodes --no-headers | wc -l)
    if [ "$nodes" -eq 1 ]; then
        logFail "    ERROR: Your cluster has only one node, making Rook an unsuitable choice as a storage provisioner. You must install OpenEBS instead."
        logFail "    Continuing with the Longhorn to Rook data migration under these conditions may result in unexpected errors potentially CAUSING DATA LOSS."
        bail "Not migrating"
    fi

    if ! longhorn_prepare_for_migration; then
        bail "Not migrating"
    fi
}

function rook_ceph_cluster_ready_spinner() {
    log "Awaiting CephCluster CR to report Ready"
    local delay="$1"
    local duration="$2"
    local ready_threshold=5
    local successful_ready_status_count=0
    local spinstr='|/-\'
    local start_time=
    local end_time=

    # defaults
    if [ -z "$delay" ]; then
        delay=5
    fi
    if [ -z "$duration" ]; then
        duration=300
    fi

    start_time=$(date +%s)
    end_time=$((start_time+duration))
    while [ "$(date +%s)" -lt $end_time ]
    do
        local temp=${spinstr#?}
        local spinstr=$temp${spinstr%"$temp"}
        local ceph_status_phase=
        local ceph_status_msg=
        ceph_status_phase=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.phase}')
        ceph_status_msg=$(kubectl -n rook-ceph get cephcluster rook-ceph -o jsonpath='{.status.message}')
        if [[ "$ceph_status_phase" == "Ready" ]]; then
            log "  Current CephCluster status is: $ceph_status_phase"
            successful_ready_status_count=$((successful_ready_status_count+1))
            if [ $successful_ready_status_count -eq $ready_threshold ]; then
                log "CephCluster is ready"
                return 0
            fi
        else
            log "  Current CephCluster status is $ceph_status_phase: $ceph_status_msg"
            successful_ready_status_count=0
        fi

        # simulate a spinner
        printf " [%c]  " "$spinstr"
        printf "\b\b\b\b\b\b"
        sleep "$delay"
    done
    logWarn "Rook CephCluster is not ready"
}

# wait for Rook deployment pods to be running/completed
function rook_maybe_wait_for_rollout() {
    # wait for Rook CephCluster CR to report Ready
    # probe set to 10s
    # timeout set to 300s (5mins)
    rook_ceph_cluster_ready_spinner 10 300

    log "Awaiting Rook pods to transition to Running"
    if ! spinner_until 120 check_for_running_pods "rook-ceph"; then
        logWarn "Rook-ceph rollout did not complete within the allotted time"
    fi
}

function rook_render_cluster_nodes_tmpl_yaml() {
    local rook_nodes="$1"
    local src="$2"
    local dst="$3"
    mkdir -p "$dst/patches"
    rook_nodes="$(echo "$rook_nodes" | yaml_indent "      ")"
    render_yaml_file_2 "$src/patches/cluster-nodes.tmpl.yaml" > "$dst/patches/cluster-nodes.yaml"
    insert_patches_strategic_merge "$dst/kustomization.yaml" patches/cluster-nodes.yaml
}

function rook_patch_cephcluster_nodes() {
    kubectl -n rook-ceph patch cephcluster/rook-ceph --type=merge --patch-file="$dst/patches/cluster-nodes.yaml"
}

function rook_modprobe_rbd() {
    if ! lsmod | grep rbd; then
        modprobe rbd
        echo 'rbd' > /etc/modules-load.d/kurl-rook-rbd.conf
    fi
}
