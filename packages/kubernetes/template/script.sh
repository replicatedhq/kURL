#!/bin/bash

set -euo pipefail

# list_supported_minors: the minor set comes from the Dockerfile.1<minor> files (see add-minor.sh)
# shellcheck source=packages/kubernetes/template/minors.sh
. "$(dirname "${BASH_SOURCE[0]}")/minors.sh"

# versions_js_path prints the path of web/src/installers/versions.js relative to the template dir.
# KURL_VERSIONS_JS overrides it (used by tests).
function versions_js_path() {
    echo "${KURL_VERSIONS_JS:-../../../web/src/installers/versions.js}"
}

# versions_js_kubernetes_section prints the kubernetes array of versions.js ($1).
function versions_js_kubernetes_section() {
    sed -n '/^[[:space:]]*kubernetes: \[/,/^[[:space:]]*\],/p' "$1"
}

# minor_in_versions_js succeeds when the kubernetes array of versions.js ($2) lists a 1.<minor>.x version.
function minor_in_versions_js() {
    versions_js_kubernetes_section "$2" | grep -Eq "\"1\.${1}\.[0-9]+\""
}

# Populate VERSIONS array with the latest patch of every kURL-supported minor (one per Dockerfile.1<minor>)
# that both the upstream package repository (kubelet, kubectl) and SecureBuild (kubeadm) have.
# SecureBuild often builds a patch some days after upstream. Taking only the newest upstream patch
# would then skip the minor, even when SecureBuild has a patch newer than the one kURL lists.
# Minors not yet listed in versions.js (scaffolded by add-minor.sh) are skipped: the first patch of a new
# minor is added by the add-kubernetes-minor skill (script.sh 1.N.P), not by the patch cron.
VERSIONS=()
function find_available_versions() {
    local versions_js=
    versions_js="$(versions_js_path)"
    if [ ! -f "$versions_js" ]; then
        echo "versions.js not found at $versions_js" >&2
        return 1
    fi
    # "minor not listed" below must mean exactly that, not that versions.js changed shape and the
    # kubernetes array was not found
    if ! versions_js_kubernetes_section "$versions_js" | grep -Eq '"1\.[0-9]+\.[0-9]+"'; then
        echo "ERROR: no kubernetes versions found in the kubernetes array of $versions_js" >&2
        return 1
    fi
    local minors=()
    mapfile -t minors < <(list_supported_minors .)
    if [ ${#minors[@]} -eq 0 ]; then
        echo "No Dockerfile.1<minor> files found in $(pwd)" >&2
        return 1
    fi

    # a directory: download_securebuild_apkindex also writes the .tar.gz next to the index
    local apkdir=
    apkdir="$(mktemp -d)" || return 1
    local apkindex="$apkdir/APKINDEX"
    if ! download_securebuild_apkindex "$apkindex"; then
        rm -rf "$apkdir"
        return 1
    fi

    local minor=
    for minor in "${minors[@]}"; do
        if ! minor_in_versions_js "$minor" "$versions_js"; then
            echo "Kubernetes 1.${minor} is not listed in versions.js yet, skipping (added by the add-kubernetes-minor skill)"
            continue
        fi
        # A minor listed in versions.js must resolve to a version: a failed build or an empty or failed
        # package listing is an error, not a silent skip that would leave the minor without patch updates.
        if ! docker build -t "k8s1${minor}" - < "Dockerfile.1${minor}"; then
            echo "ERROR: building the Kubernetes 1.${minor} package image failed (Dockerfile.1${minor})" >&2
            rm -rf "$apkdir"
            return 1
        fi
        local apt_list=
        local apt_err=
        local rc=0
        apt_err="$(mktemp)"
        apt_list="$(docker run --rm "k8s1${minor}" apt list -a kubelet 2>"$apt_err")" || rc=$?
        if [ "$rc" -ne 0 ]; then
            echo "ERROR: listing kubelet versions for Kubernetes 1.${minor} failed (docker run k8s1${minor}, exit $rc):" >&2
            tail -n 20 "$apt_err" >&2
            rm -rf "$apt_err" "$apkdir"
            return 1
        fi
        rm -f "$apt_err"
        local versions=()
        mapfile -t versions < <(printf '%s\n' "$apt_list" | grep -Eo "1\.${minor}\.[0-9]+" | sort -rV | uniq)
        if [ ${#versions[@]} -eq 0 ]; then
            echo "ERROR: no kubelet 1.${minor}.x versions found in the Kubernetes 1.${minor} package repository" >&2
            rm -rf "$apkdir"
            return 1
        fi
        # the newest upstream patch SecureBuild also has. If it has none, keep the newest upstream
        # patch: generate_version_directory then reports it as missing from SecureBuild.
        local picked="${versions[0]}"
        local securebuild_versions=
        securebuild_versions="$(apkindex_versions "$apkindex" "kubeadm-1.${minor}")"
        local version=
        for version in "${versions[@]}"; do
            if grep --quiet --line-regexp --fixed-strings "$version" <<< "$securebuild_versions"; then
                picked="$version"
                break
            fi
        done
        if [ "$picked" != "${versions[0]}" ]; then
            echo "SecureBuild has no kubeadm ${versions[0]} yet, using ${picked} for Kubernetes 1.${minor}"
        fi
        echo "Found latest version for Kubernetes 1.${minor}: ${picked}"
        VERSIONS+=("${picked}")
    done
    rm -rf "$apkdir"

    echo "Found ${#VERSIONS[*]} versions for Kubernetes: ${VERSIONS[*]:-}"
}

# SecureBuild's APK repository. bin/save-manifest-assets.sh uses the same one for "apk" lines.
SECUREBUILD_APK_REPO="https://apk.cve0.io"
# generate_version_directory's status when SecureBuild has not built the version yet. Not 1 or 2,
# which any failing command can return.
SECUREBUILD_MISSING_RC=10
# SecureBuild's APK signing key, committed (see bin/save-manifest-assets.sh). An absolute path,
# because main changes directory.
SECUREBUILD_APK_KEY="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../bin/securebuild" && pwd)/cve0-signing.rsa.pub"

# download_securebuild_apkindex writes the x86_64 APKINDEX of the SecureBuild APK repository to a
# file ($1). It is only used to pick versions: the build checks the index signature when it
# installs the packages.
function download_securebuild_apkindex() {
    local dest="$1"
    local url="${SECUREBUILD_APK_REPO}/x86_64/APKINDEX.tar.gz"
    local rc=0
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 300 --retry 2 -o "$dest.tar.gz" "$url" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: failed to download the SecureBuild APK index from ${url} (curl exit $rc)" >&2
        return 1
    fi
    local tar_err=
    tar_err="$(mktemp)"
    tar -xzOf "$dest.tar.gz" APKINDEX > "$dest" 2>"$tar_err" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: failed to extract APKINDEX from ${url} (tar exit $rc):" >&2
        tail -n 20 "$tar_err" >&2
        rm -f "$tar_err"
        return 1
    fi
    rm -f "$tar_err"
    if [ ! -s "$dest" ]; then
        echo "ERROR: no APKINDEX in ${url}" >&2
        return 1
    fi
}

# apkindex_versions prints the versions of an APK package ($2) listed in an APKINDEX file ($1),
# without the -rN revision, newest first and once each. An APKINDEX has one block of lines per
# package build, separated by blank lines, for example:
#   P:kubeadm-1.37
#   V:1.37.4-r0
# so 1.37.4-r0 and 1.37.4-r1 both print as 1.37.4.
function apkindex_versions() {
    local index="$1" package="$2"
    awk -v package="$package" '
        /^P:/ { name = substr($0, 3) }
        /^V:/ { version = substr($0, 3) }
        /^$/  { if (name == package) print version; name = ""; version = "" }
        END   { if (name == package) print version }
    ' "$index" | sed 's/-r[0-9]*$//' | sort -rV | uniq
}

# securebuild_kubeadm_images prints "kubeadm config images list" for a version ($2) of the SecureBuild
# kubeadm APK package ($1), the kubeadm the hosts run. It runs in a container: apk checks the index
# signature with the committed key, and kubeadm sees none of this runner's environment.
function securebuild_kubeadm_images() {
    local package="$1" version="$2"
    local key=
    key="$(cat "$SECUREBUILD_APK_KEY")" || return 1
    # the package, version, repository and key are $1 to $4 of the inner script, not pasted into it
    # shellcheck disable=SC2016 # expanded by the inner sh
    # It installs the newest <version>-r<N> with "=", like bin/save-manifest-assets.sh: "~" is not exact.
    local list_script='
        set -eo pipefail
        mkdir -p /keys /root-fs
        printf "%s\n" "$4" > /keys/cve0-signing.rsa.pub
        opts="--root /root-fs --no-cache --arch x86_64 --repositories-file /dev/null --repository $3 --keys-dir /keys"
        apk add --quiet $opts --initdb --no-scripts >&2
        # newest -rN of exactly version $2: "~" would also take 1.37.4.1 or 1.37.4_rc1 for 1.37.4
        rev="$(apk search $opts -x -a "$1" \
            | awk -v prefix="$1-$2-r" "index(\$0, prefix) == 1 && substr(\$0, length(prefix) + 1) ~ /^[0-9]+\$/ { print substr(\$0, length(prefix) + 1) }" \
            | sort -n | tail -n 1)"
        if [ -z "$rev" ]; then
            echo "no $1 $2-r<N> in $3" >&2
            exit 1
        fi
        apk add --quiet $opts --no-scripts "$1=$2-r$rev" >&2
        /root-fs/usr/bin/kubeadm config images list --kubernetes-version="$2"'
    docker run --rm --platform linux/amd64 alpine:3.25 \
        /bin/sh -c "$list_script" sh "$package" "$version" "$SECUREBUILD_APK_REPO" "$key" < /dev/null
}

# sha256_of prints the sha256 hex digest of a file
function sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{ print $1 }'
    else
        shasum -a 256 "$1" | awk '{ print $1 }'
    fi
}

# download_kubeadm downloads the linux/amd64 kubeadm binary for a version into a directory and
# verifies it against the published sha256 before making it executable.
function download_kubeadm() {
    local version="$1"
    local dir="$2"
    local url="https://dl.k8s.io/release/v${version}/bin/linux/amd64/kubeadm"

    local rc=0
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 600 -o "$dir/kubeadm" "$url" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: failed to download kubeadm v${version} from ${url} (curl exit $rc)" >&2
        rm -f "$dir/kubeadm"
        return 1
    fi

    # a failed fetch is a transport error, reported as such; only a fetched file that isn't a
    # sha256 is an invalid published checksum
    local checksum=
    checksum="$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 60 "${url}.sha256")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: failed to fetch the kubeadm v${version} checksum from ${url}.sha256 (curl exit $rc)" >&2
        rm -f "$dir/kubeadm"
        return 1
    fi
    local expected=
    expected="$(printf '%s\n' "$checksum" | awk '{ print $1; exit }')"
    if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        echo "ERROR: invalid sha256 published for kubeadm v${version}: '${expected}'" >&2
        rm -f "$dir/kubeadm"
        return 1
    fi
    local actual=
    actual="$(sha256_of "$dir/kubeadm")"
    if [ "$actual" != "$expected" ]; then
        echo "ERROR: kubeadm v${version} sha256 mismatch: expected ${expected}, got ${actual}" >&2
        rm -f "$dir/kubeadm"
        return 1
    fi
    if ! chmod +x "$dir/kubeadm"; then
        echo "ERROR: failed to make kubeadm v${version} executable" >&2
        rm -f "$dir/kubeadm"
        return 1
    fi
}

# use_securebuild_images rewrites upstream images to SecureBuild ones in a Manifest (default
# ../<version>/Manifest) and copies the override files into a directory (default ../<version>/),
# when ./securebuild-<version> exists.
function use_securebuild_images() {
    local version="$1"
    local manifest="${2:-../$version/Manifest}"
    local dest="${3:-../$version}"

    # Keep old Kubernetes packages unchanged; future releases require a published SB pause tag.
    if [ "$(printf '%s\n' "1.36.5" "$version" | sort -V | head -n 1)" = "1.36.5" ]; then
        local upstream_pause= pause_image=
        upstream_pause="$(awk '$1 == "image" && $2 == "pause" {print $3; exit}' "$manifest")"
        case "$upstream_pause" in
            registry.k8s.io/pause:*) pause_image="docker.io/kurlsh/pause:${upstream_pause#registry.k8s.io/pause:}" ;;
            docker.io/kurlsh/pause:*) pause_image="$upstream_pause" ;;
        esac
        if [ -n "$pause_image" ]; then
            # Upstream image digests cannot identify a rebuilt SecureBuild image.
            pause_image="${pause_image%%@*}"
            if ! docker manifest inspect "$pause_image" >/dev/null; then
                echo "Cannot verify SecureBuild pause image $pause_image. Publish this tag before generating Kubernetes $version." >&2
                return 1
            fi
            sed -i "s|^image pause .*|image pause $pause_image|" "$manifest"
        fi
    fi

    local securebuild_dir="./securebuild-${version}"
    [ -d "$securebuild_dir" ] || return 0

    # explicit returns: callers check the status, which turns errexit off in here
    local name= image= upstream_image=
    while read -r name image upstream_image; do
        sed -i "s|$upstream_image|$image|" "$manifest" || return 1
    done < "$securebuild_dir/kubeadm-image-overrides" || return 1

    local workload= container=
    while read -r workload container image upstream_image; do
        sed -i "s|$upstream_image|$image|" "$manifest" || return 1
    done < "$securebuild_dir/image-overrides" || return 1

    cp -r "$securebuild_dir"/* "$dest/"
}

# install_files installs "<src> <dest>" pairs as 0644 files in two passes: every source is first
# copied to a temp file next to its destination, then all are renamed into place, in order. A failure
# while staging removes the temp files and leaves every destination as it was. The renames are not
# rolled back: if one fails (rare, as each stays in its own directory), earlier destinations are
# already replaced and the rest are left as they were.
function install_files() {
    local staged=()
    local dests=()
    local src=
    local dest=
    local tmp=
    while [ "$#" -ge 2 ]; do
        src="$1"
        dest="$2"
        shift 2
        if ! tmp="$(mktemp "$(dirname "$dest")/.${dest##*/}.XXXXXX")"; then
            echo "ERROR: failed to create a staging file next to ${dest}" >&2
            rm -f ${staged[@]+"${staged[@]}"}
            return 1
        fi
        staged+=("$tmp")
        dests+=("$dest")
        if ! { cat "$src" > "$tmp" && chmod 644 "$tmp"; }; then
            echo "ERROR: failed to install ${dest}" >&2
            rm -f "${staged[@]}"
            return 1
        fi
    done

    local i=
    for i in "${!staged[@]}"; do
        if ! mv "${staged[$i]}" "${dests[$i]}"; then
            echo "ERROR: failed to install ${dests[$i]}" >&2
            rm -f "${staged[@]:$i}"
            return 1
        fi
    done
}

# generate_version_directory writes ../<version>/Manifest and the SecureBuild override files. It
# runs in a subshell so the EXIT trap cleans up its temp files. Everything is built in a temp dir
# and only installed into ../<version>/ once complete, override files first and the Manifest last,
# so a run that fails before the install leaves ../<version>/ as it was (see install_files).
# Explicit returns: main reads the status with ||, which turns errexit off in here.
function generate_version_directory() (
    local version="$1"
    # not local: the EXIT trap runs after the function body (this subshell keeps them contained)
    workdir="$(mktemp -d)" || return 1
    trap 'rm -rf "$workdir"' EXIT

    # kubeadm and crictl run on the hosts, so they come from SecureBuild, not upstream. There is no
    # fallback to upstream: until SecureBuild publishes the version this returns
    # SECUREBUILD_MISSING_RC, which main reports as a failure after generating the other versions.
    # The build (bin/save-manifest-assets.sh) picks the newest -rN revision of the version named here.
    local minor=
    minor="$(echo "$version" | awk -F'.' '{ print $2 }')"
    local apkindex="$workdir/APKINDEX"
    download_securebuild_apkindex "$apkindex" || return 1
    local kubeadm_package="kubeadm-1.${minor}"
    local kubeadm_versions=
    kubeadm_versions="$(apkindex_versions "$apkindex" "$kubeadm_package")"
    if ! grep --quiet --line-regexp --fixed-strings "$version" <<< "$kubeadm_versions"; then
        echo "ERROR: SecureBuild has no kubeadm ${version} (APK ${kubeadm_package} in ${SECUREBUILD_APK_REPO}). Ask SecureBuild to build it, then run this again." >&2
        return "$SECUREBUILD_MISSING_RC"
    fi
    local cri_package="cri-tools-1.${minor}"
    local cri_versions=
    cri_versions="$(apkindex_versions "$apkindex" "$cri_package")"
    # the newest cri-tools of the minor (the list is newest first)
    local criToolsVersion=
    criToolsVersion="$(echo "$cri_versions" | sed -n 1p)"
    if ! [[ "$criToolsVersion" =~ ^1\.${minor}\.[0-9]+$ ]]; then
        echo "ERROR: SecureBuild has no cri-tools for Kubernetes ${version} (APK ${cri_package} in ${SECUREBUILD_APK_REPO}). Ask SecureBuild to build it, then run this again." >&2
        return "$SECUREBUILD_MISSING_RC"
    fi

    # The images come from the SecureBuild kubeadm, the one the hosts run. The upstream kubeadm must
    # list the same images: a difference means SecureBuild changed a default image (coredns, etcd,
    # pause), which needs a person to decide.
    local images=
    local rc=0
    images="$(securebuild_kubeadm_images "$kubeadm_package" "$version")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: SecureBuild kubeadm config images list failed for ${version} (exit $rc)" >&2
        return 1
    fi
    if [ -z "$images" ]; then
        echo "ERROR: SecureBuild kubeadm config images list returned no images for ${version}" >&2
        return 1
    fi

    download_kubeadm "$version" "$workdir" || return 1

    # capture first so a kubeadm failure fails the script. The sha256 check above only catches
    # corruption (the checksum comes from the same origin), so kubeadm runs with an empty
    # environment: no tokens or credentials, and HOME is the temp dir (no ~/.config, ~/.docker, ...).
    local upstream_images=
    upstream_images="$(env -i PATH="$PATH" HOME="$workdir" "$workdir/kubeadm" config images list --kubernetes-version="${version}")" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: kubeadm config images list failed for ${version} (exit $rc)" >&2
        return 1
    fi
    if [ "$images" != "$upstream_images" ]; then
        echo "ERROR: the SecureBuild and upstream kubeadm ${version} list different images:" >&2
        # print both lists, not a diff: diff is missing on some hosts (the RHEL 8 test image)
        echo "upstream:" >&2
        echo "$upstream_images" >&2
        echo "SecureBuild:" >&2
        echo "$images" >&2
        return 1
    fi

    local manifest="$workdir/Manifest"
    : > "$manifest" || return 1
    local image=
    local name=
    while read -r image; do
        [ -n "$image" ] || continue
        # registry.k8s.io/kube-apiserver:v1.20.2 -> kube-apiserver
        name="$(echo "$image" | awk -F':' '{ print $1 }' | awk -F '/' '{ print $2 }')"
        if [ -z "$name" ]; then
            echo "ERROR: could not derive an image name from '${image}'" >&2
            return 1
        fi
        echo "image ${name} ${image}" >> "$manifest" || return 1
    done <<< "$images"

    {
        echo ""
        echo "apk kubeadm ${kubeadm_package} ${version} usr/bin/kubeadm"
        echo "apk crictl-linux-amd64.tar.gz ${cri_package} ${criToolsVersion} usr/bin/crictl"
        echo ""
        echo "asset kustomize-v5.4.3.tar.gz https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.4.3/kustomize_v5.4.3_linux_amd64.tar.gz"
    } >> "$manifest" || return 1

    local overrides="$workdir/securebuild"
    mkdir -p "$overrides" || return 1
    use_securebuild_images "$version" "$manifest" "$overrides" || {
        echo "ERROR: failed to apply SecureBuild images for ${version}" >&2
        return 1
    }

    # the Manifest goes last, so it is renamed into place after the override files it refers to
    mkdir -p "../$version" || return 1
    local pairs=()
    local file=
    for file in "$overrides"/*; do
        [ -f "$file" ] || continue
        pairs+=("$file" "../$version/${file##*/}")
    done
    pairs+=("$manifest" "../$version/Manifest")
    install_files "${pairs[@]}" || return 1
)

# generate_conformance_package writes ../<version>/conformance/Manifest, only once complete.
function generate_conformance_package() {
    local version="$1"

    # --mode quick image
    local images=
    local rc=0
    images="$(docker run --rm --entrypoint e2e.test "registry.k8s.io/conformance:v${version}" --list-images)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: listing conformance images failed (docker run registry.k8s.io/conformance:v${version}, exit $rc)" >&2
        return 1
    fi
    local image=
    image="$(echo "$images" | { grep "nginx" || true; } | sort -n | head -n 1)"
    if [ -z "$image" ]; then
        echo "ERROR: no nginx image found in registry.k8s.io/conformance:v${version} --list-images" >&2
        return 1
    fi
    local name=
    name="$(echo "$image" | awk -F'[/:]' '{ i = 2; for (--i; i >= 0; i--){ printf "%s-",$(NF-i)} print "" }' | sed 's/\./-/' | sed 's/-$//')"
    if [ -z "$name" ]; then
        echo "ERROR: could not derive an image name from '${image}'" >&2
        return 1
    fi

    mkdir -p "../$version/conformance"
    local tmp=
    tmp="$(mktemp)"
    # add conformance image for sonobuoy to manifest
    {
        echo "image conformance registry.k8s.io/conformance:v${version}"
        echo "image $name $image"
    } > "$tmp"
    install_files "$tmp" "../$version/conformance/Manifest" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"

    # The following code would add all conformance images to the manifest but it adds too much to the bundle:
    # sonobuoy_pull_images "$version" || true
    # for image in $(docker run --rm --entrypoint e2e.test "registry.k8s.io/conformance:v${version}" --list-images) ; do
    #     if docker inspect "$image" >/dev/null 2>&1 ; then
    #         echo "image <name> $image" >> "../$version/conformance/Manifest"
    #     fi
    # done
}

function sonobuoy_pull_images() {
    local version="$1"
    local tmpdir="$(mktemp -d)"
    download_sonobuoy "$tmpdir"

    "${tmpdir}/sonobuoy" images pull --kubernetes-version "v${version}"
}

function download_sonobuoy() {
    local tmpdir="$1"
    local sonobuoy_version="$(get_latest_sonobuoy_release_version)"
    curl -sL -o "${tmpdir}/sonobuoy.tar.gz" https://github.com/vmware-tanzu/sonobuoy/releases/download/v${sonobuoy_version}/sonobuoy_${sonobuoy_version}_linux_amd64.tar.gz && \
        tar xzf "${tmpdir}/sonobuoy.tar.gz" -C "${tmpdir}"
}

function get_latest_sonobuoy_release_version() {
    curl -sI https://github.com/vmware-tanzu/sonobuoy/releases/latest | \
        grep -i "^location" | \
        grep -Eo "0\.[0-9]+\.[0-9]+"
}

# versions_minors prints the distinct minors of the VERSIONS entries (1.37.2 -> 37)
function versions_minors() {
    printf '%s\n' ${VERSIONS[@]+"${VERSIONS[@]}"} | awk -F. 'NF == 3 { print $2 }' | sort -rn | uniq
}

# check_versions_js_markers fails unless versions.js has exactly one
# "// cron-kubernetes-update-1<minor>" marker for the minor of every VERSIONS entry, so a version is
# never generated without a place to list it (run add-minor.sh <minor> first for a new minor).
function check_versions_js_markers() {
    local versions_js=
    versions_js="$(versions_js_path)"
    local minor=
    local count=
    for minor in $(versions_minors); do
        count="$(grep -Ec "^[[:space:]]*// cron-kubernetes-update-1${minor}[[:space:]]*\$" "$versions_js" || true)"
        if [ "$count" != "1" ]; then
            echo "ERROR: expected one '// cron-kubernetes-update-1${minor}' marker in ${versions_js}, found ${count}. For a new minor run add-minor.sh ${minor} first." >&2
            return 1
        fi
    done
}

# update_available_versions adds the newest VERSIONS entry of every minor right below its
# "// cron-kubernetes-update-1<minor>" marker in versions.js, unless already listed there.
function update_available_versions() {
    local versions_js=
    versions_js="$(versions_js_path)"
    check_versions_js_markers || return 1
    local minor=
    local latest=
    local listed=
    for minor in $(versions_minors); do
        latest="$(printf '%s\n' ${VERSIONS[@]+"${VERSIONS[@]}"} | grep "^1\.${minor}\." | sort -rV | head -n 1)"
        # everything after the marker up to the end of the kubernetes array
        listed="$(sed "0,/cron-kubernetes-update-1${minor}\b/d" "$versions_js" | sed '/\],/,$d')"
        if ! grep -qF "\"${latest}\"" <<< "$listed" ; then
            sed -i "/cron-kubernetes-update-1${minor}\b/a\    \"${latest}\"\," "$versions_js"
            grep -qF "\"${latest}\"," "$versions_js" || { echo "ERROR: failed to add ${latest} to ${versions_js}" >&2; return 1; }
        fi
    done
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

    sed -i 's|^STEP_VERSIONS=(.*|STEP_VERSIONS=('"${steps[*]}"')|' ../../../hack/testdata/manifest/clean
    sed -i 's|^STEP_VERSIONS=(.*|STEP_VERSIONS=('"${steps[*]}"')|' ../../../scripts/Manifest
}

function main() {
    # relative ../ paths below are relative to the template dir, whatever the caller's cwd
    cd "${KURL_TEMPLATE_DIR:-$(dirname "${BASH_SOURCE[0]}")}"

    VERSIONS=("$@")
    if [ ${#VERSIONS[@]} -eq 0 ]; then
        find_available_versions
    fi
    check_versions_js_markers

    # A version SecureBuild has not built yet (SECUREBUILD_MISSING_RC) is skipped so
    # the other minors still get their update. The run still fails at the end.
    local version=
    local rc=
    local generated=()
    local missing=()
    for version in ${VERSIONS[@]+"${VERSIONS[@]}"}; do
        rc=0
        generate_version_directory "${version}" || rc=$?
        if [ "$rc" -eq "$SECUREBUILD_MISSING_RC" ]; then
            missing+=("${version}")
            continue
        fi
        [ "$rc" -eq 0 ] || return "$rc"
        generate_conformance_package "${version}"
        generated+=("${version}")
    done
    # the +"..." form keeps an empty array from failing set -u on bash 4.2 (CentOS 7)
    VERSIONS=(${generated[@]+"${generated[@]}"})
    echo "kubernetes_version=${VERSIONS[*]:-}" >> "${GITHUB_OUTPUT:-/dev/null}"

    update_available_versions

    generate_step_versions

    # every file is written: the workflow opens the PR even when the run fails below
    echo "complete=true" >> "${GITHUB_OUTPUT:-/dev/null}"
    if [ ${#missing[@]} -gt 0 ]; then
        echo "ERROR: SecureBuild has no kubeadm or cri-tools for Kubernetes ${missing[*]}, skipped. The other versions were generated." >&2
        return 1
    fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
