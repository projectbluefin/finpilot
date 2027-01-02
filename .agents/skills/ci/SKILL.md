---
name: ci
description: >-
  GitHub Actions, Renovate, the two-branch release model, signing, and
  promotion. Use when changing workflows, dependency policy, or releasing.
---

# CI

## Workflows

| Workflow | Trigger | Does |
|---|---|---|
| `build-image.yml` | every push to `main` (no path filter), dispatch | Builds, signs, and pushes the image. |
| `execute-release.yml` | push to `stable` | Promotes the candidate digest. Does not rebuild. |
| `promote-main-to-stable.yml` | weekly schedule (Tuesday 04:00 UTC), dispatch; completed `build-image.yml` run on `main` refreshes an already-open PR | Opens the squash promotion PR and runs the release gate on it. |
| `ci-alert.yml` | completed `build-image.yml` (pushes to `main` only), `execute-release.yml` or `promote-main-to-stable.yml` run | Opens or reopens one `[CI] … failed` issue per workflow and closes it after a green run. Matches workflows by their `name:`, so rename both sides together. A build-triggered promotion run can raise its alert but not close it, because it can succeed without promoting anything. |
| `pr-validation.yml` | pull request | The `validate` check: shellcheck and hadolint. The `Audit GitHub Actions` check: zizmor at medium severity and confidence. Give rights per job and pass secrets by name. |
| `pr-build.yml` | pull request, merge queue | The `PR image build` check: builds the image (no push, no signing) and runs the same package scan as main, failing on a broken scan, when the Containerfile, Justfile, `.dockerignore`, `build/`, `custom/`, `build-image.yml` or the workflow itself changes; passes in seconds otherwise. A moved file counts under both its old and new path, names are read raw (`-z`) because git quotes non-ASCII ones, and a failed diff fails the check. |
| `validate-brewfiles.yml` | pull request, merge queue | The `Validate Brewfiles` check: Brewfiles, without evaluating them. |
| `validate-flatpaks.yml` | pull request, merge queue | The `Validate Flatpaks` check: Flatpak preinstall files against Flathub. |
| `validate-justfiles.yml` | pull request, merge queue | The `Validate Justfiles` check: `just check`. |
| `validate-renovate.yml` | pull request, merge queue, push | The `Validate Renovate config / Validate Renovate config` check: Renovate config. This is a reusable-workflow caller, so GitHub reports the check context as the caller job name plus the reusable job name; use this full two-part name when setting the required check. |
| `unit-tests.yml` | push, pull request, merge queue | The `BATS unit tests` check. |
| `renovate.yml` | schedule, config change | Runs Renovate. |
| `clean.yml` | schedule | Deletes images older than 90 days, except those tagged `stable`, `stable-testing` or `testing`. A new channel tag has to be added to its `exclude-tags`. |

Most are thin callers of reusable workflows in `projectbluefin/actions`.

## The release model

`main` publishes `:stable-testing`. `stable` never rebuilds: promotion is a
squash PR from `main` to `stable`, and `execute-release.yml` copies the digest
`:testing` resolves to. The README owns the release table and the promotion
gate's current limits.

The factory reusable puts its release gate and its auto-merge enrollment behind
one input, `enqueue_promotion`. A personal repository cannot enroll — there is no
merge queue, and `gh pr merge --auto` refuses without a merge method — so
enrollment is off, and `promote-main-to-stable.yml` runs the gate itself in its
own `gate` job to keep the pre-merge check. That gate resolves `:testing` when it
runs, so it attests the current candidate. The binding comes from
`execute-release.yml` passing `source_branch: main`, which makes the reusable
refuse to promote at all once `main` has moved past the promotion commit; a
manual dispatch is exempt, because that path is deliberate recovery.

`build-image.yml` takes no `paths`/`paths-ignore` filter, on purpose. The
promotion PR opens on the weekly Tuesday schedule (or a dispatch). While it is
open, it is refreshed only when that build finishes, so a push that skips the build moves `main` past the PR's tree, and
`execute-release.yml` refuses the merged PR after `stable` has already moved
(finpilot #931: a validator-only change did exactly that). The price is an extra
build for documentation-only pushes. A path-filtered `push` trigger on the
promotion workflow would instead fire on mixed commits before their image exists
(#753). If `main` has moved since the PR was refreshed, run
`gh workflow run promote-main-to-stable.yml --ref main` before merging.

The release's SBOM is generated at build time, not scanned on the release run.
`build-image.yml` installs Syft and scans the already-built local image with the
Justfile's `sbom` recipe (`SYFT=<syft> sudo -E just sbom <image> <tag>
sbom-current`). Syft's `podman:` source talks to the Podman API socket, which
this rootful build has no rootful instance of (finpilot #683), so the recipe
mounts the image with `podman image mount`, scans it as a directory (`dir:`),
and unmounts it even when the scan fails. That reads the layers from the btrfs
podman storage this build already used, with no daemon and no second copy of
the ~3 GB image, and the SBOM still describes the exact digest that is pushed.
It catalogs with `rpm-db-cataloger`, `--parallelism 1`, and the workflow uploads
it as the `sbom-finpilot` artifact. Keep the Syft command in the recipe only:
`tests/template/justfile-sbom_test.bats` fails if a workflow calls Syft
directly.

The `PR image build` check (`pr-build.yml`) runs the same recipe on the image it
just built, and there a failed scan, or one that lists fewer than 500 packages,
fails the check (finpilot #686). On main the scan stays non-blocking (below), so
without the PR check a broken scan only shows up in main's build log, which is
how #681's scan merged with every check green. `build-image.yml` is a PR build
input for this reason, so a change to main's scan alone still builds and scans. `execute-release.yml`'s release job passes `build_workflow:
build-image.yml`, `build_branch: main`, and `sbom_artifact: sbom-finpilot` so it
downloads that artifact instead of scanning the promoted image inline. Scanning
inline pulls and unpacks the ~3 GB image on a bare ubuntu-24.04 runner, where the
runner is evicted before the scan finishes (finpilot #678) and the release ships
an empty package list. The build-time catalog reads the layers from the btrfs
podman storage this build already used, so there is no second pull and the SBOM
describes the exact digest that is pushed. The artifact includes an image-digest
file. The local release-from-build.yml consumer selects a successful build whose
artifact matches the promoted digest and stops release publication if no match
is retained or its download fails. There is no empty-SBOM fallback on this path.
The release notes use the same matched digest, rather than looking up the
mutable tag again. Inline mode resolves it separately and refuses to publish
when the lookup fails or returns a malformed digest.
The release tag and generated notes target the matched build run's commit on
`main`, not the default branch head at release time. Do not target the `stable`
squash commit: the notes' merged-PR list would lose the individual `main` PRs
(finpilot #1034). `create-release` fails if today's tag already exists on a
different commit, so a second same-day release of a newer build needs the old
release and tag dealt with by a maintainer first.
The SBOM steps are `continue-on-error` and each runs only after the previous one
succeeded, so a failed main scan still permits the image to be pushed and signed
and no partial artifact is uploaded, but the build fails at its final step when
no digest was recorded, so it cannot trigger promotion on build completion.
Syft installation gets two retries; every promotion run (weekly, dispatched, or
after a green main build while a PR is open) also sets a non-required `release/sbom` status by
matching `:testing` against retained successful build artifacts. Upload failures
can still leave a green build without an artifact; the status exposes that case.
That lookup skips `pull_request*` runs: `gh run list --branch main` matches the
head branch name only, so a fork pull request from a branch named `main` is
listed as well (finpilot #1080). Request `event` and filter on it in any lookup
that trusts a run's artifact.
When a main build finishes without success, the `sbom-status-stale` job resets
`release/sbom` on the open promotion PR to pending; the next green main build or
scheduled promotion run checks it again.
The artifact is kept for 90 days, because main only builds when it changes and
the promoted build can be weeks old when the promotion PR merges.

The same reusable builds the squash branch, and it stages deletions with
`git diff --diff-filter=D`. Git reports a moved file as a rename, so a path `main`
moved survives on its old path and the branch's tree stops matching `main`'s —
the state the guard above refuses, but only after the PR is merged.
`repair-promotion-branch` in `promote-main-to-stable.yml` rebuilds the branch from
`main`'s tree only when the squash commit's parent is the current `stable` tip.
The reusable can succeed without rebuilding when `stable` has changes missing
from `main`. Repairing an older branch then would revert those changes.
The `validate` check fails a promotion PR
whose tree does not match `main`. The sweep belongs to `projectbluefin/actions`;
the one-line fix there is `--no-renames`.

## No registry layer cache

`just build` passes neither `--cache-from` nor `--cache-to`, and no workflow
may add them. A cached layer is content from registry storage that nothing
proves this repository's build made, and `build-image.yml` would sign and attest
it; the promotion gate would then accept it. `justfile-build_test.bats` fails if
the flags come back (finpilot #1103).

## Signing

Keyless OIDC via Cosign. There are no keys to generate or store; the workflow
needs `id-token: write` and `packages: write`. Unsigned images fail the promotion
gate. The README has the command to verify an image.

The promotion gate is the *only* enforcement point. Nothing checks the signature
on an installed system, so `00-image-info.sh` writes an unverified update
transport (`ostree-unverified-image:docker://…`) and the README says so.
`ostree-image-signed:` would send the client to `/etc/containers/policy.json`,
which Common supplies with no scope for this namespace — it would verify against
the `""` catch-all, `insecureAcceptAnything`, and report success having checked
nothing. Adding a scope does not rescue it while signing stays keyless:
containers/image matches a Fulcio certificate on `subjectEmail` alone
(mandatory, exact, with a standing FIXME for URI SANs in
`signature/fulcio_cert.go`), and a GitHub Actions certificate names its workflow
in a URI SAN with no email to match. Device-side verification is a key-based
signing change first, a policy change second.
`tests/contract/image-signing_test.bats` fails if either side moves alone.

The identity regexp the release workflows pass to the reusables is scoped with
`github.repository`, not `github.repository_owner`. Matching the owner and then
any repository accepts a signature minted by any repository in the org, and
`github.repository` keeps the scope correct in a fork without hardcoding it.

## Renovate

Self-hosted through `projectbluefin/actions`, running every six hours. It pins
GitHub Actions to SHAs and updates image digests. The policy lives in
`.github/renovate.json`: updates below a major automerge once checks pass;
majors wait for a pull request — except `quay.io/fedora-ostree-desktops/*`,
where cross-major bumps do not open a PR at all (the rule is `enabled: false`).
A Fedora major rebase for that namespace is a deliberate manual step: bump the
tag in `Containerfile` by hand when the next major is released and validated.
A major's pull request also gets the `needs-owner-merge` label. `automerge: false`
only stops Renovate; a merge bot can still merge the pull request once checks pass.
projectbluefin's hive honours that label and leaves the merge to the owner.
The release workflows (`build-image.yml`, `execute-release.yml`, and
`promote-main-to-stable.yml`) are kept on their own `release-workflows-` branch
and always use `automerge: false`; the hive handles their updates as human-merge
paths, with one exception: it merges a pin-only update (a SHA or digest pin
bump) once checks pass. Anything else, a major included, waits for a person.
The same pin-only exception applies to hive updates, even when they are not
Renovate pull requests.

Renovate needs the `RENOVATE_TOKEN` secret and auto-merge enabled. Both are
onboarding steps. The secret is optional: with it unset the workflow logs a skip
and the run stays green, which is how upstream runs, where an org-wide app does
the work instead. The check sits in its own `token` job because a job that calls
a reusable workflow cannot hold steps, and `jobs.<job_id>.if` cannot read the
secrets context — `secrets` in a job-level `if` is a parse error, not a skip.

Automerge deliberately covers GitHub Actions SHA bumps, which reverses a guard
upstream kept. Those SHAs run in jobs holding `packages: write` and
`id-token: write`, and the PR image build runs only when the image's inputs
change, which an action bump does not (except one in `build-image.yml`, a build
input since #686), so a bump merges with only shellcheck, hadolint, zizmor, and
the test suite having run. Putting the
guard back is one rule — `matchManagers: ["github-actions"]` with
`automerge: false`.

## Making a change

1. Open a pull request against `main`.
2. Wait for `validate` and the image build.
3. Merge. `main` publishes `:stable-testing`.
4. Review and merge the promotion PR to publish `:stable`.

## Apt mirror resilience

The `unit-tests.yml` `Install bats` step runs `apt-get` against the runner
image's stock Ubuntu mirrors. A slow mirror can leave apt waiting past the
10-minute job timeout, cancelling a run whose diff cannot have caused the
stall (issue #497, observed on PR #492 head 5769c24, job 112944421448). The
step fronts both `apt-get update` and `apt-get install` with `timeout 180`,
passes `-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o
Acquire::Retries=2` to each so a stalled socket fails fast from either
half, and `--no-install-recommends` to skip the `bats-doc` package the
workflow never reads. The wall-clock cap is what catches a slow-but-alive
mirror; the per-call timeouts only fire on inactivity.

## Skipped cases pass the job

bats reports a skipped case as `ok … # skip`, so `unit-tests.yml` stays green
when a whole file skips. Ubuntu's AppArmor restriction blocks unprivileged
user namespaces by default. `unit-tests.yml` lifts that restriction on its
ephemeral runner before the suite and checks that `unshare -rm` can mount a
tmpfs; failure stops the job rather than silently skipping VM launch coverage.
The `run-vm` cases need that isolation for tmpfs mounts over firmware paths and
`/dev/kvm`. Check the test log for `# skip unprivileged user namespaces are
unavailable` after changing the runner or namespace setup; none should appear.

Prefer stubbing privileged commands on PATH when absolute paths do not require
mount isolation: `sudoif` resolves `sudo` with `command -v` and the recipes call
it by name, so one recording stub catches both, and setting `SUDO_USER`
short-circuits `_rootful_load_image`. The installer-build file was
namespace-gated and skipped all 24 cases until issue #660.

## Assertions that cannot fail

bash exempts a `!`-negated command from `set -e`, so a bare `! grep …` that is
not the last command of a bats case never fails it. Three such lines in
`tests/contract/sbom-digest-binding_test.bats` were inert until #868. Write
`run grep …` then `[ "$status" -eq 1 ]` instead: `run` records the exit code
in `$status` without failing, so the following `[ "$status" -eq 1 ]` is what
fails the case.

Two traps follow when the assertion reads a workflow file.

- Match the flag, not the command line. `gh run list` spans three lines in
  `release-from-build.yml`, so `grep 'gh run list.*--limit 1'` never matches
  anything; match `--limit 1` alone, excluding `--limit 100`.
- A stub has to honour the argument it models. A stub `gh` that returns every
  run whatever `--limit` says cannot catch a workflow narrowed to the newest
  run, so the behavioural case passes on the same mutant the textual one
  guards. Parse the flag in the stub and vary the output.
