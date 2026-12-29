#!/bin/bash

set -euo pipefail

# A binary already on PATH belongs to someone else -- the base image, another
# feature, or the user's dotfiles. Reinstalling over it either hard-fails (dpkg
# file conflict, npm EEXIST) or silently clobbers their copy, so leave it alone
# and skip only the install; the config below always runs.
#
# Checked as root AND as $_REMOTE_USER: `npm i -g` under nvm and native
# installers writing ~/.local/bin land on the remote user's PATH only.
find_bin() {
    p="$(command -v "$1" 2>/dev/null \
        || su "${_REMOTE_USER:-root}" -s /bin/sh -c "command -v \"$1\"" 2>/dev/null \
        || true)"
    [ -x "$p" ] && printf '%s\n' "$p"
}

case "$(dpkg --print-architecture)" in
    amd64)
        cli_arch="x86_64"
        ssm_arch="ubuntu_64bit"
        ;;
    arm64)
        cli_arch="aarch64"
        ssm_arch="ubuntu_arm64"
        ;;
    *)
        echo "Unsupported architecture: $(dpkg --print-architecture)" >&2
        exit 1
        ;;
esac

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

if bin="$(find_bin aws)"; then
    echo "aws: already installed at ${bin}; skipping install"
else
    # https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
    if ! command -v unzip >/dev/null || ! command -v curl >/dev/null; then
        apt-get update
        apt-get install -y curl unzip
    fi
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${cli_arch}.zip" -o "${tmpdir}/awscliv2.zip"
    unzip -q "${tmpdir}/awscliv2.zip" -d "${tmpdir}"
    "${tmpdir}/aws/install" --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli
fi

if bin="$(find_bin session-manager-plugin)"; then
    echo "aws: session-manager-plugin already installed at ${bin}; skipping install"
else
    # https://docs.aws.amazon.com/systems-manager/latest/userguide/install-plugin-debian-and-ubuntu.html
    curl -fsSL "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/${ssm_arch}/session-manager-plugin.deb" \
        -o "${tmpdir}/session-manager-plugin.deb"
    dpkg -i "${tmpdir}/session-manager-plugin.deb"
fi

install -m 0755 "$(dirname "$0")/awsjail" /usr/local/bin/awsjail

# A fresh named volume copies the ownership and contents of its image mount
# point, so this hands the volumes to the remote user without a runtime chown.
REMOTE_USER="${_REMOTE_USER:-root}"
REMOTE_GROUP="$(id -gn "$REMOTE_USER")"
REMOTE_HOME="${_REMOTE_USER_HOME:-$(getent passwd "$REMOTE_USER" | cut -d: -f6)}"

# Point $2 under the remote user's home at volume $1, so tools and dotfiles
# installers that hard-code the home path land in the volume.
link_home() {
    dst="$REMOTE_HOME/$2"
    [ "$(readlink "$dst" 2>/dev/null)" = "$1" ] && return 0
    if [ -e "$dst" ] || [ -L "$dst" ]; then
        echo "aws: $dst already exists; not linking it to $1"
        return 0
    fi
    su "$REMOTE_USER" -s /bin/sh -c 'mkdir -p "$(dirname "$1")"' _ "$dst"
    ln -s "$1" "$dst"
    chown -h "$REMOTE_USER:$REMOTE_GROUP" "$dst"
}

install -d -m 0700 -o "$REMOTE_USER" -g "$REMOTE_GROUP" /mnt/aws-config

# Only ~/.aws, not AWS_CONFIG_FILE / AWS_SHARED_CREDENTIALS_FILE: the SSO and
# CLI caches are always under ~/.aws, and the env vars would override an
# ~/.aws the image already has.
link_home /mnt/aws-config .aws
