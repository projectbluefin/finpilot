#!/usr/bin/env bats
# Unit tests for .github/workflows/promote-main-to-stable.yml.
#
# The workflow is a thin caller around two reusables, but it also carries three
# jobs of its own inline bash, and none of it had ever been executed by a test.
# The one that rewrites history is `repair-promotion-branch`: it force-pushes a
# commit over the promotion branch the reusable just built. Its failure mode is
# silent in the direction that matters — if the repair stops rebuilding, the
# branch keeps the stale paths a rename left behind, its tree no longer matches
# main's, and the tree guard in execute-release.yml refuses the promotion only
# *after* a human has merged the PR. By then `stable` has moved and no release
# was produced.
#
# So the repair script is extracted from the workflow and run for real, against
# throwaway git repositories under BATS_TEST_TMPDIR, with the same branch shapes
# the reusable produces. Nothing here touches a network remote: `origin` is a
# local bare repository, so the force-push is exercised rather than mocked.
#
# The remaining jobs (`locate-promotion-pr`, `unblock-promotion-checks`) talk to
# the GitHub API and are covered statically, for the two invariants that are not
# visible in a run's logs: every job has to agree on one promotion branch name,
# and the run approver has to stay inside its trust boundary.
#
# Run with: bats tests/contract/promote-main-to-stable_test.bats

REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
WORKFLOW="${REPO_ROOT}/.github/workflows/promote-main-to-stable.yml"
PROMOTION_BRANCH="auto/promote-main-to-stable"

# Lift a step's `run: |` block out of the workflow and dedent it, so the tests
# execute the script the workflow executes instead of a copy that can drift.
# The block ends at the first line indented no deeper than the `run:` key.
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

git_q() {
	git -C "${1}" "${@:2}"
}

# A remote carrying main and stable, plus a clone configured the way
# actions/checkout leaves one: a full wildcard fetch refspec, so every branch
# the script names resolves as origin/<branch>.
setup() {
	REPAIR_SCRIPT="${BATS_TEST_TMPDIR}/repair.sh"
	extract_run_block "Rebuild the branch when its tree has drifted" >"${REPAIR_SCRIPT}"

	# Guard the extraction itself: an empty or truncated script would let every
	# assertion below pass against nothing.
	[ -s "${REPAIR_SCRIPT}" ]
	grep -q 'git commit-tree' "${REPAIR_SCRIPT}"

	REMOTE="${BATS_TEST_TMPDIR}/remote.git"
	SEED="${BATS_TEST_TMPDIR}/seed"
	CLONE="${BATS_TEST_TMPDIR}/clone"

	git init -q --bare "${REMOTE}"
	git init -q -b main "${SEED}"
	git_q "${SEED}" config user.email promote@example.invalid
	git_q "${SEED}" config user.name promote

	mkdir -p "${SEED}/build"
	echo original >"${SEED}/build/moved.sh"
	git_q "${SEED}" add -A
	git_q "${SEED}" commit -q -m "feat: seed the image"
	git_q "${SEED}" remote add origin "${REMOTE}"
	git_q "${SEED}" push -q origin main

	# stable starts level with main, as it is right after a promotion.
	git_q "${SEED}" branch stable
	git_q "${SEED}" push -q origin stable
}

clone_repo() {
	git clone -q "${REMOTE}" "${CLONE}"
	git_q "${CLONE}" config user.email promote@example.invalid
	git_q "${CLONE}" config user.name promote
}

# The script operates on the current working directory, so it must only ever be
# started from inside the throwaway clone. Started anywhere else it would fetch
# from, and force-push to, whatever `origin` that directory has.
run_repair() {
	run env -i PATH="${PATH}" HOME="${BATS_TEST_TMPDIR}" \
		PROMOTION_BRANCH="${PROMOTION_BRANCH}" \
		bash -c 'cd "$1" && bash "$2"' _ "${CLONE}" "${REPAIR_SCRIPT}"
}

# Advance main the way a merged pull request does.
commit_on_main() {
	git_q "${SEED}" checkout -q main
	"${@}"
	git_q "${SEED}" add -A
	git_q "${SEED}" commit -q -m "feat: advance main"
	git_q "${SEED}" push -q origin main
}

# Reproduce what reusable-promote-squash leaves behind: stable's history with
# main's tree overlaid on top. Overlaying cannot remove a path main deleted, so
# a renamed file survives on its old path — the drift this job exists to repair.
push_overlay_promotion_branch() {
	git_q "${SEED}" checkout -q -B "${PROMOTION_BRANCH}" stable
	git_q "${SEED}" checkout -q main -- .
	git_q "${SEED}" add -A
	git_q "${SEED}" commit -q -m "chore: promote main to stable"
	git_q "${SEED}" push -q --force origin "${PROMOTION_BRANCH}"
	git_q "${SEED}" checkout -q main
}

origin_tree() {
	git_q "${CLONE}" rev-parse "origin/${1}^{tree}"
}

@test "repair: rebuilds the branch when a rename left the old path behind" {
	commit_on_main git -C "${SEED}" mv build/moved.sh build/renamed.sh
	push_overlay_promotion_branch
	clone_repo

	# Precondition: the branch the reusable built really does carry both paths,
	# so a passing result below cannot come from an already-correct branch.
	run git_q "${CLONE}" ls-tree -r --name-only "origin/${PROMOTION_BRANCH}"
	[[ "$output" == *"build/moved.sh"* ]]
	[[ "$output" == *"build/renamed.sh"* ]]

	run_repair
	[ "$status" -eq 0 ]
	[[ "$output" == *"Rebuilt ${PROMOTION_BRANCH} from main's tree."* ]]

	git_q "${CLONE}" fetch -q origin
	run git_q "${CLONE}" ls-tree -r --name-only "origin/${PROMOTION_BRANCH}"
	[[ "$output" != *"build/moved.sh"* ]]
	[[ "$output" == *"build/renamed.sh"* ]]
}

@test "repair: the rebuilt branch promotes main's exact tree onto stable" {
	commit_on_main git -C "${SEED}" mv build/moved.sh build/renamed.sh
	push_overlay_promotion_branch
	clone_repo

	run_repair
	[ "$status" -eq 0 ]
	[[ "$output" == *"Rebuilt"* ]]
	git_q "${CLONE}" fetch -q origin

	# The tree guard in execute-release.yml compares exactly these two.
	[ "$(origin_tree "${PROMOTION_BRANCH}")" = "$(origin_tree main)" ]

	# One parent, and it is stable: the promotion has to be a squash onto the
	# production branch, not a merge that drags main's history across.
	run git_q "${CLONE}" rev-list --parents -n1 "origin/${PROMOTION_BRANCH}"
	[ "$(echo "$output" | wc -w)" -eq 2 ]
	[ "$(git_q "${CLONE}" rev-parse "origin/${PROMOTION_BRANCH}^1")" = \
		"$(git_q "${CLONE}" rev-parse origin/stable)" ]
}

@test "repair: the rebuilt commit's subject is one execute-release accepts" {
	# The repair force-pushes a single commit, so GitHub's squash merge takes
	# its subject (COMMIT_OR_PR_TITLE). A subject that stops matching the
	# release pattern promotes nothing and reports success, which is the
	# failure execute-release_test.bats guards from the other side.
	commit_on_main git -C "${SEED}" mv build/moved.sh build/renamed.sh
	push_overlay_promotion_branch
	clone_repo

	run_repair
	[ "$status" -eq 0 ]
	[[ "$output" == *"Rebuilt"* ]]
	git_q "${CLONE}" fetch -q origin

	local subject pattern line
	subject="$(git_q "${CLONE}" log -1 --format=%s "origin/${PROMOTION_BRANCH}")"
	line="$(grep -F '=~ ' "${REPO_ROOT}/.github/workflows/execute-release.yml")"
	pattern="${line#*=~ }"
	pattern="${pattern% ]]; then}"
	[ -n "${pattern}" ]

	[[ "${subject}" =~ ${pattern} ]]
	[[ "${subject} (#22)" =~ ${pattern} ]]
}

@test "repair: leaves a branch that already matches main alone" {
	# A correct branch must not be force-pushed: the push would reset the
	# promotion PR's approvals and its unblocked check runs for no change.
	commit_on_main bash -c "echo changed >'${SEED}/build/moved.sh'"
	git_q "${SEED}" push -q --force "origin" "main:refs/heads/${PROMOTION_BRANCH}"
	clone_repo

	local before
	before="$(git_q "${CLONE}" rev-parse "origin/${PROMOTION_BRANCH}")"

	run_repair
	[ "$status" -eq 0 ]
	[[ "$output" == *"already matches main"* ]]

	git_q "${CLONE}" fetch -q origin
	[ "$(git_q "${CLONE}" rev-parse "origin/${PROMOTION_BRANCH}")" = "${before}" ]
}

@test "repair: exits cleanly when there is no promotion branch" {
	# main and stable already match, so the reusable built no branch. That is
	# the ordinary scheduled no-op and must not fail the run.
	clone_repo

	run_repair
	[ "$status" -eq 0 ]
	[[ "$output" == *"No ${PROMOTION_BRANCH} to repair"* ]]

	run git_q "${CLONE}" ls-remote --exit-code --heads origin "${PROMOTION_BRANCH}"
	[ "$status" -ne 0 ]
}

@test "repair: leaves the branch alone when stable moved and the reusable did not rebuild" {
	# When stable has commits missing from main, the reusable pauses promotion
	# and leaves the existing promotion branch on the older stable. Repair must
	# not rebuild it onto the new stable, or merging the PR would drop those
	# stable-only changes.
	commit_on_main git -C "${SEED}" mv build/moved.sh build/renamed.sh
	push_overlay_promotion_branch
	git_q "${SEED}" checkout -q stable
	echo hotfix >"${SEED}/build/hotfix.sh"
	git_q "${SEED}" add -A
	git_q "${SEED}" commit -q -m "fix: stable-only change"
	git_q "${SEED}" push -q origin stable
	git_q "${SEED}" checkout -q main
	clone_repo

	local before
	before="$(git_q "${CLONE}" rev-parse "origin/${PROMOTION_BRANCH}")"

	run_repair
	[ "$status" -eq 0 ]
	[[ "$output" == *"not built on the current stable"* ]]

	git_q "${CLONE}" fetch -q origin
	[ "$(git_q "${CLONE}" rev-parse "origin/${PROMOTION_BRANCH}")" = "${before}" ]
}

@test "promote: every job names the same promotion branch" {
	# open-pr, repair, locate, unblock and sbom-status-stale each hardcode the
	# branch the reusable derives from source_branch/target_branch. Five copies
	# of one name drift silently:
	# the repair would rebuild a branch nobody looks for, and the approver would
	# approve runs on a branch nobody promotes.
	local source_branch target_branch
	source_branch="$(sed -n 's/^ *source_branch: *//p' "${WORKFLOW}")"
	target_branch="$(sed -n 's/^ *target_branch: *//p' "${WORKFLOW}")"
	[ -n "${source_branch}" ]
	[ -n "${target_branch}" ]

	run grep -c "PROMOTION_BRANCH: auto/promote-${source_branch}-to-${target_branch}$" "${WORKFLOW}"
	[ "$status" -eq 0 ]
	[ "$output" -eq 5 ]

	# And the PR is looked up against the branch the promotion targets.
	run grep -F -- "--base ${target_branch}" "${WORKFLOW}"
	[ "$status" -eq 0 ]
}

@test "promote: the PR lookup is scoped to an open promotion PR" {
	# Without --state open the lookup can return a merged promotion PR, and the
	# gate would then verify and label last week's release.
	run grep -A8 -F 'gh pr list' "${WORKFLOW}"
	[ "$status" -eq 0 ]
	[[ "$output" == *"--state open"* ]]
	[[ "$output" == *'--head "${PROMOTION_BRANCH}"'* ]]
	# A fork can use the same branch name; only this repository's PR counts.
	# Both the requested field and the filter must stay together: without
	# isCrossRepository in --json, jq sees null and `null | not` passes every PR.
	[[ "$output" == *"--json number,isCrossRepository"* ]]
	[[ "$output" == *'select(.isCrossRepository | not)'* ]]

	# Every consumer must tolerate the no-op run, where there is no PR at all.
	run grep -c "needs.locate-promotion-pr.outputs.pr_number != ''" "${WORKFLOW}"
	[ "$status" -eq 0 ]
	[ "$output" -eq 3 ]
}

@test "promote: the run approver stays inside its trust boundary" {
	# This job holds actions: write and approves held workflow runs. Approving
	# on branch alone would approve a run from any actor who can push that
	# branch name; approving on actor alone would approve that bot's runs on any
	# branch. Both filters have to be present, on the same selection.
	local filter
	filter="$(grep -F 'runs_filter=' "${WORKFLOW}")"
	[ -n "${filter}" ]
	[[ "${filter}" == *'.head_branch == \"${PROMOTION_BRANCH}\"'* ]]
	[[ "${filter}" == *'.actor.login == \"github-actions[bot]\"'* ]]

	# Only runs GitHub is actually holding may be approved.
	run grep -F 'actions/runs?status=action_required' "${WORKFLOW}"
	[ "$status" -eq 0 ]
}

@test "promote: opens weekly on Tuesdays or on dispatch, and refreshes after the image build" {
	# New promotion PRs open on the Tuesday schedule or a dispatch. The build
	# trigger stays so an open PR keeps up with main (#931); a push trigger
	# would race build-image.yml, so the release gate could verify the :testing
	# image from the previous commit (#753). workflow_run matches the build by
	# its display name: if build-image.yml is ever renamed, GitHub silently
	# stops firing this workflow, with no failed run to notice. Pin both ends.
	local build_name
	build_name="$(sed -n 's/^name: *//p' "${REPO_ROOT}/.github/workflows/build-image.yml")"
	[ -n "${build_name}" ]

	local on_block
	on_block="$(awk '/^on:/ { grab = 1; next } grab && /^[^ #]/ { exit } grab' "${WORKFLOW}")"
	[ -n "${on_block}" ]

	[[ "${on_block}" == *"cron: \"0 4 * * 2\""* ]]
	[[ "${on_block}" == *"workflow_dispatch:"* ]]
	[[ "${on_block}" == *"workflows: [\"${build_name}\"]"* ]]
	[[ "${on_block}" == *"types: [completed]"* ]]
	[[ "${on_block}" == *"branches: [main]"* ]]
	# The racing push trigger must not come back.
	run grep -E '^  push:' <<<"${on_block}"
	[ "$status" -eq 1 ]
}

@test "promote: a build-triggered run only refreshes an open PR, and never after a failed build" {
	# Without this gate every main build would open a promotion PR again,
	# undoing the weekly cadence. Schedule and dispatch must still promote.
	local open_pr
	open_pr="$(awk '/^  open-pr:/ { grab = 1; print; next } grab && /^  [^ #]/ { exit } grab' "${WORKFLOW}")"
	[ -n "${open_pr}" ]
	[[ "${open_pr}" == *"PROMOTION_BRANCH: ${PROMOTION_BRANCH}"* ]]
	[[ "${open_pr}" == *"--state open"* ]]
	[[ "${open_pr}" == *'select(.isCrossRepository | not)'* ]]
	# Read-only: it only looks the PR up.
	run grep -E '^      [a-z-]+: write' <<<"${open_pr}"
	[ "$status" -eq 1 ]
	# Never skipped: a skipped job skips every job below it in the needs chain
	# (repair, locate, gate, sbom-check) unless each adds a status function.
	run grep -E '^    if:' <<<"${open_pr}"
	[ "$status" -eq 1 ]

	local promote
	promote="$(awk '/^  promote:/ { grab = 1; print; next } grab && /^  [^ #]/ { exit } grab' "${WORKFLOW}")"
	[ -n "${promote}" ]
	[[ "${promote}" == *"needs: [open-pr]"* ]]
	[[ "${promote}" == *"if: needs.open-pr.outputs.proceed == 'true'"* ]]
}

@test "promote: the open-pr decision promotes on schedule and dispatch, and on a green build only with an open PR" {
	# Run the decision script for real, with gh stubbed on PATH.
	local script stub out
	script="$(awk '/^  open-pr:/ { grab = 1 } grab && /^        run: \|/ { body = 1; next } body && /^  [^ ]/ { exit } body' "${WORKFLOW}" | sed 's/^          //')"
	[ -n "${script}" ]
	stub="${BATS_TEST_TMPDIR}/bin"
	mkdir -p "${stub}"
	printf '#!/usr/bin/env bash\necho "${FAKE_OPEN_COUNT}"\n' >"${stub}/gh"
	chmod +x "${stub}/gh"

	decide() {
		out="${BATS_TEST_TMPDIR}/out"
		: >"${out}"
		env PATH="${stub}:${PATH}" GITHUB_OUTPUT="${out}" REPOSITORY=o/r \
			PROMOTION_BRANCH="${PROMOTION_BRANCH}" EVENT_NAME="$1" \
			BUILD_CONCLUSION="$2" FAKE_OPEN_COUNT="$3" bash -c "${script}" >/dev/null
		cat "${out}"
	}

	[ "$(decide schedule '' 0)" = "proceed=true" ]
	[ "$(decide workflow_dispatch '' 0)" = "proceed=true" ]
	[ "$(decide workflow_run success 1)" = "proceed=true" ]
	[ "$(decide workflow_run success 0)" = "proceed=false" ]
	[ "$(decide workflow_run failure 1)" = "proceed=false" ]
	[ "$(decide workflow_run cancelled 1)" = "proceed=false" ]
}

@test "promote: every downstream job gates on promote succeeding" {
	# A skipped promote must stop the chain: every job that needs promote
	# gates on its success rather than running on 'skipped'. Checked per job,
	# so one gated job cannot hide another that runs unconditionally.
	run awk '
		/^jobs:/ { in_jobs = 1; next }
		!in_jobs { next }
		/^  [a-z][a-z0-9-]*:/ { finish(); job = $1; needs = 0; gated = 0; next }
		/^    needs: \[promote[],]/ { needs = 1 }
		/^    if:/ && index($0, "needs.promote.result == \047success\047") { gated = 1 }
		function finish() { if (needs) { checked++; if (!gated) { print "ungated: " job; bad = 1 } } }
		END { finish(); print "checked " checked; exit bad || checked < 1 }
	' "${WORKFLOW}"
	[ "$status" -eq 0 ]
}

@test "promote: a failed main build marks release/sbom pending" {
	# A red main build skips promote and so sbom-check, leaving an earlier green
	# release/sbom on the promotion PR. A dedicated job must reset it, and it
	# must hold no write permission beyond statuses.
	local job
	job="$(awk '/^  sbom-status-stale:/ { grab = 1; print; next } grab && /^  [^ #]/ { exit } grab' "${WORKFLOW}")"
	[ -n "${job}" ]
	[[ "${job}" == *"if: github.event_name == 'workflow_run' && github.event.workflow_run.conclusion != 'success'"* ]]
	[[ "${job}" == *"statuses: write"* ]]
	[[ "${job}" == *"state=pending"* ]]
	[[ "${job}" == *'context="release/sbom"'* ]]
	[[ "${job}" == *"--state open"* ]]
	[[ "${job}" == *'select(.isCrossRepository | not)'* ]]
	run grep -E '^      [a-z-]+: write' <<<"${job}"
	[ "$status" -eq 0 ]
	[ "$output" = "      statuses: write" ]
}

@test "promote: the SBOM check ignores pull request runs" {
	# gh run list --branch matches the head branch name only, so a fork pull
	# request from a branch named main is listed with main's own builds. Its
	# artifact must never turn release/sbom green (#1080). Run the script for
	# real: the stub lists one run, of the given event, whose artifact matches.
	local script="${BATS_TEST_TMPDIR}/sbom-check.sh" stub="${BATS_TEST_TMPDIR}/sbom-bin"
	extract_run_block "Check for a retained SBOM matching :testing" >"${script}"
	grep -q 'context="release/sbom"' "${script}"
	mkdir -p "${stub}"
	cat >"${stub}/skopeo" <<'EOF'
#!/usr/bin/env bash
echo "${FAKE_DIGEST}"
EOF
	cat >"${stub}/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
"pr view") echo headsha ;;
"run list")
	# Like gh, return only the fields --json asks for.
	while [ "$#" -gt 0 ] && [ "$1" != "--json" ]; do shift; done
	jq -cn --arg fields "$2" --arg event "${FAKE_EVENT}" \
		'[{databaseId: 1, event: $event} | with_entries(select(.key | IN($fields | split(",")[])))]'
	;;
"run download")
	mkdir -p "${!#}"
	echo "${FAKE_DIGEST}" >"${!#}/image-digest"
	;;
"api repos/o/r/statuses/headsha") printf '%s\n' "$@" | sed -n 's/^state=//p' ;;
*) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
EOF
	chmod +x "${stub}/skopeo" "${stub}/gh"

	sbom_state() {
		env PATH="${stub}:${PATH}" GH_TOKEN=test REPOSITORY=o/r PR_NUMBER=1 \
			IMAGE=ghcr.io/o/r FAKE_EVENT="$1" \
			FAKE_DIGEST="sha256:$(printf 'a%.0s' {1..64})" bash "${script}"
	}

	[ "$(sbom_state push)" = "success" ]
	[ "$(sbom_state workflow_dispatch)" = "success" ]
	[ "$(sbom_state pull_request)" = "failure" ]
	[ "$(sbom_state pull_request_target)" = "failure" ]
}

@test "promote: every push to main builds, so every push refreshes the promotion PR" {
	# The promotion PR is refreshed when build-image.yml completes. A path
	# filter there lets a push move main without a build, leaving the PR on an
	# older tree that execute-release.yml refuses only after it is merged.
	run grep -E '^[[:space:]]+paths(-ignore)?:' "${REPO_ROOT}/.github/workflows/build-image.yml"
	[ "$status" -eq 1 ]
}
