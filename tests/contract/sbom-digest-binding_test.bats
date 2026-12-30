#!/usr/bin/env bats
# Regression test for finpilot #681: the release SBOM must be bound to the
# exact promoted image digest, not selected as "the newest successful build".
#
# The release workflow (release-from-build.yml) iterates the successful runs of
# build-image.yml newest-first and downloads each run's `sbom-finpilot`
# artifact, keeping the first whose recorded image digest matches the promoted
# digest. The failure this fixes: image A is promoted and released; a later
# image B builds successfully (so it sorts first); if the run selected "newest"
# it would attach B's package inventory to A's release. The loop must instead
# keep A, and must fail before publication if no run's artifact carries A's
# digest.
#
# The selection `run:` block is extracted from the workflow (to a temp file, so
# the tests execute the script the workflow executes instead of a copy that can
# drift) and run for real, with a stub `gh` on PATH that simulates two
# successful build runs. Nothing here touches the network.
#
# Run with: bats tests/contract/sbom-digest-binding_test.bats

REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/release-from-build.yml"
SCRIPT="${BATS_TEST_TMPDIR}/selection.sh"

# Lift a named step's `run: |` block out of the workflow and dedent it.
# $2 overrides the workflow path, so a test can run the step against a
# deliberately mutated copy.
extract_run_block() {
	local workflow="${2:-${WORKFLOW}}"
	awk -v step="$1" '
		!grab && index($0, "- name: " step) { looking = 1 }
		looking && !grab && /run: *\|/ { grab = 1; match($0, /^[ ]*/); base = RLENGTH; next }
		grab {
			if ($0 ~ /^[ ]*$/) { print ""; next }
			match($0, /^[ ]*/); cur = RLENGTH
			if (cur <= base) { exit }
			if (dedent == 0) { dedent = cur }
			print substr($0, dedent + 1)
		}
	' "${workflow}"
}

# Build a stub `gh` for a scenario. $1 = output dir, $2 = A digest, $3 = B
# digest, $4 = "ok" or "a-missing". It lists three successful runs — two newer
# builds (300 and 200, whose artifacts carry B's digest) and the promoted A
# (100) — and, on download, writes the run's own digest into <dir>/image-digest
# (or fails to download when artifacts are missing). It honours every spelling
# of `gh run list`'s limit flag (`--limit N`, `--limit=N`, `-L N`, `-LN`) the
# way `gh` does, returning only the newest `limit` runs. A workflow that
# narrows the list below three runs therefore loses A, and a test that insists
# on the promoted run fails. The digests and behavior are injected via
# environment so the stub body stays a static, single-quoted heredoc with no
# shell escaping to get wrong.
make_gh_stub() {
	local dir="$1" a_digest="$2" b_digest="$3" behavior="$4"
	cat >"${dir}/gh" <<'EOF'
#!/bin/bash
if [[ "${1}" == "run" && "${2}" == "list" ]]; then
  limit=100
  prev=""
  for arg in "$@"; do
    case "${arg}" in
      --limit=*) limit="${arg#--limit=}" ;;
      -L[0-9]*) limit="${arg#-L}" ;;
    esac
    if [[ "${prev}" == "--limit" || "${prev}" == "-L" ]]; then
      limit="${arg}"
    fi
    prev="${arg}"
  done
  if ! [[ "${limit}" =~ ^[0-9]+$ ]]; then
    echo "stub gh: unreadable limit '${limit}'" >&2
    exit 2
  fi
  runs=(400 300 200 100)
  printf '['
  for ((i = 0; i < ${#runs[@]} && i < limit; i++)); do
    ((i > 0)) && printf ','
    # headSha is the run id padded to 40 characters, so each run is distinct.
    event="push"
    # Run 400 is a pull request run (e.g. from a fork) that carries the
    # promoted digest; the release lookup must never select it.
    [[ "${runs[i]}" == "400" ]] && event="pull_request"
    printf '{"databaseId":%s,"headSha":"%040d","event":"%s"}' "${runs[i]}" "${runs[i]}" "${event}"
  done
  printf ']'
  exit 0
fi
if [[ "${1}" == "run" && "${2}" == "download" ]]; then
  run_id="${3}"
  dir="${!#}"
  mkdir -p "${dir}"
  if [[ "${STUB_BEHAVIOR}" == "a-missing" ]]; then
    echo "artifact \"sbom-finpilot\" for run ${run_id} not found" >&2
    exit 2
  fi
  if [[ "${run_id}" == "100" || "${run_id}" == "400" ]]; then
    printf '%s\n' "${STUB_A_DIGEST}" > "${dir}/image-digest"
  else
    printf '%s\n' "${STUB_B_DIGEST}" > "${dir}/image-digest"
  fi
  exit 0
fi
echo "unexpected gh call: $*" >&2
exit 2
EOF
	chmod +x "${dir}/gh"
}

# Build a stub `skopeo` that reports the promoted digest for any
# `skopeo inspect` call, driven by STUB_PROMOTED_DIGEST. The selection script
# resolves the promoted digest this way (skopeo inspect docker://IMAGE:STREAM).
make_skopeo_stub() {
	local dir="$1"
	cat >"${dir}/skopeo" <<'EOF'
#!/bin/bash
printf '%s\n' "${STUB_PROMOTED_DIGEST}"
EOF
	chmod +x "${dir}/skopeo"
}

A_DIGEST="sha256:$(printf 'a%.0s' {1..64})"
B_DIGEST="sha256:$(printf 'b%.0s' {1..64})"

setup() {
	[ -f "${WORKFLOW}" ]
	extract_run_block "Find build artifact for the promoted digest" >"${SCRIPT}"
	[ -s "${SCRIPT}" ]
	grep -q 'EXPECTED_DIGEST' "${SCRIPT}"
}

@test "the workflow selects the SBOM by promoted digest, not newest run" {
	grep -q 'image-digest' "${WORKFLOW}"
	grep -q 'EXPECTED_DIGEST' "${WORKFLOW}"
	# The run list must not be narrowed to the newest build alone: the promoted
	# digest can belong to an older run. The `gh run list` call spans several
	# lines, so match `--limit 1` alone (and not `--limit 100`). A bare `! grep`
	# cannot fail this test — bash exempts a negated command from `set -e`
	# unless it is the test's last command — so assert the exit status instead.
	run grep -Eq -- '--limit[[:space:]=]+1([^0-9]|$)' "${WORKFLOW}"
	[ "$status" -eq 1 ]
	# The promoted digest is resolved in-workflow via skopeo on :stable, so the
	# release does not depend on an output the execute job never forwards.
	grep -q 'skopeo inspect' "${WORKFLOW}"
	run grep -q 'promoted_digests' "${WORKFLOW}"
	[ "$status" -eq 1 ]
	run grep -q 'build_digest' "${WORKFLOW}"
	[ "$status" -eq 1 ]
	! grep -q 'needs.execute.outputs' "${WORKFLOW}"
}

@test "with newer builds after A, the loop still selects the promoted run" {
	local bin; bin="$(mktemp -d)"
	make_gh_stub "${bin}" "${A_DIGEST}" "${B_DIGEST}" "ok"
	make_skopeo_stub "${bin}"

	local gh_output; gh_output="$(mktemp)"
	local run_id
	# skopeo reports the promoted digest (A); gh lists the two newer builds
	# first, then A, so a list narrowed below three runs loses A.
	run_id="$(env STUB_PROMOTED_DIGEST="${A_DIGEST}" STUB_A_DIGEST="${A_DIGEST}" STUB_B_DIGEST="${B_DIGEST}" STUB_BEHAVIOR="ok" PATH="${bin}:${PATH}" GH_TOKEN=test GITHUB_OUTPUT="${gh_output}" BUILD_WORKFLOW=build-image.yml BUILD_BRANCH=main REPOSITORY=projectbluefin/finpilot IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable SBOM_ARTIFACT=sbom-finpilot bash "${SCRIPT}" 2>/dev/null)"
	run_id="$(sed -n 's/^run_id=//p' "${gh_output}")"

	[ "${run_id}" = "100" ]
	[ "$(sed -n 's/^digest=//p' "${gh_output}")" = "${A_DIGEST}" ]
	# The commit of the matched run, not of a newer one (finpilot #1034).
	[ "$(sed -n 's/^head_sha=//p' "${gh_output}")" = "$(printf '%040d' 100)" ]
}

@test "the release tag targets the commit of the build that was matched" {
	grep -Fq 'target-sha: ${{ steps.build_run.outputs.head_sha }}' "${WORKFLOW}"
}

@test "the release fails before publication when no run carries the promoted digest" {
	local bin; bin="$(mktemp -d)"
	make_gh_stub "${bin}" "${A_DIGEST}" "${B_DIGEST}" "a-missing"
	make_skopeo_stub "${bin}"

	local gh_output; gh_output="$(mktemp)"
	local out; local status=0
	# skopeo reports the promoted digest (A), but no run's artifact can be
	# downloaded, so the loop must fail loudly before publication.
	if out="$(env STUB_PROMOTED_DIGEST="${A_DIGEST}" STUB_A_DIGEST="${A_DIGEST}" STUB_B_DIGEST="${B_DIGEST}" STUB_BEHAVIOR="a-missing" PATH="${bin}:${PATH}" GH_TOKEN=test GITHUB_OUTPUT="${gh_output}" BUILD_WORKFLOW=build-image.yml BUILD_BRANCH=main REPOSITORY=projectbluefin/finpilot IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable SBOM_ARTIFACT=sbom-finpilot bash "${SCRIPT}" 2>&1)"; then
		status=0
	else
		status=$?
	fi

	[ "${status}" -eq 1 ]
	[[ "${out}" == *"No retained SBOM matches promoted digest"* ]]
}

@test "release digest remains bound to the selected SBOM when the tag moves" {
	local bin; bin="$(mktemp -d)"
	make_gh_stub "${bin}" "${A_DIGEST}" "${B_DIGEST}" "ok"
	make_skopeo_stub "${bin}"
	local selected; selected="$(mktemp)"
	run env STUB_PROMOTED_DIGEST="${A_DIGEST}" STUB_A_DIGEST="${A_DIGEST}" STUB_B_DIGEST="${B_DIGEST}" STUB_BEHAVIOR=ok PATH="${bin}:${PATH}" GH_TOKEN=test GITHUB_OUTPUT="${selected}" BUILD_WORKFLOW=build-image.yml BUILD_BRANCH=main REPOSITORY=projectbluefin/finpilot IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable SBOM_ARTIFACT=sbom-finpilot bash "${SCRIPT}"
	[ "${status}" -eq 0 ]
	local matched; matched="$(sed -n 's/^digest=//p' "${selected}")"
	local digest_script; digest_script="$(mktemp)"
	extract_run_block "Get image digest" >"${digest_script}"
	grep -Fq 'MATCHED_DIGEST: ${{ steps.build_run.outputs.digest }}' "${WORKFLOW}"
	local result; result="$(mktemp)"
	run env MATCHED_DIGEST="${matched}" STUB_PROMOTED_DIGEST="${B_DIGEST}" PATH="${bin}:${PATH}" GITHUB_OUTPUT="${result}" IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable bash "${digest_script}"
	[ "${status}" -eq 0 ]
	[ "$(sed -n 's/^digest=//p' "${result}")" = "${A_DIGEST}" ]
}

@test "inline release resolves the digest and rejects failed or malformed lookups" {
	local bin; bin="$(mktemp -d)"
	make_skopeo_stub "${bin}"
	local digest_script; digest_script="$(mktemp)"
	extract_run_block "Get image digest" >"${digest_script}"
	local result; result="$(mktemp)"
	run env MATCHED_DIGEST="" STUB_PROMOTED_DIGEST="${A_DIGEST}" PATH="${bin}:${PATH}" GITHUB_OUTPUT="${result}" IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable bash "${digest_script}"
	[ "${status}" -eq 0 ]
	[ "$(sed -n 's/^digest=//p' "${result}")" = "${A_DIGEST}" ]
	for bad in "" "sha256:unknown"; do
		: >"${result}"
		run env MATCHED_DIGEST="" STUB_PROMOTED_DIGEST="${bad}" PATH="${bin}:${PATH}" GITHUB_OUTPUT="${result}" IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable bash "${digest_script}"
		[ "${status}" -ne 0 ]
		[ ! -s "${result}" ]
	done
	printf '#!/bin/bash\nexit 1\n' >"${bin}/skopeo"
	run env MATCHED_DIGEST="" PATH="${bin}:${PATH}" GITHUB_OUTPUT="${result}" IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable bash "${digest_script}"
	[ "${status}" -ne 0 ]
	[ ! -s "${result}" ]
}

@test "the stub reads the short limit form, so -L 1 cannot hide the promoted run" {
	local bin; bin="$(mktemp -d)"
	make_gh_stub "${bin}" "${A_DIGEST}" "${B_DIGEST}" "ok"
	make_skopeo_stub "${bin}"

	local form workflow script gh_output out status
	local variant=0
	for form in "-L 1" "-L1"; do
		variant=$((variant + 1))
		workflow="${BATS_TEST_TMPDIR}/workflow-limit-${variant}.yml"
		script="${BATS_TEST_TMPDIR}/selection-limit-${variant}.sh"
		sed -E "s/(-L[[:space:]]*|--limit[[:space:]=]+)[0-9]+/${form}/" "${WORKFLOW}" >"${workflow}"
		run grep -qF -- "${form}" "${workflow}"
		[ "${status}" -eq 0 ]
		extract_run_block "Find build artifact for the promoted digest" "${workflow}" >"${script}"
		[ -s "${script}" ]

		gh_output="$(mktemp)"
		status=0
		if out="$(env STUB_PROMOTED_DIGEST="${A_DIGEST}" STUB_A_DIGEST="${A_DIGEST}" STUB_B_DIGEST="${B_DIGEST}" STUB_BEHAVIOR="ok" PATH="${bin}:${PATH}" GH_TOKEN=test GITHUB_OUTPUT="${gh_output}" BUILD_WORKFLOW=build-image.yml BUILD_BRANCH=main REPOSITORY=projectbluefin/finpilot IMAGE=ghcr.io/projectbluefin/finpilot STREAM_NAME=stable SBOM_ARTIFACT=sbom-finpilot bash "${script}" 2>&1)"; then
			status=0
		else
			status=$?
		fi
		[ "${status}" -eq 1 ]
		[[ "${out}" == *"No retained SBOM matches promoted digest"* ]]
	done
}
