#!/usr/bin/env bats
# Contract: pr-build.yml builds the image for every change that goes into it.
#
# The "PR image build" check is green whether it built the image or skipped the
# build, so a decision that wrongly skips lets a broken image merge with every
# check passing. The decision script is lifted out of the workflow and run
# against real merge commits, so it cannot drift from what CI runs.
#
# Run with: bats tests/contract/pr-build-decision_test.bats

REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/pr-build.yml"

# Lift a step's `run: |` block out of the workflow and dedent it. The block ends
# at the first line indented no deeper than the `run:` key.
extract_run_block() {
	awk -v marker="$1" '
		$0 ~ marker { found = 1 }
		found && !grab && $0 ~ /run: \|/ { match($0, /^ */); indent = RLENGTH; grab = 1; next }
		grab {
			if ($0 ~ /^[[:space:]]*$/) { print ""; next }
			match($0, /^ */)
			if (RLENGTH <= indent) exit
			print substr($0, indent + 3)
		}
	' "${WORKFLOW}"
}

setup() {
	SCRIPT="${BATS_TEST_TMPDIR}/decide.sh"
	extract_run_block "name: Decide whether to build" >"${SCRIPT}"
	[ -s "${SCRIPT}" ]

	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
	export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com
	export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

	REPO="${BATS_TEST_TMPDIR}/repo"
	git init -q -b main "${REPO}"
	cd "${REPO}"
	commit_file README.md
	BASE="$(git rev-parse HEAD)"
}

# Append to a file, creating it and its directory as needed, and commit it.
commit_file() {
	mkdir -p "$(dirname "$1")"
	echo "change" >>"$1"
	git add -- "$1"
	git commit -q -m "change $1"
}

# Leave HEAD on the merge commit GitHub makes for a pull request that changes $1.
merge_pr_changing() {
	git checkout -q -B pr "${BASE}"
	commit_file "$1"
	git checkout -q main
	git merge -q --no-ff -m "merge pr" pr
}

# Run the decision for event $1, with $2 as the merge group's base.
decide() {
	export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
	export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
	: >"${GITHUB_OUTPUT}"
	EVENT_NAME="$1" MERGE_GROUP_BASE="${2:-}" run bash "${SCRIPT}"
	[ "$status" -eq 0 ]
}

@test "pr-build: a pull request changing any build input builds the image" {
	for path in Containerfile Justfile .dockerignore build/10-overlay.sh \
		custom/files/etc/nested/example.conf \
		.github/workflows/pr-build.yml .github/workflows/build-image.yml; do
		git checkout -q -B main "${BASE}"
		merge_pr_changing "${path}"
		decide pull_request
		if [ "$(cat "${GITHUB_OUTPUT}")" != "build=1" ]; then
			printf 'FAIL: a change to %s does not build the image\n' "${path}" >&2
			return 1
		fi
	done
}

@test "pr-build: every directory the Containerfile copies in is a build input" {
	mapfile -t sources < <(awk '$1 == "COPY" && $2 !~ /^--from/ { print $2 }' "${REPO_ROOT}/Containerfile")
	[ "${#sources[@]}" -gt 0 ]
	for source in "${sources[@]}"; do
		git checkout -q -B main "${BASE}"
		merge_pr_changing "${source}/example"
		decide pull_request
		if [ "$(cat "${GITHUB_OUTPUT}")" != "build=1" ]; then
			printf 'FAIL: the Containerfile copies %s, but changing it does not build the image\n' "${source}" >&2
			return 1
		fi
	done
}

@test "pr-build: a docs-only pull request skips the build and says so" {
	merge_pr_changing docs/guide.md
	decide pull_request
	[ "$(cat "${GITHUB_OUTPUT}")" = "build=0" ]
	grep -Fq "No build inputs changed" "${GITHUB_STEP_SUMMARY}"
}

@test "pr-build: build inputs that only main changed do not build a docs-only pull request" {
	commit_file Containerfile
	merge_pr_changing docs/guide.md
	decide pull_request
	[ "$(cat "${GITHUB_OUTPUT}")" = "build=0" ]
}

@test "pr-build: a merge group builds when any pull request in it changes a build input" {
	# The last pull request is docs-only, so HEAD^1 alone would miss the first.
	merge_pr_changing Containerfile
	merge_pr_changing docs/guide.md
	decide merge_group "${BASE}"
	[ "$(cat "${GITHUB_OUTPUT}")" = "build=1" ]
}

@test "pr-build: moving a file out of a build directory builds the image" {
	commit_file build/30-example.sh
	BASE="$(git rev-parse HEAD)"
	git checkout -q -B pr
	mkdir -p docs
	git mv build/30-example.sh docs/30-example.sh
	git commit -q -m "move"
	git checkout -q main
	git merge -q --no-ff -m "merge pr" pr
	decide pull_request
	[ "$(cat "${GITHUB_OUTPUT}")" = "build=1" ]
}

@test "pr-build: a build input with an unusual character in its name builds the image" {
	# git quotes each of these names unless it is asked for raw ones.
	for path in custom/é.conf 'custom/a"b.conf' 'build/a\b.sh' $'custom/a\tb.conf' $'custom/a\nb.conf'; do
		git checkout -q -B main "${BASE}"
		merge_pr_changing "${path}"
		decide pull_request
		if [ "$(cat "${GITHUB_OUTPUT}")" != "build=1" ]; then
			printf 'FAIL: a change to %q does not build the image\n' "${path}" >&2
			return 1
		fi
	done
}

@test "pr-build: a line break in a file name cannot start a log line" {
	merge_pr_changing $'custom/a\n::error::b.conf'
	decide pull_request
	[ "$(cat "${GITHUB_OUTPUT}")" = "build=1" ]
	! grep -q '^::' <<<"${output}"
}

@test "pr-build: an unreadable base fails instead of skipping the build" {
	EVENT_NAME=merge_group MERGE_GROUP_BASE="$(printf '1%.0s' {1..40})" \
		GITHUB_OUTPUT=/dev/null GITHUB_STEP_SUMMARY=/dev/null run bash "${SCRIPT}"
	[ "$status" -ne 0 ]
}
