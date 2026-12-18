#!/bin/bash

set -e

PACKAGE_NAME=$1
MANIFEST_PATH=$2
OUT_DIR=$3

if ! test -f "$MANIFEST_PATH"; then
    echo "$MANIFEST_PATH does not exist"
    exit 1
fi

mkdir -p "$OUT_DIR"

function build_rhel_7() {
    local packages=("$@")
    local outdir="$OUT_DIR/rhel-7"

    mkdir -p "$outdir"

    docker rm -f "rhel-7-$PACKAGE_NAME" 2>/dev/null || true
    # Use the oldest OS minor version supported to ensure that updates required for outdated
    # packages are included.
    docker run \
        --name "rhel-7-$PACKAGE_NAME" \
        centos:7.4.1708 \
        /bin/bash -c "\
            set -x
            yum-config-manager --disable main --disable base --disable extras --disable updates && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/ && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/extras/x86_64/ && \
            curl https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/RPM-GPG-KEY-CentOS-7 > vault.gpg.key && \
            rpm --import vault.gpg.key
            yum update -y ca-certificates && \
            yum install -y epel-release && \
            mkdir -p /packages/archives && \
            yumdownloader --installroot=/tmp/empty-directory --releasever=/ --resolve --destdir=/packages/archives -y ${packages[*]}"
    sudo docker cp "rhel-7-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function build_rhel_7_force() {
    local packages=("$@")
    local outdir="$OUT_DIR/rhel-7-force"

    mkdir -p "$outdir"

    docker rm -f "rhel-7-force-$PACKAGE_NAME" 2>/dev/null || true
    # Use the oldest OS minor version supported to ensure that updates required for outdated
    # packages are included.
    docker run \
        --name "rhel-7-force-$PACKAGE_NAME" \
        centos:7.4.1708 \
        /bin/bash -c "\
            set -x
            yum-config-manager --disable main --disable base --disable extras --disable updates && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/ && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/extras/x86_64/ && \
            curl https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/RPM-GPG-KEY-CentOS-7 > vault.gpg.key && \
            rpm --import vault.gpg.key
            yum update -y ca-certificates && \
            yum install -y epel-release && \
            mkdir -p /packages/archives && \
            yumdownloader --resolve --destdir=/packages/archives -y ${packages[*]}"
    sudo docker cp "rhel-7-force-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function createrepo_rhel_7() {
    local outdir=
    outdir="$(realpath "$OUT_DIR")/rhel-7"

    docker rm -f "rhel-7-createrepo-$PACKAGE_NAME" 2>/dev/null || true
    docker run \
        --name "rhel-7-createrepo-$PACKAGE_NAME" \
        -v "$outdir/archives":/packages/archives \
        centos:7.4.1708 \
        /bin/bash -c "\
            set -x
            yum-config-manager --disable main --disable base --disable extras --disable updates && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/ && \
            curl https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/RPM-GPG-KEY-CentOS-7 > vault.gpg.key && \
            rpm --import vault.gpg.key
            yum install -y createrepo && \
            createrepo /packages/archives"
    sudo docker cp "rhel-7-createrepo-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function build_rhel_8() {
    local packages=("$@")
    local outdir="$OUT_DIR/rhel-8"

    mkdir -p "$outdir"

    docker rm -f "rhel-8-$PACKAGE_NAME" 2>/dev/null || true
    # Use the oldest OS minor version supported to ensure that updates required for outdated
    # packages are included.
    docker run \
        --name "rhel-8-$PACKAGE_NAME" \
        rockylinux:8.5 \
        /bin/bash -c "\
            set -x
            echo -e \"fastestmirror=1\nmax_parallel_downloads=8\" >> /etc/dnf/dnf.conf && \
            yum install -y yum-utils epel-release && \
            mkdir -p /packages/archives && \
            yumdownloader --installroot=/tmp/empty-directory --releasever=/ --resolve --destdir=/packages/archives -y ${packages[*]}"
    sudo docker cp "rhel-8-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function createrepo_rhel_8() {
    local outdir=
    outdir="$(realpath "$OUT_DIR")/rhel-8"

    docker rm -f "rhel-8-createrepo-$PACKAGE_NAME" 2>/dev/null || true
    docker run \
        --name "rhel-8-createrepo-$PACKAGE_NAME" \
        -v "$outdir/archives":/packages/archives \
        rockylinux:8.5 \
        /bin/bash -c "\
            set -x
            echo -e \"fastestmirror=1\nmax_parallel_downloads=8\" >> /etc/dnf/dnf.conf && \
            yum install -y yum-utils createrepo && \
            yum install -y modulemd-tools && \
            createrepo_c /packages/archives && \
            repo2module --module-name=kurl.local --module-stream=stable /packages/archives /tmp/modules.yaml && \
            modifyrepo_c --mdtype=modules /tmp/modules.yaml /packages/archives/repodata"
    sudo docker cp "rhel-8-createrepo-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function image_name_suffix() {
    echo "$PACKAGE_NAME" | tr '[:upper:]' '[:lower:]'
}

function build_image_rhel_9() {
    local packages=("$@")

    docker build -t "rhel-9-$(image_name_suffix)" -f bin/containertools/Dockerfile.rhel9 --build-arg PACKAGES="${packages[*]}" ./bin
}

function build_image_amazon_2023() {
    local packages=("$@")

    docker build -t "amazon-2023-$(image_name_suffix)" -f bin/containertools/Dockerfile.amazon2023 --build-arg PACKAGES="${packages[*]}" ./bin
}

function build_rhel_9() {
    local packages=("$@")
    local outdir="$OUT_DIR/rhel-9"

    mkdir -p "$outdir"

    docker rm -f "rhel-9-$PACKAGE_NAME" 2>/dev/null || true
    # Use the oldest OS minor version supported to ensure that updates required for outdated
    # packages are included.
    docker run \
        --name "rhel-9-$PACKAGE_NAME" \
        -v "$PWD/bin/containertools":/opt/containertools \
        "rhel-9-$(image_name_suffix)" \
        bash /opt/containertools/yumdownloader.sh "${packages[*]}"
    sudo docker cp "rhel-9-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function build_amazon_2023() {
    local packages=("$@")
    local outdir="$OUT_DIR/amazon-2023"

    mkdir -p "$outdir"

    docker rm -f "amazon-2023-$PACKAGE_NAME" 2>/dev/null || true
    docker run \
        --name "amazon-2023-$PACKAGE_NAME" \
        -v "$PWD/bin/containertools":/opt/containertools \
        "amazon-2023-$(image_name_suffix)" \
        bash /opt/containertools/yumdownloader.sh "${packages[*]}"
    sudo docker cp "amazon-2023-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function createrepo_rhel_9() {
    local outdir=
    outdir="$(realpath "$OUT_DIR")/rhel-9"

    docker rm -f "rhel-9-createrepo-$PACKAGE_NAME" 2>/dev/null || true
    docker run \
        --name "rhel-9-createrepo-$PACKAGE_NAME" \
        -v "$outdir/archives":/packages/archives \
        -v "$PWD/bin/containertools":/opt/containertools \
        "rhel-9-$(image_name_suffix)" \
        /opt/containertools/createrepo.sh
    sudo docker cp "rhel-9-createrepo-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function createrepo_amazon_2023() {
    local outdir=
    outdir="$(realpath "$OUT_DIR")/amazon-2023"

    docker rm -f "amazon-2023-createrepo-$PACKAGE_NAME" 2>/dev/null || true
    docker run \
        --name "amazon-2023-createrepo-$PACKAGE_NAME" \
        -v "$outdir/archives":/packages/archives \
        -v "$PWD/bin/containertools":/opt/containertools \
        "amazon-2023-$(image_name_suffix)" \
        /opt/containertools/createrepo.sh
    sudo docker cp "amazon-2023-createrepo-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function build_deps_amazon_2023() {
    local packages=("$@")

    local outdir=
    outdir="$(realpath "$OUT_DIR")/amazon-2023"

    mkdir -p "$outdir"

    # yum
    for pkg in "${pkgs_amazon2023[@]}"; do
        # remove yum9 packages
        packages=( "${packages[@]/*${pkg}*}" )
    done
    if [ "${#packages[@]}" -gt 0 ]; then
        printf '%s\n' "${packages[@]}" >> "$outdir/Deps"
    fi

    # yum9
    if [ -f "$outdir/archives/repodata/repomd.xml" ]; then
        docker rm -f "amazon-2023-subdeps-$PACKAGE_NAME" 2>/dev/null || true
        docker run \
            --name "amazon-2023-subdeps-$PACKAGE_NAME" \
            -v "$outdir/archives":/packages/archives \
            -v "$PWD/bin/containertools":/opt/containertools \
            "amazon-2023-$(image_name_suffix)" \
            /opt/containertools/builddeps.sh \
            >> "$outdir/Deps"
    fi

    # dockerout
    if [ -f "$outdir/repodata/repomd.xml" ]; then
        docker rm -f "amazon-2023-subdeps-$PACKAGE_NAME" 2>/dev/null || true
        docker run \
            --name "amazon-2023-subdeps-$PACKAGE_NAME" \
            -v "$outdir":/packages/archives \
            -v "$PWD/bin/containertools":/opt/containertools \
            "amazon-2023-$(image_name_suffix)" \
            /opt/containertools/builddeps.sh \
            >> "$outdir/Deps"
    fi

    if [ ! -f "$outdir/Deps" ]; then
        rm -rf "$outdir"
        return
    fi

    sort "$OUT_DIR/amazon-2023/Deps" | uniq | grep -v '^[[:space:]]*$' > "$OUT_DIR/amazon-2023/Deps.tmp" # remove duplicates and empty lines
    mv "$OUT_DIR/amazon-2023/Deps.tmp" "$OUT_DIR/amazon-2023/Deps"
}

function build_deps_rhel_9() {
    local packages=("$@")

    local outdir=
    outdir="$(realpath "$OUT_DIR")/rhel-9"

    mkdir -p "$outdir"

    # yum
    for pkg in "${pkgs_rhel9[@]}"; do
        # remove yum9 packages
        packages=( "${packages[@]/*${pkg}*}" )
    done
    if [ "${#packages[@]}" -gt 0 ]; then
        printf '%s\n' "${packages[@]}" >> "$outdir/Deps"
    fi

    # yum9
    if [ -f "$outdir/archives/repodata/repomd.xml" ]; then
        docker rm -f "rhel-9-subdeps-$PACKAGE_NAME" 2>/dev/null || true
        docker run \
            --name "rhel-9-subdeps-$PACKAGE_NAME" \
            -v "$outdir/archives":/packages/archives \
            -v "$PWD/bin/containertools":/opt/containertools \
            "rhel-9-$(image_name_suffix)" \
            /opt/containertools/builddeps.sh \
            >> "$outdir/Deps"
    fi

    # dockerout
    if [ -f "$outdir/repodata/repomd.xml" ]; then
        docker rm -f "rhel-9-subdeps-$PACKAGE_NAME" 2>/dev/null || true
        docker run \
            --name "rhel-9-subdeps-$PACKAGE_NAME" \
            -v "$outdir":/packages/archives \
            -v "$PWD/bin/containertools":/opt/containertools \
            "rhel-9-$(image_name_suffix)" \
            /opt/containertools/builddeps.sh \
            >> "$outdir/Deps"
    fi

    if [ ! -f "$outdir/Deps" ]; then
        rm -rf "$outdir"
        return
    fi

    sort "$OUT_DIR/rhel-9/Deps" | uniq | grep -v '^[[:space:]]*$' > "$OUT_DIR/rhel-9/Deps.tmp" # remove duplicates and empty lines
    mv "$OUT_DIR/rhel-9/Deps.tmp" "$OUT_DIR/rhel-9/Deps"
}

function build_ol_7() {
    local packages=("$@")
    local outdir="$OUT_DIR/ol-7"

    mkdir -p "$outdir"

    docker rm -f "ol-7-$PACKAGE_NAME" 2>/dev/null || true
    # Use the oldest OS minor version supported to ensure that updates required for outdated
    # packages are included.
    docker run \
        --name "ol-7-$PACKAGE_NAME" \
        centos:7.4.1708 \
        /bin/bash -c "\
            set -x && \
            yum-config-manager --disable main --disable base --disable extras --disable updates && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/ && \
            curl https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/RPM-GPG-KEY-CentOS-7 > vault.gpg.key && \
            rpm --import vault.gpg.key && \
            yum-config-manager --add-repo=http://public-yum.oracle.com/repo/OracleLinux/OL7/latest/x86_64/ && \
            mkdir -p /packages/archives && \
            yumdownloader --disablerepo=* --enablerepo=public-yum.oracle.com_repo_OracleLinux_OL7_latest_x86_64_ --installroot=/tmp/empty-directory --releasever=/ --resolve --destdir=/packages/archives -y ${packages[*]}"
    sudo docker cp "ol-7-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function createrepo_ol_7() {
    local outdir=
    outdir="$(realpath "$OUT_DIR")/ol-7"

    docker rm -f "ol-7-createrepo-$PACKAGE_NAME" 2>/dev/null || true
    docker run \
        --name "ol-7-createrepo-$PACKAGE_NAME" \
        -v "$outdir/archives":/packages/archives \
        centos:7.4.1708 \
        /bin/bash -c "\
            set -x
            yum-config-manager --disable main --disable base --disable extras --disable updates && \
            yum-config-manager --add-repo https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/ && \
            curl https://archive.kernel.org/centos-vault/7.9.2009/os/x86_64/RPM-GPG-KEY-CentOS-7 > vault.gpg.key && \
            rpm --import vault.gpg.key
            yum install -y createrepo && \
            createrepo /packages/archives"
    sudo docker cp "ol-7-createrepo-$PACKAGE_NAME":/packages/archives "$outdir"
    sudo chown -R $UID "$outdir"
}

function try_5_times() {
    local fn="$1"
    local args=("${@:2}")

    n=0
    while ! $fn "${args[@]}" ; do
        n="$(( n + 1 ))"
        if [ "$n" = "5" ]; then
            return 1
        fi
        sleep 2
    done
}

# SecureBuild's APK signing key, committed so that apk.cve0.io cannot swap it. Its sha256 matches the
# key in the /etc/apk/keys of the SecureBuild images (for example docker.io/kurlsh/kube-apiserver).
SECUREBUILD_APK_KEY="$(dirname "${BASH_SOURCE[0]}")/securebuild/cve0-signing.rsa.pub"

# save_apk_asset saves one file ($4) from the newest -rN revision of version $3 of a SecureBuild
# APK package ($2) as assets/$1. apk checks the index signature against the committed
# SECUREBUILD_APK_KEY and each package against the index, and fails if the version is missing.
# A $1 ending in .tar.gz gets the file at the root of a tar.gz, like the upstream release tarballs.
# Explicit returns: try_5_times calls it in a condition, which turns errexit off in here.
function save_apk_asset() {
    local filename="$1" package="$2" version="$3" path="$4"
    local container="apk-$PACKAGE_NAME-$filename"
    local file
    file="$(basename "$path")"
    local key
    key="$(cat "$SECUREBUILD_APK_KEY")" || return 1
    local tmp
    tmp="$(mktemp -d)" || return 1

    # Install the newest <version>-r<N> of the package into /root-fs in a container, with "=" so apk
    # takes exactly that version. "<package>~<version>" is not exact: "~" matches every version that
    # starts with <version>. The package, version and key are passed as $1, $2 and $3 of the inner
    # script, not pasted into it. The key file name must stay cve0-signing.rsa.pub: the index
    # signature names it. stdin is /dev/null because the Manifest loop reads stdin.
    local install_script='
        set -eo pipefail
        mkdir -p /keys /root-fs
        printf "%s\n" "$3" > /keys/cve0-signing.rsa.pub
        opts="--root /root-fs --no-cache --arch x86_64 --repositories-file /dev/null --repository https://apk.cve0.io --keys-dir /keys"
        apk add --quiet $opts --initdb --no-scripts
        # newest -rN of exactly version $2: "~" would also take 1.37.4.1 or 1.37.4_rc1 for 1.37.4
        rev="$(apk search $opts -x -a "$1" \
            | awk -v prefix="$1-$2-r" "index(\$0, prefix) == 1 && substr(\$0, length(prefix) + 1) ~ /^[0-9]+\$/ { print substr(\$0, length(prefix) + 1) }" \
            | sort -n | tail -n 1)"
        if [ -z "$rev" ]; then
            echo "no $1 $2-r<N> in https://apk.cve0.io" >&2
            exit 1
        fi
        apk add $opts --no-scripts "$1=$2-r$rev"'
    docker rm -f "$container" 2>/dev/null || true
    local failed=
    if ! docker run --name "$container" --platform linux/amd64 alpine:3.25 \
            /bin/sh -c "$install_script" sh "$package" "$version" "$key" < /dev/null; then
        failed=1
    # -L: copy the file, not a symlink to it
    elif ! docker cp -L "$container:/root-fs/$path" "$tmp/$file"; then
        failed=1
    fi
    docker rm -f "$container" >/dev/null 2>&1
    if [ -n "$failed" ]; then
        echo "failed to get $path from SecureBuild APK $package $version"
        rm -rf "$tmp"
        return 1
    fi

    local rc=0
    if [[ "$filename" == *.tar.gz ]]; then
        # owned by root: the hosts extract it as root into /usr/bin, which keeps the owner
        tar --owner=0 --group=0 --numeric-owner -C "$tmp" -czf "$OUT_DIR/assets/$filename" "$file" || rc=1
    else
        cp "$tmp/$file" "$OUT_DIR/assets/$filename" || rc=1
    fi
    rm -rf "$tmp"
    return "$rc"
}

pkgs_rhel7=()
pkgs_rhel8=()
pkgs_rhel9=()
pkgs_ol7=()
pkgs_amazon2023=()
deps_rhel9=()
deps_amazon2023=()

while read -r line || [ -n "$line" ]; do
    if [ -z "$line" ]; then
        continue
    fi
    # support for comments in manifest files
    if [ "$(echo "$line" | cut -c1-1)" = "#" ]; then
        continue
    fi
    kind=$(echo "$line" | awk '{ print $1 }')

    echo "LINE $line"

    case "$kind" in
        image)
            mkdir -p "$OUT_DIR/images"
            filename=$(echo "$line" | awk '{ print $2 }')
            image=$(echo "$line" | awk '{ print $3 }')
            # we support both remote images and tar archives
            if echo "$image" | grep -q '\.tar$' ; then
                gzip -c "$image" > "$OUT_DIR/images/$filename.tar.gz"
            else
                try_5_times docker pull "$image"
                docker save "$image" | gzip > "$OUT_DIR/images/$filename.tar.gz"
            fi
            ;;

        asset)
            mkdir -p "$OUT_DIR/assets"
            filename=$(echo "$line" | awk '{ print $2 }')
            asset=$(echo "$line" | awk '{ print $3 }')

            # we support both http and local assets
            if echo "$asset" | grep -q '^https://' ; then
                curl -fL -o "$OUT_DIR/assets/$filename" "$asset"
            else
                if [[ "$asset" != /* ]]; then
                    # asset is relative to the manifest file
                    manifest_dir="$(dirname "$MANIFEST_PATH")"
                    asset="$(realpath "$manifest_dir/$asset")"
                fi
                cp "$asset" "$OUT_DIR/assets/$filename"
            fi
            ;;

        apk)
            # apk <asset filename> <SecureBuild package> <version> <path in the package>
            mkdir -p "$OUT_DIR/assets"
            filename=$(echo "$line" | awk '{ print $2 }')
            package=$(echo "$line" | awk '{ print $3 }')
            version=$(echo "$line" | awk '{ print $4 }')
            path=$(echo "$line" | awk '{ print $5 }')
            if [ -z "$path" ]; then
                echo "invalid apk line, want 'apk <filename> <package> <version> <path>': $line"
                exit 1
            fi
            try_5_times save_apk_asset "$filename" "$package" "$version" "$path"
            ;;

        apt)
            mkdir -p "$OUT_DIR"/ubuntu-24.04 "$OUT_DIR"/ubuntu-22.04 "$OUT_DIR"/ubuntu-20.04 "$OUT_DIR"/ubuntu-18.04 "$OUT_DIR"/ubuntu-16.04
            package=$(echo "$line" | awk '{ print $2 }')
            echo "$package" >> "$OUT_DIR"/ubuntu-24.04/Deps

            docker rm -f ubuntu-2204-"$package" 2>/dev/null || true
            docker run \
                --name ubuntu-2204-"$package" \
                ubuntu:22.04 \
                /bin/bash -c "\
                    mkdir -p /packages/archives && \
                    apt update -y \
                    && apt install -d --no-install-recommends -y $package \
                    -oDebug::NoLocking=1 -o=dir::cache=/packages/"
            docker cp ubuntu-2204-"$package":/packages/archives "$OUT_DIR"/ubuntu-22.04
            sudo chown -R $UID "$OUT_DIR"/ubuntu-22.04

            docker rm -f ubuntu-2004-"$package" 2>/dev/null || true
            docker run \
                --name ubuntu-2004-"$package" \
                ubuntu:20.04 \
                /bin/bash -c "\
                    mkdir -p /packages/archives && \
                    apt update -y \
                    && apt install -d --no-install-recommends -y $package \
                    -oDebug::NoLocking=1 -o=dir::cache=/packages/"
            docker cp ubuntu-2004-"$package":/packages/archives "$OUT_DIR"/ubuntu-20.04
            sudo chown -R $UID "$OUT_DIR"/ubuntu-20.04

            docker rm -f ubuntu-1804-"$package" 2>/dev/null || true
            docker run \
                --name ubuntu-1804-"$package" \
                ubuntu:18.04 \
                /bin/bash -c "\
                    mkdir -p /packages/archives && \
                    apt update -y \
                    && apt install -d --no-install-recommends -y $package \
                    -oDebug::NoLocking=1 -o=dir::cache=/packages/"
            docker cp ubuntu-1804-"$package":/packages/archives "$OUT_DIR"/ubuntu-18.04
            sudo chown -R $UID "$OUT_DIR"/ubuntu-18.04

            docker rm -f ubuntu-1604-"$package" 2>/dev/null || true
            docker run \
                --name ubuntu-1604-"$package" \
                ubuntu:16.04 \
                /bin/bash -c "\
                    mkdir -p /packages/archives && \
                    apt update -y \
                    && apt install -d --no-install-recommends -y $package \
                    -oDebug::NoLocking=1 -o=dir::cache=/packages/"
            docker cp ubuntu-1604-"$package":/packages/archives "$OUT_DIR"/ubuntu-16.04
            sudo chown -R $UID "$OUT_DIR"/ubuntu-16.04
            ;;

        # BEGIN GENERATED os-matrix: save-manifest-apt-cases — edit os-matrix.yaml, run 'make generate-os-matrix'
        apt24)
            mkdir -p "$OUT_DIR"/ubuntu-24.04
            package=$(echo "$line" | awk '{ print $2 }')
            echo "$package" >> "$OUT_DIR"/ubuntu-24.04/Deps
            ;;

        apt26)
            mkdir -p "$OUT_DIR"/ubuntu-26.04
            package=$(echo "$line" | awk '{ print $2 }')
            echo "$package" >> "$OUT_DIR"/ubuntu-26.04/Deps
            ;;
        # END GENERATED os-matrix: save-manifest-apt-cases

        yum)
            package=$(echo "$line" | awk '{ print $2 }')
            pkgs_rhel7+=("$package")
            pkgs_rhel8+=("$package")
            deps_rhel9+=("$package")
            deps_amazon2023+=("$package")
            ;;

        yum8)
            package=$(echo "$line" | awk '{ print $2 }')
            pkgs_rhel8+=("$package")
            ;;

        yum9)
            package=$(echo "$line" | awk '{ print $2 }')
            pkgs_rhel9+=("$package")
            ;;

        yumol)
            package=$(echo "$line" | awk '{ print $2 }')
            pkgs_ol7+=("$package")
            ;;

        yum2023)
            package=$(echo "$line" | awk '{ print $2 }')
            pkgs_amazon2023+=("$package")
            ;;

        dockerout)
            dstdir=$(echo "$line" | awk '{ print $2 }')
            dockerfile=$(echo "$line" | awk '{ print $3 }')
            version=$(echo "$line" | awk '{ print $4 }')

            outdir="$OUT_DIR/$dstdir"
            name="dockerout-$PACKAGE_NAME-$dstdir"

            mkdir -p "$outdir"

            docker build --build-arg VERSION="$version" -t "$name" - < "$dockerfile"
            docker run --rm -v "$outdir":/out "$name"
            sudo chown -R $UID "$outdir"
            ;;

        *)
            echo "Unknown kind $kind in line: $line"
            exit 1
            ;;
    esac
done < "$MANIFEST_PATH"

build_image_amazon_2023 "${pkgs_amazon2023[@]}"
if [ "${#pkgs_amazon2023[@]}" -gt "0" ]; then
    build_amazon_2023 "${pkgs_amazon2023[@]}"
fi
if [ "$(find "$OUT_DIR"/amazon-2023/archives/*.rpm 2>/dev/null | wc -l)" -gt 0 ]; then
    createrepo_amazon_2023
fi
build_deps_amazon_2023 "${deps_amazon2023[@]}"

if [ "${#pkgs_rhel7[@]}" -gt "0" ]; then
    build_rhel_7 "${pkgs_rhel7[@]}"
fi
if [ "$(find "$OUT_DIR"/rhel-7/archives/*rpm 2>/dev/null | wc -l)" -gt 0 ]; then
    createrepo_rhel_7
fi

if [ "${#pkgs_rhel7[@]}" -gt "0" ]; then
    build_rhel_7_force "${pkgs_rhel7[@]}"
fi

if [ "${#pkgs_ol7[@]}" -gt "0" ]; then
    build_ol_7 "${pkgs_ol7[@]}"
fi
if [ "$(find "$OUT_DIR"/ol-7/archives/*rpm 2>/dev/null | wc -l)" -gt 0 ]; then
    createrepo_ol_7
fi

if [ "${#pkgs_rhel8[@]}" -gt "0" ]; then
    build_rhel_8 "${pkgs_rhel8[@]}"
fi
if [ "$(find "$OUT_DIR"/rhel-8/archives/*rpm 2>/dev/null | wc -l)" -gt 0 ]; then
    createrepo_rhel_8
fi

build_image_rhel_9 "${pkgs_rhel9[@]}"
if [ "${#pkgs_rhel9[@]}" -gt "0" ]; then
    build_rhel_9 "${pkgs_rhel9[@]}"
fi
if [ "$(find "$OUT_DIR"/rhel-9/archives/*.rpm 2>/dev/null | wc -l)" -gt 0 ]; then
    createrepo_rhel_9
fi
build_deps_rhel_9 "${deps_rhel9[@]}"
