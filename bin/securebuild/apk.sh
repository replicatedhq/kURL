# shellcheck shell=bash
# shellcheck disable=SC2034 # used by the scripts that source this file
# Sourced, not executed, by bin/save-manifest-assets.sh ("apk" Manifest lines) and
# packages/kubernetes/template/script.sh (the kubeadm image list), so that both take SecureBuild
# packages from the same repository, with the same key, in the same way.

# SecureBuild's APK repository.
SECUREBUILD_APK_REPO="https://apk.cve0.io"

# SecureBuild's APK signing key, committed so that apk.cve0.io cannot swap it. Its sha256 matches the
# key in the /etc/apk/keys of the SecureBuild images (for example docker.io/kurlsh/kube-apiserver).
# An absolute path, because script.sh changes directory.
SECUREBUILD_APK_KEY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/cve0-signing.rsa.pub"

# SECUREBUILD_APK_INSTALL is an sh script for an alpine container. It installs the newest
# <version>-r<N> of a package into /root-fs, or fails with "no <package> <version>-r<N> in <repo>".
# Run it as: /bin/sh -c "$SECUREBUILD_APK_INSTALL" sh <package> <version> <repo> <key contents>
# The arguments are passed as $1 to $4, not pasted into the script. It installs with "=" so apk
# takes exactly that version: "<package>~<version>" is not exact, "~" matches every version that
# starts with <version>. The key file name must stay cve0-signing.rsa.pub: the index signature
# names it. All apk output goes to stderr, so a caller can append commands whose stdout it reads.
# shellcheck disable=SC2016 # expanded by the inner sh
SECUREBUILD_APK_INSTALL='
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
    apk add $opts --no-scripts "$1=$2-r$rev" >&2
'
