#!/usr/bin/env bash

set -euo pipefail

repo_root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd -P)
installer="$repo_root/scripts/install-copilot-tracey.sh"
temp_root=$(mktemp -d)
trap 'rm -rf "$temp_root"' EXIT

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_contains() {
    case "$1" in
        *"$2"*) ;;
        *) fail "expected output to contain: $2" ;;
    esac
}

setup_case() {
    case_dir="$temp_root/$1"
    stub_bin="$case_dir/bin"
    mkdir -p "$stub_bin" "$case_dir/home" "$case_dir/copilot-home"
    cat > "$stub_bin/tracey" <<'STUB'
#!/bin/sh
exit 0
STUB
    cat > "$stub_bin/copilot" <<'STUB'
#!/bin/sh
case "$1 $2" in
    "mcp get")
        if [ -f "$TRACEY_STUB_MCP" ]; then
            cat "$TRACEY_STUB_MCP"
            exit 0
        fi
        printf 'Error: Server "tracey" not found.\n' >&2
        exit 1
        ;;
    "mcp add")
        [ "$3" = tracey ] && [ "$4" = -- ] && [ "$5" = tracey ] && [ "$6" = mcp ] || exit 2
        printf '{"name":"tracey","command":"tracey","args":["mcp"]}\n' > "$TRACEY_STUB_MCP"
        ;;
    "skill list")
        if [ -f "$TRACEY_COPILOT_SKILL_DIR/SKILL.md" ]; then
            printf '[{"name":"tracey","path":"%s","enabled":true}]\n' "$TRACEY_COPILOT_SKILL_DIR"
        else
            printf '[]\n'
        fi
        ;;
    *)
        printf 'unexpected copilot command: %s %s\n' "$1" "$2" >&2
        exit 2
        ;;
esac
STUB
    chmod +x "$stub_bin/tracey" "$stub_bin/copilot"
    export TRACEY_TEST_BIN="$stub_bin"
    export TRACEY_TEST_HOME="$case_dir/home"
    export TRACEY_TEST_COPILOT_HOME="$case_dir/copilot-home"
    export TRACEY_TEST_MCP="$case_dir/mcp.json"
    export TRACEY_TEST_SKILL="$case_dir/copilot-home/skills/tracey"
}

run_installer() {
    PATH="$TRACEY_TEST_BIN:/usr/bin:/bin" \
        HOME="$TRACEY_TEST_HOME" \
        COPILOT_HOME="$TRACEY_TEST_COPILOT_HOME" \
        TRACEY_STUB_MCP="$TRACEY_TEST_MCP" \
        TRACEY_COPILOT_SKILL_DIR="${TRACEY_COPILOT_SKILL_DIR:-$TRACEY_TEST_SKILL}" \
        "$installer" "$1"
}

expect_failure() {
    local mode=$1 output
    if output=$(run_installer "$mode" 2>&1); then
        fail "expected $mode to fail"
    fi
    printf '%s' "$output"
}

setup_case check-is-read-only
output=$(expect_failure check)
assert_contains "$output" 'step 1 prerequisites: ok'
assert_contains "$output" 'step 2 skill: error (missing'
assert_contains "$output" 'step 3 mcp: error (server named tracey is not registered)'
[ ! -e "$TRACEY_TEST_SKILL" ] || fail "check mode created a skill directory"
[ ! -e "$TRACEY_TEST_MCP" ] || fail "check mode registered an MCP server"

setup_case install-and-rerun
output=$(run_installer install)
assert_contains "$output" 'step 2 skill: installed'
assert_contains "$output" 'step 3 mcp: installed'
cmp "$repo_root/crates/tracey/skill/SKILL.md" "$TRACEY_TEST_SKILL/SKILL.md" ||
    fail "installed SKILL.md does not match the bundled source"
cmp "$repo_root/crates/tracey/skill/references/tracey-spec.md" \
    "$TRACEY_TEST_SKILL/references/tracey-spec.md" ||
    fail "installed reference does not match the bundled source"
output=$(run_installer install)
assert_contains "$output" 'step 2 skill: skipped (already current'
assert_contains "$output" 'step 3 mcp: skipped (existing registration preserved)'
output=$(run_installer check)
assert_contains "$output" 'step 2 skill: ok'
assert_contains "$output" 'step 3 mcp: ok'

setup_case existing-mcp-is-preserved
printf '{"name":"tracey","command":"custom-mcp","args":[]}\n' > "$TRACEY_TEST_MCP"
cp "$TRACEY_TEST_MCP" "$case_dir/mcp-before.json"
output=$(run_installer install)
assert_contains "$output" 'step 3 mcp: skipped (existing registration preserved)'
cmp "$case_dir/mcp-before.json" "$TRACEY_TEST_MCP" ||
    fail "an existing MCP registration was changed"

setup_case outdated-managed-copy
mkdir -p "$TRACEY_TEST_SKILL/references"
printf 'older skill\n' > "$TRACEY_TEST_SKILL/SKILL.md"
printf 'older reference\n' > "$TRACEY_TEST_SKILL/references/tracey-spec.md"
skill_hash=$(shasum -a 256 "$TRACEY_TEST_SKILL/SKILL.md" | awk '{ print $1 }')
reference_hash=$(shasum -a 256 "$TRACEY_TEST_SKILL/references/tracey-spec.md" | awk '{ print $1 }')
{
    printf 'tracey-copilot-skill-v1\n'
    printf '%s  SKILL.md\n' "$skill_hash"
    printf '%s  references/tracey-spec.md\n' "$reference_hash"
} > "$TRACEY_TEST_SKILL/.tracey-installer-manifest"
output=$(run_installer install)
assert_contains "$output" 'step 2 skill: installed'
cmp "$repo_root/crates/tracey/skill/SKILL.md" "$TRACEY_TEST_SKILL/SKILL.md" ||
    fail "outdated managed skill was not refreshed"

setup_case modified-copy-is-preserved
mkdir -p "$TRACEY_TEST_SKILL"
cp "$repo_root/crates/tracey/skill/SKILL.md" "$TRACEY_TEST_SKILL/SKILL.md"
cp "$repo_root/crates/tracey/skill/references/tracey-spec.md" "$TRACEY_TEST_SKILL/tracey-spec.tmp"
output=$(expect_failure install)
assert_contains "$output" 'step 2 skill: error (unmanaged; destination preserved'
cmp "$repo_root/crates/tracey/skill/SKILL.md" "$TRACEY_TEST_SKILL/SKILL.md" ||
    fail "unmanaged skill file was modified"
[ ! -e "$TRACEY_TEST_MCP" ] || fail "MCP was registered after a skill conflict"

setup_case user-modified-copy-is-preserved
output=$(run_installer install)
printf 'user edit\n' >> "$TRACEY_TEST_SKILL/SKILL.md"
output=$(expect_failure install)
assert_contains "$output" 'step 2 skill: error (modified; destination preserved'
grep -Fq 'user edit' "$TRACEY_TEST_SKILL/SKILL.md" || fail "user edit was overwritten"

setup_case configured-skill-directory
export TRACEY_COPILOT_SKILL_DIR="$case_dir/custom/location/tracey"
output=$(run_installer install)
assert_contains "$output" "step 2 skill: installed ($TRACEY_COPILOT_SKILL_DIR)"
[ -f "$TRACEY_COPILOT_SKILL_DIR/SKILL.md" ] || fail "override directory was not used"
unset TRACEY_COPILOT_SKILL_DIR

setup_case missing-tracey-command
rm "$TRACEY_TEST_BIN/tracey"
output=$(expect_failure install)
assert_contains "$output" 'step 1 tracey: error (command not found on PATH)'
[ ! -e "$TRACEY_TEST_SKILL" ] || fail "installer changed files without tracey on PATH"
[ ! -e "$TRACEY_TEST_MCP" ] || fail "installer registered MCP without tracey on PATH"

printf 'All Copilot Tracey installer tests passed.\n'
