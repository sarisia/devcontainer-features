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

if bin="$(find_bin gh)"; then
    echo "gh: already installed at ${bin}; skipping install"
else
    # .deb from GitHub releases: the cli.github.com apt repository only serves
    # the latest release, so it can't install a pinned version.
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl

    GH_VERSION="${VERSION:-latest}"
    if [ "$GH_VERSION" = latest ]; then
        GH_VERSION="$(basename "$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
            https://github.com/cli/cli/releases/latest)")"
    fi
    GH_VERSION="${GH_VERSION#v}"

    deb="$(mktemp -d)/gh_${GH_VERSION}_linux_$(dpkg --print-architecture).deb"
    curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/$(basename "$deb")" -o "$deb"
    apt-get install -y "$deb"
fi

# Install gh extensions
# - not passed: JSON default provides "github/gh-stack"
# - empty string: install nothing (dash form keeps empty as empty)
EXTENSIONS="${EXTENSIONS-github/gh-stack}"
IFS=',' read -ra _exts <<< "${EXTENSIONS}"
for ext in "${_exts[@]}"; do
    ext="$(echo "${ext}" | xargs)"   # trim surrounding whitespace
    [ -z "${ext}" ] && continue
    su ${_REMOTE_USER} -c "gh extension install '${ext}'"
done

SHARE=/usr/local/share/gh-feature
install -d -m 0755 "$SHARE"

# gh runs only installed extensions, never gh-* on PATH, and installs a local
# extension only from ".", linking that dir by its basename.
install -d -m 0755 "$SHARE/gh-auth-pat"
install -m 0755 "$(dirname "$0")/gh-auth-pat" "$SHARE/gh-auth-pat/gh-auth-pat"
su "${_REMOTE_USER:-root}" -s /bin/sh -c 'cd "$1" && gh extension install .' _ "$SHARE/gh-auth-pat"

# Install the official gh agent skill from cli/cli, pinned to the gh version we
# just installed so the guidance matches the binary. Falls back to the default
# branch for versions whose tag predates skills/.
# Uses the source tarball since `gh skill install` requires login as of 2.108.0:
# https://github.com/cli/cli/issues/15374
SKILLS="$SHARE/skills"
install -d -m 0755 "$SKILLS"
if ! command -v curl >/dev/null; then
    apt-get update
    apt-get install -y curl ca-certificates
fi
fetch_skill() {
    curl -fsSL "https://github.com/cli/cli/archive/$1.tar.gz" \
        | tar -xz -C "$SKILLS" --no-same-owner --strip-components=2 \
            --wildcards --no-wildcards-match-slash '*/skills/gh'
}
GH_VERSION="$(gh --version | awk 'NR==1 {print $3}')"
fetch_skill "refs/tags/v${GH_VERSION}" || fetch_skill HEAD

# Expose the single copy to each agent's system-wide skills dir. Both are
# outside the volumes the claude/codex features own, so nothing here can
# shadow the user's own skills.
install -d -m 0755 /etc/claude-code/.claude/skills   # Claude Code, managed scope
ln -sfn "$SKILLS/gh" /etc/claude-code/.claude/skills/gh

install -d -m 0755 /etc/codex/skills                 # Codex, admin scope
ln -sfn "$SKILLS/gh" /etc/codex/skills/gh

# `gh extension install` above can write config.yml at build time, into
# ~/.config/gh or GH_CONFIG_DIR. Discard it: a fresh named
# volume copies its image mount point, so it would seed every new gh-config
# volume. Recreated empty and owned by the remote user, which the volume
# inherits without a runtime chown.
REMOTE_USER="${_REMOTE_USER:-root}"
REMOTE_GROUP="$(id -gn "$REMOTE_USER")"
REMOTE_HOME="${_REMOTE_USER_HOME:-$(getent passwd "$REMOTE_USER" | cut -d: -f6)}"
rm -rf /mnt/gh-config "$REMOTE_HOME/.config/gh"
install -d -m 0700 -o "$REMOTE_USER" -g "$REMOTE_GROUP" /mnt/gh-config

# GH_CONFIG_DIR points at the volume; link ~/.config/gh too for tools that
# hard-code it.
su "$REMOTE_USER" -s /bin/sh -c 'mkdir -p "$1"' _ "$REMOTE_HOME/.config"
ln -s /mnt/gh-config "$REMOTE_HOME/.config/gh"
chown -h "$REMOTE_USER:$REMOTE_GROUP" "$REMOTE_HOME/.config/gh"
