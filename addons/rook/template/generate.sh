#!/bin/bash

set -euo pipefail

# Keep older releases on upstream images; use SecureBuild from this release onward.
function use_securebuild_images() {
    local dir="../$VERSION"
    [ "$(printf '%s\n' "1.19.7" "$VERSION" | sort -V | head -n 1)" = "1.19.7" ] || return 0

    # Preserve component versions while translating repositories and packaging suffixes.
    local replacements=
    replacements="$(cat <<'SED'
/^[[:space:]]*#/b
s~(^|[[:space:]"'=])docker\.io/rook/ceph:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/rook-ceph:\2~g
s~(^|[[:space:]"'=])quay\.io/ceph/ceph:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/ceph:\2~g
s~(^|[[:space:]"'=])quay\.io/cephcsi/cephcsi:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/cephcsi:\2~g
s~(^|[[:space:]"'=])quay\.io/cephcsi/ceph-csi-operator:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/ceph-csi-operator:\2~g
s~(^|[[:space:]"'=])registry\.k8s\.io/sig-storage/csi-node-driver-registrar:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csi-node-driver-registrar:\2~g
s~(^|[[:space:]"'=])registry\.k8s\.io/sig-storage/csi-resizer:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csi-resizer:\2~g
s~(^|[[:space:]"'=])registry\.k8s\.io/sig-storage/csi-provisioner:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csi-provisioner:\2~g
s~(^|[[:space:]"'=])registry\.k8s\.io/sig-storage/csi-snapshotter:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csi-snapshotter:\2~g
s~(^|[[:space:]"'=])registry\.k8s\.io/sig-storage/csi-attacher:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csi-attacher:\2~g
s~(^|[[:space:]"'=])registry\.k8s\.io/sig-storage/csi-snapshot-metadata:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csi-snapshot-metadata:\2~g
s~(^|[[:space:]"'=])quay\.io/csiaddons/k8s-sidecar:(v?[0-9][[:alnum:]._-]*)(@sha256:[[:xdigit:]]+)?~\1docker.io/kurlsh/csiaddons-k8s-sidecar:\2~g
SED
)"
    # Use the same file list for verification and rewriting to keep them aligned.
    local files=() file=
    while IFS= read -r -d '' file; do
        files+=("$file")
    done < <(find "$dir" -type f \( -name Manifest -o -name '*.yaml' -o -name '*.sh' \) -print0)
    bash ../../../bin/verify-securebuild-images.sh "$dir/Manifest" "$replacements" "${files[@]}" || return 1
    sed -i -E "$replacements" "${files[@]}"
}

# get_latest_version prints the newest patch of the minor after the newest Rook
# version in kURL, since Rook upgrades cannot skip minors. If that minor has no
# release yet, it prints the newest patch of the current minor.
function get_latest_version() {
    local current=
    current="$(find ../ -maxdepth 1 -type d -printf '%P\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
    if [ -z "$current" ]; then
        echo "failed to find an existing Rook version in addons/rook" >&2
        return 1
    fi
    local major=
    major="$(echo "$current" | cut -d. -f1)"
    local minor=
    minor="$(echo "$current" | cut -d. -f2)"

    local search=
    if ! search="$(helm search repo rook-release/rook-ceph --versions)"; then
        echo "failed to list rook-ceph chart versions" >&2
        return 1
    fi
    local versions=
    versions="$(echo "$search" | grep -F 'rook-release/rook-ceph ' | awk '{ print $2 }' | sed 's/^v//' || true)"

    local latest=
    latest="$(echo "$versions" | grep -E "^${major}\.$((minor + 1))\.[0-9]+$" | sort -V | tail -n 1 || true)"
    if [ -z "$latest" ]; then
        latest="$(echo "$versions" | grep -E "^${major}\.${minor}\.[0-9]+$" | sort -V | tail -n 1 || true)"
    fi
    if [ -z "$latest" ]; then
        echo "failed to find a rook-ceph chart for ${major}.$((minor + 1)) or ${major}.${minor}" >&2
        return 1
    fi
    echo "$latest"
}

# rook_csi_images prints the CSI sidecar images for the Rook version being
# generated. Rook <= 1.20 pinned them as quoted image refs in
# deploy/examples/operator.yaml (e.g. provisioner: "registry.k8s.io/...:v1.2.3").
# Rook 1.21+ leaves them empty and lets the ceph-csi-operator subchart use its
# compiled-in defaults (internal/controller/defaults.go), so fall back to
# extracting them from the ceph-csi-operator release found in the rendered
# operator deployment.
function rook_csi_images() {
    local dir="$1"
    local github_content_url="$2"

    # transport failures must fail loudly, not fall through as "no images"
    local operator_yaml=
    if ! operator_yaml="$(curl -fsSL "${github_content_url}/deploy/examples/operator.yaml")"; then
        echo "failed to download rook v${VERSION} operator.yaml" >&2
        return 1
    fi
    local images=
    images="$(echo "${operator_yaml}" | grep -oE '"[^"]+/[^"]+:[^"]+"' || true)"
    # gate on CSI images actually being found, not just any quoted ref, so an
    # operator.yaml that no longer pins the sidecars cannot ship a Manifest
    # silently missing them. csi-provisioner is pinned by every rook release.
    if ! echo "${images}" | grep -q 'csi-provisioner'; then
        local csi_operator_version=
        csi_operator_version="$(grep -m1 -oE 'quay\.io/cephcsi/ceph-csi-operator:[^" ]+' "${dir}/operator/deployment.yaml" | cut -d: -f2 || true)"
        if [ -z "$csi_operator_version" ]; then
            echo "failed to find CSI images in operator.yaml and no ceph-csi-operator image in deployment.yaml" >&2
            return 1
        fi
        local defaults_go=
        if ! defaults_go="$(curl -fsSL "https://raw.githubusercontent.com/ceph/ceph-csi-operator/${csi_operator_version}/internal/controller/defaults.go")"; then
            echo "failed to download ceph-csi-operator ${csi_operator_version} defaults.go" >&2
            return 1
        fi
        images="$(echo "${defaults_go}" | sed -n '/imageDefaults/,/^}/p' | grep -oE '"[^"]+/[^"]+:[^"]+"' || true)"
        if ! echo "${images}" | grep -q 'csi-provisioner'; then
            echo "failed to extract CSI images from ceph-csi-operator ${csi_operator_version} defaults.go" >&2
            return 1
        fi
    fi
    echo "$images" | sed -E 's/"([^\/]+\/)?([^\/]+)\/([^:]+):([^" ]+)"/image \2-\3 \1\2\/\3:\4/'
}

# rook_csi_image_set fills the CSI image-set ConfigMap. From Rook 1.21 the
# rook-ceph chart renders its image keys empty, so ceph-csi-operator would pull
# its compiled-in upstream images, which airgap installs do not have. Set every
# key ceph-csi-operator reads to its default image, so use_securebuild_images
# rewrites them to the SecureBuild images bundled in the Manifest.
function rook_csi_image_set() {
    local dir="$1"

    [ "$(printf '%s\n' "1.21.0" "$VERSION" | sort -V | head -n 1)" = "1.21.0" ] || return 0

    # The YAML check below runs `yq e`, from mikefarah yq v4 or later.
    if ! printf 'a: 1\n' | yq e '.' - > /dev/null 2>&1; then
        echo "yq v4 or later from https://github.com/mikefarah/yq is required to generate Rook ${VERSION}" >&2
        return 1
    fi

    local csi_operator_version=
    csi_operator_version="$(grep -m1 -oE 'quay\.io/cephcsi/ceph-csi-operator:[^" ]+' "${dir}/operator/deployment.yaml" | cut -d: -f2 || true)"
    if [ -z "$csi_operator_version" ]; then
        echo "failed to find the ceph-csi-operator image in ${dir}/operator/deployment.yaml" >&2
        return 1
    fi
    local defaults_go=
    if ! defaults_go="$(curl -fsSL "https://raw.githubusercontent.com/ceph/ceph-csi-operator/${csi_operator_version}/internal/controller/defaults.go")"; then
        echo "failed to download ceph-csi-operator ${csi_operator_version} defaults.go" >&2
        return 1
    fi
    # "key": "image" pairs, where key is the image-set ConfigMap key
    local images=
    images="$(echo "${defaults_go}" | sed -n '/imageDefaults/,/^}/p' | sed -nE 's~^[[:space:]]*"([^"]+)":[[:space:]]*"([^"]+)",?[[:space:]]*(//.*)?$~\1 \2~p')"
    if [ -z "$images" ]; then
        echo "failed to extract CSI images from ceph-csi-operator ${csi_operator_version} defaults.go" >&2
        return 1
    fi

    # Edit only the image-set ConfigMap: fill its empty keys and add any key the
    # chart does not render, such as snapshot-metadata.
    local configmap="${dir}/operator/configmap.yaml"
    local tmp=
    tmp="$(mktemp)"
    if ! awk '
        FNR == NR { image[$1] = $2; keys[++n] = $1; next }
        # emit prints a line and counts the image-set keys it writes, and how
        # many of them have a value, for the check at the end.
        function emit(line,   k) {
            print line
            if (in_set && line ~ /^  [[:alnum:]_-]+:/) {
                k = line; sub(/^  /, "", k); sub(/:.*/, "", k)
                total[k]++
                if (line ~ /^  [[:alnum:]_-]+: "[^"]+"$/) filled[k]++
            }
        }
        function add_missing(   i) {
            for (i = 1; i <= n; i++) if (!(keys[i] in seen)) emit("  " keys[i] ": \"" image[keys[i]] "\"")
            in_data = 0
        }
        function check(   i) {
            for (i = 1; i <= n; i++) {
                if (total[keys[i]] != 1 || filled[keys[i]] != 1) {
                    print "image-set key " keys[i] " is not set exactly once" > "/dev/stderr"; failed = 1
                }
            }
        }
        in_data && !/^  [[:alnum:]_-]+: / { add_missing() }
        /^---/ { if (in_set) check(); in_set = 0 }
        $0 == "  name: rook-csi-operator-image-set-configmap" { in_set = 1; found = 1 }
        in_set && $0 == "data:" { in_data = 1; emit($0); next }
        in_data && /^  [[:alnum:]_-]+: / {
            key = $1; sub(/:$/, "", key); seen[key] = 1
            if ($0 == "  " key ": \"\"") {
                if (!(key in image)) { print "no ceph-csi-operator default image for image-set key " key > "/dev/stderr"; failed = 1 }
                else { emit("  " key ": \"" image[key] "\""); next }
            }
        }
        { emit($0) }
        END {
            if (in_data) add_missing()
            if (in_set) check()
            if (!found) { print "image-set ConfigMap rook-csi-operator-image-set-configmap not found" > "/dev/stderr"; failed = 1 }
            exit failed
        }
    ' <(echo "$images") "$configmap" > "$tmp"; then
        echo "failed to fill the CSI image-set ConfigMap in ${configmap}" >&2
        rm -f "$tmp"
        return 1
    fi
    if ! yq e '.' "$tmp" > /dev/null; then
        echo "generated ${configmap} is not valid YAML" >&2
        rm -f "$tmp"
        return 1
    fi
    cat "$tmp" > "$configmap"
    rm -f "$tmp"
}

# rook_csi_drivers renders the ceph-csi-drivers chart into csi/. Rook 1.20+ no
# longer creates the CSI OperatorConfig, Driver CRs or driver ServiceAccounts and
# RBAC, and expects them from this chart. The chart version follows the
# ceph-csi-operator release bundled with the rook-ceph chart.
function rook_csi_drivers() {
    local dir="$1"
    local github_content_url="$2"

    [ "$(printf '%s\n' "1.20.0" "$VERSION" | sort -V | head -n 1)" = "1.20.0" ] || return 0

    local csi_operator_version=
    csi_operator_version="$(grep -m1 -oE 'quay\.io/cephcsi/ceph-csi-operator:[^" ]+' "${dir}/operator/deployment.yaml" | cut -d: -f2 || true)"
    if [ -z "$csi_operator_version" ]; then
        echo "failed to find the ceph-csi-operator image in ${dir}/operator/deployment.yaml" >&2
        return 1
    fi

    helm repo add ceph-csi-operator https://ceph.github.io/ceph-csi-operator
    helm repo update ceph-csi-operator

    local rook_values=
    rook_values="$(mktemp)"
    if ! curl -fsSL -o "$rook_values" "${github_content_url}/deploy/charts/ceph-csi-drivers/values.yaml"; then
        echo "failed to download rook v${VERSION} ceph-csi-drivers values.yaml" >&2
        rm -f "$rook_values"
        return 1
    fi

    mkdir -p "${dir}/csi"
    if ! helm template ceph-csi-drivers ceph-csi-operator/ceph-csi-drivers --version "${csi_operator_version#v}" \
            -n rook-ceph --values "$rook_values" --values ./csi-drivers-values.yaml > "${dir}/csi/drivers.yaml"; then
        echo "failed to render ceph-csi-drivers ${csi_operator_version#v}" >&2
        rm -f "$rook_values"
        return 1
    fi
    rm -f "$rook_values"
    printf 'resources:\n- drivers.yaml\n' > "${dir}/csi/kustomization.yaml"
}

function generate() {
    local dir="../${VERSION}"

    # make the base set of files
    mkdir -p "${dir}"
    cp -r base/* "${dir}/"

    # run the helm commands
    helm repo add rook-release https://charts.rook.io/release
    helm repo update

    local search=
    if ! search="$(helm search repo rook-release/rook-ceph --versions)"; then
        echo "failed to list rook-ceph chart versions" >&2
        return 1
    fi
    # charts up to 1.20 are published with a "v" prefix, later ones without
    local chart_version="${VERSION}"
    if awk -v want="v${VERSION}" '$2 == want { found = 1 } END { exit !found }' <<< "$search"; then
        chart_version="v${VERSION}"
    fi

    # split operator files
    helm template replaceme rook-release/rook-ceph --version "${chart_version}" --values ./values.yaml -n rook-ceph --include-crds > "${dir}/operator/combined.yaml"
    # remove non-utf8 characters
    sed -i 's/–/-/g' "${dir}/operator/combined.yaml"
    sed -i 's/[“”]/"/g' "${dir}/operator/combined.yaml"
    split_resources "${dir}/operator/combined.yaml" "${dir}/operator" "${dir}/operator/kustomization.yaml"
    rm "${dir}/operator/combined.yaml"

    # apply crds separately
    sed -i '/^- resources\.yaml$/d' "${dir}/operator/kustomization.yaml"
    mv "${dir}/operator/resources.yaml" "${dir}/crds.yaml"

    local github_content_url="https://raw.githubusercontent.com/rook/rook/v${VERSION}"

    # download additional operator resources
    curl -fsSL -o "${dir}/operator/toolbox.yaml" "${github_content_url}/deploy/examples/toolbox.yaml"
    insert_resources "${dir}/operator/kustomization.yaml" "toolbox.yaml"

    rook_csi_drivers "${dir}" "${github_content_url}"

    # download cluster resources
    curl -fsSL -o "${dir}/cluster/cephfs/cephfs-storageclass.yaml" "${github_content_url}/deploy/examples/csi/cephfs/storageclass.yaml"
    # change CephFilesystem name from myfs to rook-shared-fs
    sed -i 's/myfs/rook-shared-fs/g' "${dir}/cluster/cephfs/cephfs-storageclass.yaml"
    curl -fsSL -o "${dir}/cluster/cluster.yaml" "${github_content_url}/deploy/examples/cluster.yaml"
    insert_resources "${dir}/cluster/kustomization.yaml" "cluster.yaml"
    curl -fsSL -o "${dir}/cluster/cephfs/filesystem.yaml" "${github_content_url}/deploy/examples/filesystem.yaml"
    # change CephFilesystem name from myfs to rook-shared-fs
    sed -i 's/myfs/rook-shared-fs/g' "${dir}/cluster/cephfs/filesystem.yaml"
    curl -fsSL -o "${dir}/cluster/object.yaml" "${github_content_url}/deploy/examples/object.yaml"
    insert_resources "${dir}/cluster/kustomization.yaml" "object.yaml"
    curl -fsSL -o "${dir}/cluster/tmpl-rbd-storageclass.yaml" "${github_content_url}/deploy/examples/csi/rbd/storageclass.yaml"
    sed -i 's/`/'"'"'/g' "${dir}/cluster/tmpl-rbd-storageclass.yaml" # escape backtics because they do not eval well
    sed -i -E "s/^( *)name: rook-ceph-block/\1name: \"\$\{STORAGE_CLASS:-default\}\"/" "${dir}/cluster/tmpl-rbd-storageclass.yaml"

    local ceph_image=
    ceph_image="$(grep ' image: '  "${dir}/cluster/cluster.yaml" | sed -E 's/ *image: "*([^" ]+).*/\1/')"

    sed -i "s/__CEPH_IMAGE__/$(echo "${ceph_image}" | sed 's/\//\\\//g')/" "${dir}/install.sh"
    sed -i "s/__ROOK_VERSION__/${VERSION}/" "${dir}/host-preflight.yaml"

    sed -i -E 's/( *)image: "*([^\/]+\/)?([^\/]+)\/([^:]+):([^" ]+).*/\1image: '"$(echo "${ceph_image}" | sed 's/\//\\\//g')"'/' "${dir}/operator/toolbox.yaml"

    # get images in files
    {   grep ' image: '  "${dir}/operator/deployment.yaml" | sed -E 's/ *image: "*([^\/]+\/)?([^\/]+)\/([^:]+):([^" ]+).*/image \2-\3 \1\2\/\3:\4/' ; \
        grep ' image: '  "${dir}/cluster/cluster.yaml" | sed -E 's/ *image: "*([^\/]+\/)?([^\/]+)\/([^:]+):([^" ]+).*/image \2-\3 \1\2\/\3:\4/' ; \
        rook_csi_images "${dir}" "${github_content_url}" ; \
    } >> "${dir}/Manifest"
    rook_csi_image_set "${dir}"
    use_securebuild_images
}

function split_resources() {
    local combined="$1"
    local outdir="$2"
    local kustomization_file="$3"
    local tmpdir=
    tmpdir="$(mktemp -d -p "$outdir")"
    csplit --quiet --prefix="$tmpdir/out" -b ".%03d.yaml" "$combined" "/^---$/+1" "{*}"
    local files=("$tmpdir"/*.yaml)
    # reverse iterate over files so they are in order in kustomize resources
    for ((i=${#files[@]}-1; i>=0; i--)); do
        local tmpfile="${files[$i]}"
        if grep -q "# Source: " "$tmpfile" ; then
            local source=
            source="$(basename "$(grep "# Source: " "$tmpfile" | sed 's/# Source: //')")"
            local filename="$outdir/$source"
            if [ ! -f "$filename" ]; then
                insert_resources "$kustomization_file" "$(basename "$filename")"
            fi
            if [ -s "${filename}" ]; then
                echo "---" >> "${filename}"
            fi
            cat "${tmpfile}" >> "${filename}"
        fi
    done
    rm -rf "$tmpdir"
}

function insert_resources() {
    local kustomization_file="$1"
    local resource_file="$2"

    if ! grep -q "resources:" "$kustomization_file"; then
        echo "resources:" >> "$kustomization_file"
    fi

    sed -i "/resources:.*/a - $resource_file" "$kustomization_file"
}

function add_as_latest() {
    if ! sed '0,/cron-rook-update/d' ../../../web/src/installers/versions.js | sed '/\],/,$d' | grep -q "${VERSION}" ; then
        sed -i "/cron-rook-update/a\    \"${VERSION}\"\," ../../../web/src/installers/versions.js
    fi
}

function generate_step_versions() {
    local steps=()
    local version=
    local max_minor=0
    while read -r version; do
        if ! echo "$version" | grep -Eq '[[:digit:]]+\.[[:digit:]]+\.[[:digit:]]+' ; then
            continue
        fi
        local step_minor=
        step_minor="$(echo "$version" | cut -d. -f2)"
        steps[$step_minor]="$version"
        ((step_minor > max_minor)) && max_minor="$step_minor"
    done <<< "$(find ../ -maxdepth 1 -type d -printf '%P\n' | sort -V)"
    for (( version=0; version <= max_minor; version++ )); do
        [ "${steps[version]+abc}" ] && continue
        steps[$version]="0.0.0"
    done

    sed -i 's|^ROOK_STEP_VERSIONS=(.*|ROOK_STEP_VERSIONS=('"${steps[*]}"')|' ../../../hack/testdata/manifest/clean
    sed -i 's|^ROOK_STEP_VERSIONS=(.*|ROOK_STEP_VERSIONS=('"${steps[*]}"')|' ../../../scripts/Manifest
}

# update_testgrid_upgrade_from moves the "Upgrade from X.Y.x" Testgrid test to the minor
# before $VERSION, since Rook upgrades cannot skip minors. It never moves the test back,
# so regenerating an older patch with --version leaves it alone.
function update_testgrid_upgrade_from() {
    local spec="testgrid/k8s-docker.yaml"
    local major=
    local minor=
    major="$(echo "$VERSION" | cut -d. -f1)"
    minor="$(echo "$VERSION" | cut -d. -f2)"
    local target="${major}.$((minor - 1))"

    if ! grep -Eq "^${major}\.$((minor - 1))\.[0-9]+$" <<< "$(find ../ -maxdepth 1 -type d -printf '%P\n')" ; then
        echo "no Rook ${target}.x add-on found, not updating the Testgrid upgrade test" >&2
        return
    fi

    local names=
    names="$(grep -E '^- name: Upgrade from [0-9]+\.[0-9]+\.x$' "$spec" || true)"
    if [ "$(echo "$names" | grep -c .)" != "1" ]; then
        echo "expected one 'Upgrade from X.Y.x' test in $spec, not updating it" >&2
        return
    fi
    local current=
    current="$(echo "$names" | sed -E 's/^- name: Upgrade from ([0-9]+\.[0-9]+)\.x$/\1/')"

    if [ "$(printf '%s\n' "$current" "$target" | sort -V | tail -n 1)" = "$current" ]; then
        return
    fi

    # Only touch the upgrade test's own block: from its name line up to the next test.
    sed -i -E "/^- name: Upgrade from ${current//./\\.}\.x$/,/^- name: /{
        s/^- name: Upgrade from ${current//./\\.}\.x$/- name: Upgrade from ${target}.x/
        s/^( +version: )\"${current//./\\.}\.x\"$/\1\"${target}.x\"/
    }" "$spec"
}

function parse_flags() {
    for i in "$@"; do
        case ${1} in
            --force)
                force_flag="1"
                shift
                ;;
            --version=*)
                version_flag="${i#*=}"
                shift
                ;;
            *)
                echo "Unknown flag $1"
                exit 1
                ;;
        esac
    done
}

function main() {
    local force_flag=
    local version_flag=

    parse_flags "$@"

    local VERSION="$version_flag"
    if [ -z "$VERSION" ]; then
        helm repo add rook-release https://charts.rook.io/release
        helm repo update
        VERSION="$(get_latest_version)"
    fi

    if [ -d "../$VERSION" ]; then
        if [ "$force_flag" == "1" ]; then
            echo "forcibly updating existing version of Rook"
            rm -rf "../$VERSION"
        else
            echo "not updating existing version of Rook"
            return
        fi
    fi

    generate

    add_as_latest

    generate_step_versions

    update_testgrid_upgrade_from

    echo "rook_version=$VERSION" >> "$GITHUB_OUTPUT"
}

main "$@"
