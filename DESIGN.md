# Agent Dev Dispatch — Architecture

Status: draft, v1 design
Owner: alanjlaser@gmail.com

## Goal

Offload Dev Agent work from local Claude sessions to a hosted environment, so the local session is freed for Analysis, Review, and PM activities while implementation runs against an approved design. PRD/design stays local and human-in-the-loop; coding becomes a dispatched job that returns a PR.

## Approach

Local skill `/cloud-dev` reads an `.agent/tasks/<TASK_ID>.*.yaml` task that has reached `design_approved`, pushes the working branch, and triggers a GitHub Actions workflow. The workflow runs on a **Codespace registered as a self-hosted Actions runner** (label `agent-runner`). The workflow invokes a single runner script which produces commits on the branch and a `dev-report.md` artifact. Local Review Agent picks up the resulting PR.

The architecture is built around a **runner seam**: the GitHub workflow YAML and the local skill never call Claude directly. They call `./.agent/runners/dev-runner` and pass a task ID. v1's runner is ~30 lines of bash that makes a single Claude call. v2 replaces that one file with a Python loop that runs tests, feeds failures back, and iterates — without changing the workflow, the skill, or the output contract.

## Why Codespaces-as-runner (not vanilla Actions)

Vanilla GitHub-hosted Actions runners are stateless: every dispatch pays a 30–60s VM provision tax plus repo bootstrap (deps install, Docker pulls, etc.). For an iterative dev loop that re-runs tests dozens of times, that tax dominates wall-clock time.

A Codespace registered as a self-hosted runner stays warm between dispatches: `node_modules` survives, test caches stay hot, prebuilds make cold-start ~10s. Cost is bounded and visible in GitHub billing (storage ~$1–2/Codespace/month idle + compute when running).

Trade accepted: one Codespace runs one job at a time. Parallel task dev requires a runner pool — out of scope for v1.

## Components

### Repo layout

```
.agent/
  tasks/T-123.add-foo.yaml
  prompts/
    dev-prompt.global.md          # universal: conventions, output contract
    dev-prompt.T-123.md           # per-task, written by Analysis Agent (optional)
  runners/
    dev-runner                    # v1: bash. v2: python loop. Same entrypoint.
  scratch/                        # gitignored, runner outputs land here
.devcontainer/
  devcontainer.json
  setup-runner.sh                 # registers Codespace as self-hosted runner
.github/workflows/
  dev-loop.yml
```

The `/cloud-dev` skill lives at `~/.claude/skills/cloud-dev.md` (user-global), not in the repo — it's bound to the architecture pattern, not to any project's content, so a single copy serves every project that adopts this scaffold.

### `.devcontainer/devcontainer.json`

```json
{
  "name": "agent-runner",
  "image": "mcr.microsoft.com/devcontainers/universal:2",
  "features": {
    "ghcr.io/devcontainers/features/github-cli:1": {},
    "ghcr.io/anthropics/devcontainer-features/claude-code:1": {}
  },
  "secrets": {
    "ANTHROPIC_API_KEY": { "description": "Claude API key" },
    "RUNNER_REG_PAT":    { "description": "PAT with repo scope, for runner registration" }
  },
  "postCreateCommand": "bash .devcontainer/setup-runner.sh",
  "postStartCommand":  "bash .devcontainer/setup-runner.sh",
  "hostRequirements": { "cpus": 4, "memory": "8gb", "storage": "32gb" }
}
```

`setup-runner.sh` is idempotent: fetches a fresh registration token via the GitHub API, runs `./config.sh` with label `agent-runner`, starts `./run.sh &`. Re-runs cleanly on resume.

Prebuilds enabled on `main` so cold spin is ~10s.

### `.github/workflows/dev-loop.yml`

```yaml
name: dev-loop
on:
  workflow_dispatch:
    inputs:
      task_id:  { required: true,  type: string }
      branch:   { required: false, type: string }

jobs:
  dev:
    runs-on: [self-hosted, agent-runner]
    timeout-minutes: 360
    permissions: { contents: write, pull-requests: write }
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ inputs.branch || format('agent/{0}', inputs.task_id) }}
      - name: Run dev runner
        env:
          ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
          TASK_ID: ${{ inputs.task_id }}
        run: ./.agent/runners/dev-runner "$TASK_ID"
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: dev-report-${{ inputs.task_id }}
          path: .agent/scratch/
      - name: Open/update PR
        if: success()
        env: { GH_TOKEN: ${{ github.token }} }
        run: |
          gh pr create --fill --draft --label agent-dev 2>/dev/null \
            || gh pr edit --add-label agent-dev
```

This file is **frozen v1** — does not change when v2 lands.

### `.agent/runners/dev-runner` (v1, bash)

```bash
#!/usr/bin/env bash
set -euo pipefail
TASK_ID="$1"
TASK_FILE=$(ls .agent/tasks/${TASK_ID}.*.yaml | head -1)

PROMPT=$(cat .agent/prompts/dev-prompt.global.md)
[[ -f .agent/prompts/dev-prompt.${TASK_ID}.md ]] && \
  PROMPT+=$'\n\n'"$(cat .agent/prompts/dev-prompt.${TASK_ID}.md)"
PROMPT+=$'\n\n## Task\n'"$(cat "$TASK_FILE")"

mkdir -p .agent/scratch
claude -p "$PROMPT" --max-turns 50 \
  --output-format stream-json \
  > .agent/scratch/dev-runner.log

{
  echo "# Dev report — $TASK_ID"
  echo "## Files changed"; git diff --stat HEAD
  echo "## Tests"; (npm test 2>&1 || true) | tail -50
} > .agent/scratch/dev-report.md

git add -A
git -c user.name=agent -c user.email=agent@local commit -m "agent: $TASK_ID" || true
git push origin HEAD
```

### Prompt assembly

- `dev-prompt.global.md` — owned by the project. Conventions, forbidden paths, test/lint commands, output contract.
- `dev-prompt.<TASK_ID>.md` — owned by the Analysis Agent, optional. Per-task guidance the architect wants the Dev Agent to see ("don't refactor the rate-limiter's public API"; "use existing retry helper").
- Task YAML — appended last, contains the approved design.

This split is the architect's tuning knob: they shape what the Dev Agent sees per task without bloating the YAML schema.

### `/cloud-dev` skill (user-global)

1. Read `.agent/tasks/<TASK_ID>.*.yaml`. Refuse if `state != design_approved`.
2. Create or fast-forward branch `agent/<TASK_ID>` off `main`, push.
3. Wake the Codespace: `gh api -X POST /user/codespaces/$CODESPACE_NAME/start`, poll status until `Available` (skip if already running).
4. `gh workflow run dev-loop.yml -f task_id=<TASK_ID>`.
5. Append `audit.history` entry, transition to `dev_in_progress`, write `.agent/.status`.
6. Return the workflow run URL.

### Review Agent handoff

PR opens labeled `agent-dev`. Local Review Agent (or a `/review-agent-dev` skill):

- Pulls the `dev-report` artifact + PR diff.
- Runs the standard Review prompt.
- **Pass** → transition task to `uat_passed`, hand to human.
- **Fail** → append findings to `.agent/prompts/dev-prompt.<TASK_ID>.md`, re-dispatch on the same branch. Codespace picks it up warm.

This re-dispatch loop is the **outer iteration** until v2's in-runner test loop is built.

## v1 → v2 evolution

v2 replaces exactly one file: `.agent/runners/dev-runner`.

```
v1 (bash, ~30 lines):
  build prompt → claude -p → commit → push

v2 (python, ~few hundred lines):
  for iteration in range(MAX_ITERATIONS):
    plan = claude.plan(prompt + last_test_output)
    claude.apply_edits(plan)
    result = run_tests()
    if result.passed: break
    prompt += result.failures
  write dev-report.md with iteration trace
  commit + push
```

The seam holds because:
- Workflow YAML calls `./.agent/runners/dev-runner <task_id>`. Unchanged.
- Output contract is the same: commits on the branch + `dev-report.md` in `.agent/scratch/`.
- Local skill and Review Agent are unaffected.

## Open decisions

1. ~~**Runner registration token storage.**~~ **Resolved**: fine-grained PAT stored as Codespace secret `RUNNER_REG_PAT`, scoped to this repo with `Administration: Read & Write`. Migration to GitHub App is a single-file change (`setup-runner.sh`); triggers to switch — second user, second repo, security review, or PAT-rotation fatigue.
2. ~~**Branch policy on re-dispatch.**~~ **Resolved**: same `agent/<TASK_ID>` branch, additional commits per re-dispatch, PR squash-merges to a single clean commit on main. Force-push to clean up mid-flight is forbidden (preserves the iteration log). Iteration history lives in PR commit log (until merge), Actions run logs (~90d), and per-run `dev-report.md` artifacts. Trigger to switch to `attempt-N` branches: regular need to compare attempts forensically (e.g., A/B prompt experiments).
3. ~~**Keep-alive strategy.**~~ **Resolved**: wake-then-dispatch from the local skill. Actions has no auto-wake — a queued job with no online runner just waits. The `/cloud-dev` skill calls `POST /user/codespaces/{name}/start`, polls until `Available`, then fires `workflow run`. ~30s cold overhead, near-zero if already warm. Rejected: bumping idle timeout (wastes compute), external heartbeat (overkill). Trigger to add heartbeat: scheduled/unattended dispatches.
4. ~~**Concurrency.**~~ **Resolved**: serial. One Codespace, one job; concurrent dispatches queue in Actions. Acceptable because tasks are minutes long and serial order matches a single-developer mental model. Upgrade path: register N Codespaces under the `agent-runner` label; Actions distributes. Trigger to switch: 3+ tasks regularly queued, task durations creeping past ~30min, or multiple humans driving the workflow.

## Non-goals (v1)

- Long-lived agent that watches a queue between dispatches. (That's a service, not Actions.)
- In-runner test loop. (v2.)
- Cross-task parallelism. (Runner pool.)
- Agent writing back to `.agent/tasks/*.yaml`. Task YAML is owned by the local workflow; the runner is read-only on it.
- Anything that requires the Dev Agent to ask clarifying questions. The design must be airtight before dispatch — that's what the Analysis phase is for.

## Out of scope considerations to flag later

- SAST / security scanning in the dev-loop workflow (currently Review Agent's job locally).
- Cost telemetry (per-task Claude spend, Codespace minutes).
- Multi-repo dispatch (one Codespace per repo for now).
