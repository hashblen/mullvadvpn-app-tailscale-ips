#!/usr/bin/env bash

# Puts the Tailscale changes on top of a Mullvad release.
#
# Usage: tailscale/apply.sh <release tag, e.g. 2026.6> [<source ref, default HEAD>]
#
# Everything that <source ref> adds on top of the release it is based on is squashed into one commit
# on top of <release tag>. HEAD is left detached at the result.
#
# This is deliberately not a `git rebase <release tag>`: Mullvad's releases are cut from release
# branches, so that would also replay their commits for the previous release, and conflict.

set -eu

# Without these the build is pointless, so conflicts here must be resolved by a human. Conflicts in
# any other file (UI text, docs, tests) are resolved by keeping Mullvad's version of the file.
REQUIRED_FILES=(
    talpid-types/src/net/allowed_nets.rs
    desktop/packages/mullvad-vpn/src/renderer/lib/ip.ts
)

function fail {
    echo "::error::$*" >&2
    exit 1
}

function resolve_conflicts {
    local file required
    local conflicts=()
    mapfile -t conflicts < <(git diff --name-only --diff-filter=U)
    if [[ ${#conflicts[@]} -eq 0 ]]; then
        fail "Failed to apply the Tailscale changes"
    fi

    for file in "${conflicts[@]}"; do
        for required in "${REQUIRED_FILES[@]}"; do
            if [[ "$file" == "$required" ]]; then
                git cherry-pick --abort
                fail "Conflict in $file, the Tailscale changes must be updated by hand"
            fi
        done
    done

    for file in "${conflicts[@]}"; do
        echo "::warning::Conflict in $file, keeping Mullvad's version"
        if git cat-file -e "HEAD:$file" 2> /dev/null; then
            git checkout HEAD -- "$file"
        else
            git rm -q -f -- "$file"
        fi
    done
    git -c core.editor=true cherry-pick --continue
}

# From 2026.7, the daemon removes ALLOWED_LAN_NETS from what may be sent in the tunnel. The Tailscale
# range includes the DNS servers used for content blocking, so those have to be exempted.
function keep_content_blocking_dns {
    local file=mullvad-daemon/src/tunnel.rs
    if ! grep -q "ALLOWED_IN_TUNNEL_LAN_NETS" "$file" || grep -q "100, 64, 0, 0" "$file"; then
        return
    fi
    git apply --index tailscale/in-tunnel-dns.patch \
        || fail "tailscale/in-tunnel-dns.patch does not apply, it must be updated by hand"
    git commit -q --amend --no-edit
}

function main {
    local version=$1
    local source_ref=${2:-HEAD}
    local base squashed

    if [[ -n "$(git status --porcelain --untracked-files=no --ignore-submodules)" ]]; then
        fail "Dirty working directory"
    fi

    base=$(git describe --tags --abbrev=0 --match '20[0-9][0-9].*' "$source_ref")
    echo "Moving these commits from $base to $version:"
    git log --oneline "$base..$source_ref"

    squashed=$(git commit-tree "$source_ref^{tree}" -p "$base^{commit}" \
        -m "Add Tailscale support to $version")

    git checkout -q --detach "$version^{commit}"
    # Ignore changes in indentation, they are common in the UI code
    git cherry-pick -X ignore-space-change "$squashed" || resolve_conflicts
    keep_content_blocking_dns

    grep -q "100, 64, 0, 0" talpid-types/src/net/allowed_nets.rs \
        || fail "The Tailscale range is missing from allowed_nets.rs"
    git --no-pager show --stat --format="Result: %h %s" HEAD
}

# Bash must have read the entire script at this point, since `main` replaces the file.
main "$@"; exit
