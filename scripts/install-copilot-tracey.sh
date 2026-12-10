#!/usr/bin/env bash

set -u
set -o pipefail

usage() {
    printf 'Usage: %s <check|install>\n' "${0##*/}" >&2
}

if [ "$#" -ne 1 ] || { [ "$1" != "check" ] && [ "$1" != "install" ]; }; then
    usage
    exit 2
fi

mode=$1
script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd -P) || exit 1
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P) || exit 1
source_skill="$repo_root/crates/tracey/skill/SKILL.md"
source_reference="$repo_root/crates/tracey/skill/references/tracey-spec.md"

if [ -n "${TRACEY_COPILOT_SKILL_DIR:-}" ]; then
    skill_dir=$TRACEY_COPILOT_SKILL_DIR
else
    copilot_home=${COPILOT_HOME:-"$HOME/.copilot"}
    skill_dir="$copilot_home/skills/tracey"
fi

manifest="$skill_dir/.tracey-installer-manifest"
manifest_header=tracey-copilot-skill-v1
failed=0

report() {
    printf 'step %s %s: %s' "$1" "$2" "$3"
    if [ "$#" -ge 4 ]; then
        printf ' (%s)' "$4"
    fi
    printf '\n'
    if [ "$3" = error ]; then
        failed=1
    fi
}

sha256_file() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{ print $1 }'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{ print $1 }'
    else
        return 1
    fi
}

manifest_hash() {
    awk -v file="$2" '$2 == file { print $1 }' "$1"
}

valid_manifest() {
    [ -f "$manifest" ] && [ ! -L "$manifest" ] || return 1
    [ "$(sed -n '1p' "$manifest")" = "$manifest_header" ] || return 1
    [ "$(wc -l < "$manifest" | tr -d ' ')" = 3 ] || return 1
    grep -Eq '^[[:xdigit:]]{64}  SKILL\.md$' "$manifest" || return 1
    grep -Eq '^[[:xdigit:]]{64}  references/tracey-spec\.md$' "$manifest" || return 1
    [ "$(sed -n '2s/.*  //p' "$manifest")" = "SKILL.md" ] || return 1
    [ "$(sed -n '3s/.*  //p' "$manifest")" = "references/tracey-spec.md" ]
}

skill_state() {
    local local_skill_md local_reference
    local_skill_md="$skill_dir/SKILL.md"
    local_reference="$skill_dir/references/tracey-spec.md"

    if [ -L "$skill_dir" ] || [ -L "$skill_dir/references" ] ||
        [ -L "$local_skill_md" ] || [ -L "$local_reference" ]; then
        printf 'unmanaged'
        return
    fi

    if [ ! -e "$manifest" ]; then
        if [ -e "$local_skill_md" ] || [ -e "$local_reference" ]; then
            printf 'unmanaged'
        else
            printf 'missing'
        fi
        return
    fi

    if ! valid_manifest; then
        printf 'unmanaged'
        return
    fi

    local state=ok
    local rel_path bundle destination recorded destination_hash source_hash
    for rel_path in "SKILL.md" "references/tracey-spec.md"; do
        if [ "$rel_path" = "SKILL.md" ]; then
            bundle=$source_skill
            destination=$local_skill_md
        else
            bundle=$source_reference
            destination=$local_reference
        fi

        if [ ! -e "$destination" ]; then
            state=outdated
            continue
        fi

        recorded=$(manifest_hash "$manifest" "$rel_path")
        if [ -z "$recorded" ]; then
            printf 'modified'
            return
        fi
        destination_hash=$(sha256_file "$destination") || {
            printf 'error'
            return
        }
        if [ -z "$destination_hash" ] || [ "$destination_hash" != "$recorded" ]; then
            printf 'modified'
            return
        fi
        source_hash=$(sha256_file "$bundle") || {
            printf 'error'
            return
        }
        if [ "$source_hash" != "$recorded" ]; then
            state=outdated
        fi
    done
    printf '%s' "$state"
}

get_mcp_state() {
    local output
    if output=$(copilot mcp get tracey --json 2>&1); then
        printf 'present'
    elif printf '%s\n' "$output" | grep -Fq 'Server "tracey" not found.'; then
        printf 'missing'
    else
        printf 'error'
    fi
}

install_skill() {
    local parent temp skill_hash reference_hash
    parent=$(dirname "$skill_dir")
    mkdir -p "$parent" || return 1
    if [ -L "$skill_dir" ] || [ -L "$skill_dir/references" ]; then
        printf 'refusing to write through a symlink in the skill destination\n' >&2
        return 1
    fi
    if [ -e "$skill_dir" ] && [ ! -d "$skill_dir" ]; then
        printf 'skill destination is not a directory: %s\n' "$skill_dir" >&2
        return 1
    fi
    mkdir -p "$skill_dir/references" || return 1
    temp=$(mktemp -d "$parent/.tracey-skill-install.XXXXXX") || return 1
    trap 'rm -rf "$temp"' EXIT HUP INT TERM
    mkdir -p "$temp/references" || return 1
    cp "$source_skill" "$temp/SKILL.md" || return 1
    cp "$source_reference" "$temp/references/tracey-spec.md" || return 1
    skill_hash=$(sha256_file "$temp/SKILL.md") || return 1
    reference_hash=$(sha256_file "$temp/references/tracey-spec.md") || return 1
    {
        printf '%s\n' "$manifest_header"
        printf '%s  SKILL.md\n' "$skill_hash"
        printf '%s  references/tracey-spec.md\n' "$reference_hash"
    } > "$temp/manifest" || return 1

    mv -f "$temp/SKILL.md" "$skill_dir/SKILL.md" || return 1
    mv -f "$temp/references/tracey-spec.md" "$skill_dir/references/tracey-spec.md" || return 1
    mv -f "$temp/manifest" "$manifest" || return 1
    rm -rf "$temp"
    trap - EXIT HUP INT TERM
}

check_skill_discovery() {
    local output
    output=$(copilot skill list --json 2>&1) || return 1
    printf '%s\n' "$output" | grep -Eq '"name"[[:space:]]*:[[:space:]]*"tracey"'
}

check_mcp_discovery() {
    copilot mcp get tracey --json >/dev/null 2>&1
}

tracey_path=$(command -v tracey 2>/dev/null || true)
copilot_path=$(command -v copilot 2>/dev/null || true)
if [ -n "$tracey_path" ] && [ -n "$copilot_path" ]; then
    report 1 prerequisites ok "tracey and copilot found on PATH"
else
    [ -n "$tracey_path" ] || report 1 tracey error "command not found on PATH"
    [ -n "$copilot_path" ] || report 1 copilot error "command not found on PATH"
    report 2 skill skipped "prerequisites unavailable"
    report 3 mcp skipped "prerequisites unavailable"
    report 4 verification skipped "prerequisites unavailable"
    exit 1
fi

if [ ! -f "$source_skill" ] || [ ! -f "$source_reference" ]; then
    report 2 skill error "bundled skill source is missing"
    report 3 mcp skipped "skill source unavailable"
    report 4 verification skipped "skill source unavailable"
    exit 1
fi

current_skill_state=$(skill_state)
mcp_state=$(get_mcp_state)

if [ "$mode" = check ]; then
    if [ "$current_skill_state" = ok ]; then
        report 2 skill ok "$skill_dir"
    else
        report 2 skill error "$current_skill_state ($skill_dir)"
    fi
    if [ "$mcp_state" = present ]; then
        report 3 mcp ok "server named tracey is registered"
    elif [ "$mcp_state" = missing ]; then
        report 3 mcp error "server named tracey is not registered"
    else
        report 3 mcp error "could not query the tracey MCP server"
    fi
else
    if [ "$mcp_state" = error ]; then
        report 2 skill skipped "MCP state unavailable; no changes made"
    else
        case "$current_skill_state" in
            ok)
                report 2 skill skipped "already current ($skill_dir)"
                ;;
            missing|outdated)
                if install_skill; then
                    report 2 skill installed "$skill_dir"
                else
                    report 2 skill error "could not safely install to $skill_dir"
                fi
                ;;
            *)
                report 2 skill error "$current_skill_state; destination preserved ($skill_dir)"
                ;;
        esac
    fi

    if [ "$mcp_state" = present ]; then
        report 3 mcp skipped "existing registration preserved"
    elif [ "$mcp_state" = missing ] && [ "$failed" -eq 0 ]; then
        if copilot mcp add tracey -- tracey mcp >/dev/null 2>&1; then
            report 3 mcp installed "tracey mcp"
        else
            report 3 mcp error "copilot mcp add failed"
        fi
    elif [ "$mcp_state" = missing ]; then
        report 3 mcp skipped "not changed because an earlier step failed"
    else
        report 3 mcp error "could not query the tracey MCP server"
    fi
fi

if [ "$copilot_path" != "" ]; then
    if check_skill_discovery; then
        report 4 skill-discovery ok "Copilot lists skill tracey"
    else
        report 4 skill-discovery error "Copilot does not list skill tracey"
    fi
    if check_mcp_discovery; then
        report 4 mcp-discovery ok "Copilot can get MCP server tracey"
    else
        report 4 mcp-discovery error "Copilot cannot get MCP server tracey"
    fi
else
    report 4 verification skipped "copilot is unavailable"
fi

exit "$failed"
