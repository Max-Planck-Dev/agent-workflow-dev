# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Multi-agent Agile workflow: 10 specialized agents collaborate to build software projects. The primary goal is **observability** — every agent handoff is logged to `logs/agent-workflow.log` so the user can trace the full chain of responsibility. The user provides their project idea during `/maxPlanck-kickoff` (or `/maxPlanck-feeling-lucky`), and the agents take it from there.

**Tech stack (built by agents):** Determined at design time by the Architect agent. Detects existing project stack, respects user preferences stated in the PRD, falls back to defaults defined in `.claude/maxPlanck-default-stack.md` when nothing else is specified.

## Architecture

Agents communicate through files, not direct messages. Each agent reads artifacts from `docs/` produced by earlier phases and writes its own outputs.

```
Product Owner → UX Designer → Architect → Developer → Code Reviewer → Security → DevOps → QA Tester → Scrum Master
                                                                                              (release-cadence) → Release Manager
```

| Agent | Writes To |
|-------|-----------|
| `maxPlanck-product-owner` | `docs/prd.md`, `docs/stories/`, `docs/sprints/.current-sprint` |
| `maxPlanck-ux-designer` | `docs/ux/` |
| `maxPlanck-architect` | `docs/architecture.md` |
| `maxPlanck-design-reviewer` (profile switch `design-review`) | `docs/sprints/sprint-NN/design-review.md` (through `.claude/bin/maxPlanck-reviews.py`) |
| `maxPlanck-tech-lead` (profile switch `plan`) | `docs/sprints/sprint-NN/dev-plan.md`, `docs/sprints/sprint-NN/plans/` |
| `maxPlanck-plan-reviewer` (profile switch `plan-review`) | `docs/sprints/sprint-NN/plan-reviews/` (through `.claude/bin/maxPlanck-reviews.py`) |
| `maxPlanck-developer` | Component paths per the `## Components` table in `docs/architecture.md` |
| `maxPlanck-code-reviewer` | `docs/sprints/sprint-NN/reviews/` (through `.claude/bin/maxPlanck-code-review.py`) |
| `maxPlanck-security` | `docs/sprints/sprint-NN/security-report.md` |
| `maxPlanck-devops` | The infra component's path and each component's CI workflow (both per `docs/architecture.md`), `docs/devops/` |
| `maxPlanck-qa-tester` | test files within component paths, `docs/sprints/sprint-NN/test-plans/` |
| `maxPlanck-scrum-master` | `docs/sprints/sprint-NN/sprint-summary.md`, `docs/sprints/sprint-NN/platform-proposals.md` |
| `maxPlanck-release-manager` | `docs/reports/<date>/` |

**File ownership is strict** — agents must only write to their designated directories. Exceptions, both explicit and narrow: (1) `logs/agent-workflow.log` — all agents append to it; (2) the Scrum Master updates the single `**Status:**` line in `docs/stories/story-NNN.md` files.

For the documents under `docs/`, a **write guard** holds agents to this: a `PreToolUse` hook on `Write` and `Edit` (the `GUARD` event of `.claude/hooks/log-agent-lifecycle.sh`) refuses a workflow agent's write to a workflow document another agent owns, and refuses a `Write` over a living document that already exists — living documents are changed with `Edit`, so a section is never lost to a regenerated file. Each refusal is recorded in `logs/pipeline-events.jsonl`. It judges only workflow agents and only the workflow's own folders under `docs/`; the main session, source code and writes made through Bash are outside it.

## Living Documents vs. Sprint Artifacts

Knowledge must compound across cycles — nothing is regenerated from scratch.

**Living documents** (fixed paths, updated in place, with append-only history):

- `docs/prd.md` — ends with a `## Change Log` table (`| Date | Sprint | Change |`); every edit appends an entry
- `docs/architecture.md` — same Change Log rule; once a design review has run, it also carries an append-only `## Design Review Log` (one row per proposal, written by the Architect)
- `docs/stories/story-NNN.md` — sequential numbering continues forever; changes append a `## History` entry, never silently rewrite
- `docs/ux/story-NNN-design.md` — redesigns append a `## Revision <date>` section
- `docs/ux/design-system.md` — present when the PRD's `## Design System` source is `new` or `existing` (profile switch `design-system`); changes append a `## Revision <date>` section
- `docs/devops/deployment.md` and each component's CI workflow — updated incrementally, never regenerated (same rule as the infrastructure code)

**Sprint-scoped artifacts** (point-in-time, one folder per cycle, prior folders never modified):

```
docs/sprints/sprint-NN/
├── design-review.md         (profile switch design-review; one section per round)
├── dev-plan.md              (profile switch plan; the story order — no tasks)
├── .current-story           (profile switch story-loop; the story being planned, built or reviewed right now)
├── plans/story-NNN-plan.md  (profile switch plan; that story's tasks, ending with its ## Plan Review Log)
├── plan-reviews/story-NNN-plan-review.md  (profile switch plan-review; one section per round)
├── reviews/story-NNN-review.md
├── integration-gate.md      (profile switch integration-gate; one ## Attempt per gate run, written by the orchestrator's helper)
├── test-plans/story-NNN-tests.md
├── security-report.md
├── sprint-summary.md
├── platform-proposals.md
└── pipeline-state.json        (orchestrator state, feeling-lucky only)
```

The current sprint number lives in `docs/sprints/.current-sprint` (two digits). `/maxPlanck-kickoff` increments it when the prior sprint's summary exists; every other skill reads it (creating it with `01` if missing). ISR IDs in security reports are stable across the whole project: unresolved ISRs carry forward with their original IDs, new ones continue the sequence.

**Release reports** (`docs/reports/<YYYY-MM-DD>/`) are release-cadence: produced by `/maxPlanck-report` when the human decides to ship, never overwritten (same-day reruns get a `-2` suffix).

## Skills (Slash Commands)

**Step-by-step:** `/maxPlanck-kickoff` → `/maxPlanck-ux` → `/maxPlanck-design` → `/maxPlanck-develop` → `/maxPlanck-review` → `/maxPlanck-audit` → `/maxPlanck-infra` → `/maxPlanck-test` → `/maxPlanck-sprint`

Skills are phase-named; agents are role-named, and the two sets must never collide. The security phase skill is `/maxPlanck-audit` (bound to the `maxPlanck-security` agent) and the infrastructure phase skill is `/maxPlanck-infra` (bound to the `maxPlanck-devops` agent).

**Optional phases (profile switches):** `/maxPlanck-design-review` (switch `design-review`, bound to `maxPlanck-design-reviewer`) — an independent review of `docs/architecture.md` before any code; `bin/review_rounds.py` (installed as `.claude/bin/maxPlanck-reviews.py`) does the filing, so round numbers, stable `DR-NN-n` proposal IDs, open proposals and the verdict are computed by that script, never by an agent. The Architect rules on every proposal in the doc's `## Design Review Log`. `/maxPlanck-plan` (switch `plan`, bound to `maxPlanck-tech-lead`) — development plans before code: a per-sprint story order in `dev-plan.md` and one plan per story under `plans/`, which the Developer then follows; `maxPlanck-plan all` plans every story in scope, `maxPlanck-plan story-NNN` one. `/maxPlanck-plan-review story-NNN` (switch `plan-review`, needs `plan`, bound to `maxPlanck-plan-reviewer`) — the same review mechanism for one story's plan (`review_rounds.py --kind plan`, IDs `PR-NN-SSS-n`, the Tech Lead rules in the plan's `## Plan Review Log`); a second round only after a CRITICAL or HIGH proposal, never a third. The `story-loop` switch (needs `plan`) makes plan → plan review → develop → review run **one story at a time**, in the Tech Lead's `## Story Order`: every invocation names its story, routing lines carry it (`Phase review (story-003) finished → routing to plan (story-004)`), `.current-story` serves manual runs, and audit or QA failures become sprint-level fix passes (`develop all` → `review all`). The `integration-gate` switch replaces per-story full builds with quick checks: the Architect records `Check` and `Test (focused)` lines per component, the Developer runs those after each story and logs one `VERDICT` line per component (the orchestrator routes on them), and the orchestrator runs `bin/integration_gate.py` (installed as `.claude/bin/maxPlanck-gate.py`) once before the audit to build every component, writing `integration-gate.md`; `gate` is a phase in the order with no agent. The code review always goes through `bin/code_review.py` (installed as `.claude/bin/maxPlanck-code-review.py`), which derives each story's verdict from the findings and writes the reports; with the `codex` switch on it asks Codex first, staging the in-scope code (never credentials, binaries, what git ignores, symlinked files or anything under `### Excluded Paths`, and naming the files it left out) and the docs, with Claude as the fallback. The `parallel` switch runs the two phases that do not depend on each other — infra and test — at the same time after a clear audit: the helper names them on its `LANES=` line, `/maxPlanck-feeling-lucky` starts both agents in one message and joins them before the sprint review, and its routing line into them names both (`Phase audit finished → routing to infra + test`). It adds no agent and no phase, nothing else ever runs in parallel, and it is the one switch that is on in the `default` profile (`/maxPlanck-config set parallel=off` runs the two in a row again; so does a plugin install, which has no helper).

**Full auto:** `/maxPlanck-feeling-lucky` — runs the entire pipeline above in one command, no manual triggering between phases.

**Adopting an existing project:** `/maxPlanck-adopt` — for a codebase not started with this workflow (source code exists, no `docs/prd.md`): reverse-engineers the founding docs as-built (PRD with a Current Capabilities inventory, architecture doc with a Known Deviations & Debt section, adoption-baseline sprint-01 summary). Run this before any phase skill on a brownfield project; `setup.sh` detects the situation and recommends it at install time.

**Change requests:** `/maxPlanck-change "<description>"` — runs a post-cycle change through the team (docs updated first, then implement → review → test), so manual asks never drift out of the documented state.

**Working a Trello column:** `/maxPlanck-work-column [column] [count | card-ref ...]` — for a project managed on a Trello board: reads a column's cards in full, groups them by root cause, runs the batch through `/maxPlanck-change` or `/maxPlanck-feeling-lucky` (it chooses, and says which), re-runs each component's build, tests and start itself against a baseline taken before the run, sends the findings that need no answer through fix rounds of `/maxPlanck-change` (three at most), creates a card only for a finding that needs an answer, moves the finished cards to the review column and comments one status paragraph on every card it considered. It adds no phase and no agent. The board and its column names live in `.claude/maxPlanck-trello.json`, written only by `--setup <board URL>`; that file is the project's consent to post to Trello, and without it the skill does nothing. `--plan` moves nothing, `--review` pauses on the drafted prompt, `--pr` is the say-so to commit, push and open a pull request for that cycle — otherwise it never commits.

**Configuration:** `/maxPlanck-config` — shows or changes the project's **profile** (`.claude/maxPlanck-config.json`: a named preset of feature switches and agent models, plus overrides). `default` is this document's pipeline exactly; other profiles turn optional phases on. Orchestrators read the switches once at run start (`python3 .claude/bin/maxPlanck-config.py features`, every switch off when the helper is absent) and the SessionStart hook `apply-workflow-config.sh` writes the models into the agent files. Unbound like the orchestrators, but it is neither a phase nor an orchestrator and never writes to `logs/agent-workflow.log`.

**Contributing to the workflow itself:** `/maxPlanck-proposal "<idea>"` or `--from-pr <N>` — repo-only (a `.repo-only` marker in its directory keeps `setup.sh` and the plugin from shipping it): assesses the idea against `CONTRIBUTING.md`, implements the compliant shape with tests on a `proposal/*` branch, and opens the PR with `gh`.

**Release:** `/maxPlanck-report` — the Release Manager produces the 4-report handoff pack (internal release report, client release report, blog-style release note, QA checklist) in Markdown + HTML.

Each phase skill runs in a forked subagent context (`context: fork`) bound to its specific agent. The four **orchestrator** skills (`feeling-lucky`, `adopt`, `change`, `work-column`) intentionally have no fork/agent binding — they must run in the main context to invoke the other skills, and they log as `Agent: orchestrator` (a pseudo-agent name reserved for orchestrators). See `.claude/skills/*/SKILL.md` for details.

## Multi-Component Projects

A project may be one folder or several independently-buildable **components**, each possibly its own git repository, and some sibling folders may not belong to the product at all. The Architect records this in `docs/architecture.md`:

- **`## Components`** — one row per in-scope component: `ID`, `Path`, `Kind` (`app` / `service` / `library` / `infra`), `Git repo`, `CI workflow`, `Stack`. Presence in this table *is* what makes a path in scope. Every project has exactly one `infra` component; DevOps writes there, so the infrastructure location is explicit rather than assumed.
- **`### Excluded Paths`** — sibling folders that are present but not part of this product. Agents must never read, scan, modify, test, or document anything under them. This matters most for the Security Reviewer and the Release Manager, where a leak would put unrelated code into a report.

Rules that follow from it:

- Commands run from the component's own directory, using that component's `## Build & Run Commands` subsection. Never substitute a different installer — `npm ci` and `npm install` are not interchangeable.
- The project root need not itself be a git repository; the components carry the repositories. Every git call is guarded (`git -C <path> rev-parse --is-inside-work-tree`) and a non-repo path is skipped, never an error.
- Discovery is **depth-1 inside the project root** — it never recurses, which is what stops a nested project's own sub-folders from being mistaken for components. A component *outside* the project root is supported, but only when a human declares it; it is never auto-discovered. `docs/` and `logs/` always live at the project root.
- Classification is proposed by the scan and **confirmed by the human**, once, at design or adoption time. The doc is the answer from then on.

**Compatibility:** if `docs/architecture.md` has no `## Components` section, treat the whole project root as a single component with ID `app`, path `.`, using `## Project Structure` and `## Build & Run Commands` as they are today.

## Logging

All agents must log to `logs/agent-workflow.log` using this format:

```
[YYYY-MM-DD HH:MM:SS] <ACTION> | Agent: <full agent name, e.g. maxPlanck-developer> | <what was done> | Output: <repo-relative file path>
```

The `<ACTION>` vocabulary is fixed: `START`, `STOP` (hooks only), `ACTION` (default), `DECISION`, `VERDICT`, `PROGRESS`, `PIPELINE` (orchestrators only). Agent names are always the full `maxPlanck-*` name (or `orchestrator`). Output paths are always repo-relative.

`PROGRESS` is how an agent reports how far along it is, so the pipeline dashboard can show it while a phase runs for a long time:

```
[YYYY-MM-DD HH:MM:SS] PROGRESS | Agent: maxPlanck-developer | <n>/<total> | <what is being done now>
```

Log `0/<total>` right after reading the inputs (that is the plan), then `<n>/<total>` after each step. Keep `<total>` stable within a phase; if the plan changes, restate it with the new total. The `| Output:` segment is optional here.

Two layers:

1. **Lifecycle hooks** (automatic `START`/`STOP`): `.claude/settings.json` wires `SubagentStart`/`SubagentStop` to `.claude/hooks/log-agent-lifecycle.sh`, which hands the payload to `pipeline-events.py`. It extracts the agent name from the payload's `agent_type` field (on STOP, where the payload lacks it, from a stamp written at START or the subagent's transcript metadata), and additionally records machine-readable events in `logs/pipeline-events.jsonl`. That file and `logs/.pipeline/` are hook-owned: agents never read or write them.
2. **Semantic logging**: agents log decisions inline via Bash echo, per the Logging section in each agent definition.

**Pipeline dashboard**: `bin/pipeline_dashboard.py` (installed into projects as `.claude/bin/maxPlanck-dashboard.py`) renders the running pipeline from the log: phase bar, re-run counts, current agent with its `PROGRESS`, and a tool-call heartbeat from the subagent transcript. Inside herdr it opens itself as a side pane on the first workflow agent of a run; see README.

A third hook, `check-workflow-version.sh` on `SessionStart`, compares the installed workflow commit (`.claude/maxPlanck-workflow-version.json`, written by `setup.sh`) against the source repo at most once a week and surfaces an update hint when behind. It is a silent no-op in this repo itself and in plugin installs.

This repo is also a Claude Code plugin: `.claude-plugin/plugin.json` points `skills`/`agents`/`hooks` at the `.claude/` directories, so the same files serve script installs, plugin installs, and local development. It is also a herdr plugin: `herdr-plugin.toml` declares the dashboard pane (`bin/pipeline_dashboard.py`) and its open/close/toggle actions (`herdr/dashboard.sh`). `setup.sh --prefix <name>` produces a rebranded install (all `maxPlanck` names rewritten); rebranded installs update by re-running the installer with the same prefix.

The log grows without bound — readers (Scrum Master, orchestrators) read only the current sprint's slice, not the whole file.

## Build & Test Commands

Application code is created by agents during `/maxPlanck-develop`. Build and test commands depend on the tech stack chosen by the Architect — see the Build & Run Commands section in `docs/architecture.md`. In a multi-component project these are **per component**, as `###` subsections, and every command runs from the component's own directory.

**When the default stack is used (see `.claude/maxPlanck-default-stack.md`):**

- **Frontend:** `cd frontend && npm install && npm run dev` (dev server), `npm run build` (build)
- **Backend:** `cd backend && npm install && npm run start:dev` (dev server), `npm run build` (build)
- **Frontend tests:** `cd frontend && npx vitest`
- **Backend tests:** `cd backend && npx jest`

## Definition of Done Per Phase

- **Adopt** (brownfield only): `docs/prd.md` as-built with a Current Capabilities inventory and adoption Change Log entry, `docs/architecture.md` as-built with verified build/run commands and a Known Deviations & Debt section, `docs/sprints/.current-sprint` at `01`, adoption-baseline sprint summary
- **Kickoff:** `docs/prd.md` with a Change Log entry for the current sprint + at least 3 prioritized stories with testable acceptance criteria + `docs/sprints/.current-sprint` correct; with the `design-system` switch on, a new PRD also carries a `## Design System` section resolved without asking (an existing reference, answers in the arguments, or `Designer's call`)
- **UX:** Design files (or this-sprint revisions) in `docs/ux/` for P0/P1 stories (wireframes, component specs, interaction patterns); `docs/ux/design-system.md` written or revised first when the PRD's design system source is `new` or `existing`
- **Design:** `docs/architecture.md` with the Components table (+ Excluded Paths), data models, API endpoints, folder structure, scaffolding commands, and a Change Log entry for the current sprint; every open design review proposal ruled on in `## Design Review Log`
- **Design Review** (switch `design-review`): `docs/sprints/sprint-NN/design-review.md` with a `## Round` section per run naming its reviewer, proposals under stable `DR-NN-n` IDs, an Open Proposals list, and an APPROVED/CHANGES PROPOSED/UNAVAILABLE verdict
- **Plan** (switch `plan`): `docs/sprints/sprint-NN/dev-plan.md` with a `## Story Order`, and `plans/story-NNN-plan.md` per story with `## Implementation Order`, a `## Tasks` table covering every acceptance criterion, and per-component verification commands
- **Plan Review** (switch `plan-review`): `docs/sprints/sprint-NN/plan-reviews/story-NNN-plan-review.md` per reviewed story with a `## Round` section per run naming its reviewer, proposals under stable `PR-NN-SSS-n` IDs, and an APPROVED/CHANGES PROPOSED/UNAVAILABLE verdict; every proposal ruled on in that plan's `## Plan Review Log`
- **Develop:** Code in the component paths specified by the architecture doc that compiles and follows the architecture doc exactly (and the sprint's development plans, when the `plan` switch is on); all critical feedback from this sprint's reviews/security/test reports addressed
- **Review:** Reports in `docs/sprints/sprint-NN/reviews/` written by the review helper, naming the reviewer, with severity-categorized findings and an APPROVED/NEEDS CHANGES verdict derived from them
- **Gate** (switch `integration-gate`): `docs/sprints/sprint-NN/integration-gate.md` with an `## Attempt` section per run and a PASS/FAIL verdict; every non-infra component built once from its own directory
- **Security:** Security report in `docs/sprints/sprint-NN/security-report.md` with OWASP-mapped findings, ISR table (carried + new, stable IDs), and CLEAR/WARNINGS/CRITICAL FINDINGS verdict
- **DevOps:** Terraform in the infra component's path, CI/CD in each component's CI workflow (both resolved from `docs/architecture.md`), deployment doc in `docs/devops/deployment.md` with ISR compliance mapping covering the current sprint's ISRs and READY/BLOCKED verdict
- **Test:** Test files covering all acceptance criteria, executed with results in `docs/sprints/sprint-NN/test-plans/`
- **Sprint:** `docs/sprints/sprint-NN/sprint-summary.md` with artifact inventory, story statuses updated, Bugs section, Undocumented Changes section (commits that bypassed the workflow, from the git-log vs activity-log cross-check), Blockers section listing every unresolved failure verdict, and next-step recommendations; `platform-proposals.md` with carried-over + new proposals
- **Work column** (Trello projects only): every card in the doing column was attempted and every card in the review column passed the skill's own build, test and start checks; no fixable finding left open short of three fix rounds; exactly one status paragraph commented on every card considered; nothing committed without `--pr`
- **Report:** 8 files (4 reports × Markdown + HTML) in a new dated folder under `docs/reports/`, correct per-audience branding, open items surfaced

## Contributing

`CONTRIBUTING.md` at the repo root is the maintainer's manifesto for changes to this workflow, and `AGENTS.md` restates it for AI coding tools. The rules that matter most when working here: the pipeline is complete and gains no phases, agents or helper scripts unless the maintainer asked for them; `/maxPlanck-feeling-lucky` never stops to ask the user anything; project data never leaves the machine by default; one change per PR against `master`; no plans, transcripts or scratch files committed; no duplicated helper code between skills; commits and PR descriptions carry no AI attribution; the test suite passes and new behaviour has tests.
