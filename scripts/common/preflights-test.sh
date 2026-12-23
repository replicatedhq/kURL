#!/bin/bash

set -e

. ./scripts/common/common.sh
. ./scripts/common/preflights.sh

function setUp() {
    CNI_DIR="$(mktemp -d)"
    # no cluster to query in these tests
    function kubernetes_resource_exists() { return 1; }
}

function tearDown() {
    rm -rf "$CNI_DIR"
}

function test_antrea_installed() {
    antrea_installed "$CNI_DIR" && fail "empty CNI dir should not count as antrea"

    touch "$CNI_DIR/10-flannel.conflist"
    antrea_installed "$CNI_DIR" && fail "flannel CNI config should not count as antrea"

    touch "$CNI_DIR/10-antrea.conflist"
    antrea_installed "$CNI_DIR" || fail "antrea CNI config should count as antrea"

    rm "$CNI_DIR/10-antrea.conflist"
    function kubernetes_resource_exists() { [ "$1 $2 $3" = "kube-system daemonset antrea-agent" ]; }
    function kubectl() { :; }
    antrea_installed "$CNI_DIR" || fail "antrea-agent DaemonSet should count as antrea"
    unset -f kubectl
}

function test_bail_if_ipv6() {
    function bail() { echo "bailed"; }
    assertEquals "ipv6 bails" "bailed" "$(IPV6_ONLY=1 bail_if_ipv6)"
    assertEquals "ipv4 does not bail" "" "$(IPV6_ONLY= bail_if_ipv6)"
}

. shunit2
