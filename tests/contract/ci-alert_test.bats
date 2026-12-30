#!/usr/bin/env bats
# Contract: ci-alert.yml watches the image build and both release workflows.
# `workflow_run` matches workflows by display name, so renaming one without
# updating ci-alert.yml silently stops its alerts.
#
# Run with: bats tests/contract/ci-alert_test.bats

WORKFLOWS="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)/.github/workflows"
ALERT="${WORKFLOWS}/ci-alert.yml"

workflow_name() {
    sed -n 's/^name:[[:space:]]*//p' "${WORKFLOWS}/$1" | tr -d "\"'"
}

@test "ci alert: watches the build and release workflows by their current names" {
    watched="$(sed -n 's/^    workflows:[[:space:]]*//p' "${ALERT}")"
    for file in build-image.yml execute-release.yml promote-main-to-stable.yml; do
        name="$(workflow_name "${file}")"
        if [[ -z "${name}" || "${watched}" != *"\"${name}\""* ]]; then
            printf 'FAIL: ci-alert.yml does not watch %s ("%s")\n' "${file}" "${name}" >&2
            return 1
        fi
    done
}

@test "ci alert: the release job accepts both release workflows" {
    for file in execute-release.yml promote-main-to-stable.yml; do
        name="$(workflow_name "${file}")"
        if ! grep -F "github.event.workflow_run.name == '${name}'" "${ALERT}" >/dev/null; then
            printf 'FAIL: release-alert does not accept %s ("%s")\n' "${file}" "${name}" >&2
            return 1
        fi
    done
}

@test "ci alert: the release job only accepts trusted triggers, never pull requests" {
    job="$(sed -n '/^  release-alert:/,/^    runs-on:/p' "${ALERT}")"
    for event in push schedule workflow_dispatch workflow_run; do
        if ! grep -F "github.event.workflow_run.event == '${event}'" <<<"${job}" >/dev/null; then
            printf 'FAIL: release-alert does not allow event %s\n' "${event}" >&2
            return 1
        fi
    done
    if grep -E "pull_request" <<<"${job}" | grep -v '^ *#' >/dev/null; then
        printf 'FAIL: release-alert must not accept pull_request runs\n' >&2
        return 1
    fi
}
