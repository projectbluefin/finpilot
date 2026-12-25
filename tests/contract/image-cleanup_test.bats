#!/usr/bin/env bats
# Contract: the weekly cleanup never deletes an image that a channel tag points
# at. The cleanup action selects by age, so without an exclusion a :stable that
# has not been promoted for 90 days is deleted while systems still follow it.
#
# Run with: bats tests/contract/image-cleanup_test.bats

REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
CLEAN_WORKFLOW="${REPO_ROOT}/.github/workflows/clean.yml"

# The excluded tags, one per line.
excluded_tags() {
    sed -n 's/^[[:space:]]*exclude-tags:[[:space:]]*//p' "${CLEAN_WORKFLOW}" |
        tr ',' '\n' | tr -d '[:blank:]'
}

@test "image cleanup: keeps the image behind every channel tag" {
    for tag in stable stable-testing testing; do
        if ! excluded_tags | grep -Fx -- "${tag}" >/dev/null; then
            printf 'FAIL: clean.yml exclude-tags does not protect :%s\n' "${tag}" >&2
            return 1
        fi
    done
}
