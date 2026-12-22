#!/usr/bin/env bash
set -euo pipefail

# ─────────────────────────────────────────────────────────
# MaxPlanck Agent Workflow Installer
#
# Adds the agent team into any project's .claude/ directory.
# Safe to run on projects that already have their own agents, skills,
# and settings — everything is namespaced with the chosen prefix and merged.
#
# Usage (from your project root):
#
#   d=$(mktemp -d) \
#     && git clone https://github.com/Max-Planck-Dev/agent-workflow-dev.git "$d" \
#     && bash "$d/setup.sh" .; rm -rf "$d"
#
# Options:
#   --prefix <name>   Rebrand the agent team: every "maxPlanck" in file
#                     names, skill/agent names, and content becomes <name>
#                     (e.g. --prefix acme gives you /acme-kickoff etc.).
#                     Letters, digits, and dashes; must start with a letter.
#
# Updating: re-run the exact same install command (same --prefix if you
# used one). The installer overwrites the workflow's own files, removes
# renamed/legacy leftovers, and leaves everything else alone. A weekly
# SessionStart check tells you when the source repo has moved ahead.
#
# What it does:
#   1. Copies prefixed agent and skill files into .claude/
#   2. Copies shared config: <prefix>-default-stack.md, hooks/, the
#      pipeline dashboard (.claude/bin/), and CLAUDE.md (only if absent)
#   3. Merges lifecycle + update-check hooks into existing settings.json
#      (and removes the legacy broken $CLAUDE_AGENT_NAME hooks)
#   4. Creates docs/ and logs/ directories agents write to
#   5. Adds log files, dashboard state and Terraform state to .gitignore
#   6. Writes .claude/<prefix>-workflow-version.json (source repo + commit)
#      so the update check knows what you have
#
# Live dashboard: `python3 .claude/bin/<prefix>-dashboard.py` from the
# project root shows the running pipeline. herdr users link the source repo
# once (`herdr plugin link /path/to/this/repo`); nothing herdr-specific is
# copied per project — the hook opens the pane for whichever project is
# running, and the pane reads that project's logs/.
#
# What it does NOT touch:
#   - Your existing agents, skills, or an existing CLAUDE.md
#   - Any source code or dependencies
# ─────────────────────────────────────────────────────────

SRC_PREFIX="maxPlanck"
PREFIX="$SRC_PREFIX"
PROFILE=""
TARGET="."

BOLD='\033[1m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${BOLD}$1${NC}"; }
ok()    { echo -e "${GREEN}✓${NC} $1"; }
warn()  { echo -e "${YELLOW}!${NC} $1"; }
fail()  { echo -e "${RED}✗${NC} $1"; exit 1; }

# ── Parse arguments ──────────────────────────────────────

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix)
      [ $# -ge 2 ] || fail "--prefix requires a value"
      PREFIX="$2"
      shift 2
      ;;
    --prefix=*)
      PREFIX="${1#--prefix=}"
      shift
      ;;
    --profile)
      [ $# -ge 2 ] || fail "--profile requires a value"
      PROFILE="$2"
      shift 2
      ;;
    --profile=*)
      PROFILE="${1#--profile=}"
      shift
      ;;
    -*)
      fail "Unknown option: $1"
      ;;
    *)
      TARGET="$1"
      shift
      ;;
  esac
done

if ! [[ "$PREFIX" =~ ^[A-Za-z][A-Za-z0-9-]*$ ]]; then
  fail "Invalid prefix '$PREFIX' — use letters, digits, and dashes, starting with a letter."
fi

# ── Locate source .claude/ ───────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ ! -d "$SCRIPT_DIR/.claude" ]; then
  fail "Cannot find .claude/ directory next to this script ($SCRIPT_DIR). Is the repo intact?"
fi

# A profile is a named preset of feature switches and agent models (see
# bin/workflow_config.py). Validate the name before touching anything.
if [ -n "$PROFILE" ] && ! python3 "$SCRIPT_DIR/bin/workflow_config.py" profiles | grep -qx -- "$PROFILE"; then
  fail "Unknown profile '$PROFILE'. Known: $(python3 "$SCRIPT_DIR/bin/workflow_config.py" profiles | tr '\n' ' ')"
fi

# Record where this install came from, for the update check.
SRC_COMMIT="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
SRC_URL="$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null || echo 'git@github.com:Max-Planck-Dev/agent-workflow-dev.git')"

# ── Determine target directory ───────────────────────────

if [ ! -d "$TARGET" ]; then
  fail "Target directory '$TARGET' does not exist."
fi

TARGET="$(cd "$TARGET" && pwd)"

if [ "$TARGET" = "$SCRIPT_DIR" ]; then
  fail "Target is the same as the agent-workflow repo. Run this from your project directory instead."
fi

cd "$TARGET"

# A project root that is not itself a repository is a legitimate shape: the
# components underneath it can carry the repositories. Only prompt when
# nothing anywhere is version controlled.
COMPONENT_REPOS=()
for d in */; do
  [ -d "${d}.git" ] && COMPONENT_REPOS+=("${d%/}")
done

if [ ! -d ".git" ]; then
  if [ ${#COMPONENT_REPOS[@]} -gt 0 ]; then
    warn "Project root is not a git repository, but ${#COMPONENT_REPOS[@]} component repositories were found (${COMPONENT_REPOS[*]}) — this is supported."
  else
    warn "Not a git repository, and no component repositories found underneath."
    warn "The agent workflow expects version-controlled code somewhere in the project."
    if [ -t 0 ]; then
      read -rp "Continue anyway? (y/N) " answer
      [[ "$answer" =~ ^[Yy]$ ]] || exit 0
    else
      warn "Non-interactive install — continuing anyway."
    fi
  fi
fi

# ── Detect brownfield project (existing code, no founding docs) ──

# A project with source code but no docs/prd.md needs the adopt skill first:
# the founding docs must describe what exists before the phase skills can
# judge code against them.
# Components may be the project root itself or any of its direct children, so
# the scan is depth-1. It never recurses: a nested project's own sub-folders
# are not components of this one.
MANIFESTS="package.json pyproject.toml Cargo.toml go.mod pom.xml build.gradle Gemfile composer.json mix.exs"
SKIP_DIRS="docs logs node_modules dist build out target vendor coverage tmp"

has_manifest() {
  local dir="$1" cfg
  for cfg in $MANIFESTS; do
    [ -f "$dir/$cfg" ] && return 0
  done
  # Terraform, Helm and Compose roots count too
  compgen -G "$dir"/*.tf >/dev/null 2>&1 && return 0
  [ -f "$dir/Chart.yaml" ] && return 0
  [ -f "$dir/docker-compose.yml" ] && return 0
  return 1
}

BROWNFIELD=0
COMPONENTS=()
if [ ! -f "docs/prd.md" ]; then
  has_manifest "." && { BROWNFIELD=1; COMPONENTS+=("."); }

  for d in */; do
    name="${d%/}"
    case " $SKIP_DIRS " in *" $name "*) continue ;; esac
    case "$name" in .*) continue ;; esac
    if has_manifest "$name"; then
      BROWNFIELD=1
      COMPONENTS+=("$name")
    fi
  done

  # Secondary signal for a single-folder project with no manifest at all.
  if [ "$BROWNFIELD" -eq 0 ]; then
    for dir in src app lib frontend backend; do
      if [ -d "$dir" ]; then
        BROWNFIELD=1
        break
      fi
    done
  fi
fi

# ── Rendering helpers ────────────────────────────────────

# render <src> <dst>: copy a text file, rewriting the source prefix to the
# chosen one (identity when no --prefix was given). Filenames are rewritten
# by the callers the same way.
render() {
  sed -e "s/${SRC_PREFIX}/${PREFIX}/g" "$1" > "$2"
}

# rebrand <name>: rewrite the prefix inside a file/dir name
rebrand() {
  echo "${1//${SRC_PREFIX}/${PREFIX}}"
}

# ── Install agents ───────────────────────────────────────

if [ "$PREFIX" = "$SRC_PREFIX" ]; then
  info "Installing ${PREFIX} agent workflow..."
else
  info "Installing agent workflow rebranded as '${PREFIX}'..."
fi

mkdir -p .claude/agents .claude/skills

for agent_file in "$SCRIPT_DIR"/.claude/agents/${SRC_PREFIX}-*.md; do
  [ -f "$agent_file" ] || continue
  render "$agent_file" ".claude/agents/$(rebrand "$(basename "$agent_file")")"
done

ok "Installed agents (${PREFIX}-*)"

# ── Install skills ───────────────────────────────────────

# Upgrade path: phase skills were renamed to stop colliding with agent names
# (maxPlanck-security → maxPlanck-audit, maxPlanck-devops → maxPlanck-infra).
# Remove the old skill dirs so upgraded projects don't keep both.
for legacy in "${PREFIX}-security:${PREFIX}-audit" "${PREFIX}-devops:${PREFIX}-infra"; do
  old_name="${legacy%%:*}"
  new_name="${legacy##*:}"
  if [ -d ".claude/skills/$old_name" ]; then
    rm -rf ".claude/skills/$old_name"
    warn "Removed legacy skill $old_name (renamed to $new_name)"
  fi
done

# Copy only the workflow's skill directories (won't touch existing skills).
# Every file inside travels, with the prefix rewritten in names and content.
for skill_dir in "$SCRIPT_DIR"/.claude/skills/${SRC_PREFIX}-*/; do
  [ -d "$skill_dir" ] || continue
  # A .repo-only marker means the skill improves the workflow repository
  # itself (e.g. maxPlanck-proposal) and has no meaning inside a project.
  [ -f "$skill_dir/.repo-only" ] && continue
  dst_dir=".claude/skills/$(rebrand "$(basename "$skill_dir")")"
  mkdir -p "$dst_dir"
  find "$skill_dir" -type f | while read -r f; do
    rel="${f#"$skill_dir"}"
    dst="$dst_dir/$(rebrand "$rel")"
    mkdir -p "$(dirname "$dst")"
    case "$f" in
      *.md|*.sh|*.json|*.txt|*.yml|*.yaml) render "$f" "$dst" ;;
      *) cp "$f" "$dst" ;;
    esac
  done
done

ok "Installed skills (${PREFIX}-*)"

# ── Install shared config the agents depend on ───────────

# Default tech stack — referenced by the Architect and DevOps agents.
render "$SCRIPT_DIR/.claude/${SRC_PREFIX}-default-stack.md" ".claude/${PREFIX}-default-stack.md"
ok "Installed ${PREFIX}-default-stack.md"

# Hook scripts — lifecycle logging (+ its python implementation) and the
# weekly update check.
mkdir -p .claude/hooks
for hook_script in "$SCRIPT_DIR"/.claude/hooks/*.sh "$SCRIPT_DIR"/.claude/hooks/*.py; do
  [ -f "$hook_script" ] || continue
  dst=".claude/hooks/$(rebrand "$(basename "$hook_script")")"
  render "$hook_script" "$dst"
  chmod +x "$dst"
done
ok "Installed hook scripts"

# Helper scripts — installed under .claude/bin/ so they travel with the
# workflow and update with it: the pipeline dashboard (herdr users get the
# same script through the linked plugin) and the profile/config helper.
mkdir -p .claude/bin
for pair in pipeline_dashboard:dashboard workflow_config:config review_rounds:reviews code_review:code-review integration_gate:gate; do
  render "$SCRIPT_DIR/bin/${pair%%:*}.py" ".claude/bin/${PREFIX}-${pair##*:}.py"
  chmod +x ".claude/bin/${PREFIX}-${pair##*:}.py"
done
ok "Installed ${PREFIX}-dashboard.py (python3 .claude/bin/${PREFIX}-dashboard.py)"

# Profile — .claude/<prefix>-config.json names the preset this project
# follows and records only its overrides. --profile writes that preset
# (dropping overrides, and saying so); without it an existing choice is kept
# and a new install gets `default`. The helper then writes each agent's model
# into the agent files just installed; the SessionStart hook does the same at
# every session start, so later edits need no re-install.
if [ -n "$PROFILE" ]; then
  CONFIG_OUT="$(python3 ".claude/bin/${PREFIX}-config.py" init --profile "$PROFILE")"
else
  CONFIG_OUT="$(python3 ".claude/bin/${PREFIX}-config.py" init)"
fi
echo "$CONFIG_OUT" | grep -E '^(dropped|NOTICE=)' | sed -e 's/^NOTICE=//' -e 's/^/    /' || true
if MODELS_OUT="$(python3 ".claude/bin/${PREFIX}-config.py" apply --quiet)"; then
  [ -n "$MODELS_OUT" ] && echo "$MODELS_OUT" | sed 's/^/    /'
  ok "Installed ${PREFIX}-config.py; profile $(python3 ".claude/bin/${PREFIX}-config.py" features | sed -n 's/^PROFILE=//p') (.claude/${PREFIX}-config.json)"
else
  warn "Configuration not applied — fix .claude/${PREFIX}-config.json and run: python3 .claude/bin/${PREFIX}-config.py apply"
  echo "$MODELS_OUT" | sed 's/^/    /'
fi

# Workflow conventions (ownership table, log format, Definition of Done).
# Never clobber an existing CLAUDE.md — the workflow depends on these
# conventions, so ask the user to merge manually instead.
if [ ! -f ".claude/CLAUDE.md" ]; then
  render "$SCRIPT_DIR/.claude/CLAUDE.md" ".claude/CLAUDE.md"
  ok "Installed .claude/CLAUDE.md (workflow conventions)"
else
  warn ".claude/CLAUDE.md already exists — not overwritten."
  warn "  Merge the workflow conventions from $SCRIPT_DIR/.claude/CLAUDE.md into it manually."
fi

# ── Write version stamp ──────────────────────────────────

# Read by .claude/hooks/check-workflow-version.sh (weekly SessionStart
# check) and by humans wondering what's installed. Committed on purpose:
# the whole team shares one installed version.
cat > ".claude/${PREFIX}-workflow-version.json" <<EOF
{
  "source": "$SRC_URL",
  "commit": "$SRC_COMMIT",
  "prefix": "$PREFIX",
  "installedAt": "$(date '+%Y-%m-%d')"
}
EOF
ok "Wrote ${PREFIX}-workflow-version.json (commit ${SRC_COMMIT:0:7})"

# ── Merge settings.json hooks ────────────────────────────

SETTINGS=".claude/settings.json"

merge_hooks() {
  python3 - "$SETTINGS" <<'PYEOF'
import json, sys

settings_path = sys.argv[1]

# Stable identifying keys: any hook command that calls one of our scripts
# belongs to this workflow, regardless of exact quoting. This keeps the
# merge idempotent even when the command string changes between versions.
# Legacy broken hooks from older installs ($CLAUDE_AGENT_NAME never
# existed) are removed so they don't produce agent-less log lines.
LEGACY_KEY = "$CLAUDE_AGENT_NAME"

def command_hook(script, *args, matcher=None):
    command = " ".join(['"$CLAUDE_PROJECT_DIR"/.claude/hooks/' + script, *args])
    entry = {"hooks": [{"type": "command", "command": command}]}
    if matcher:
        entry = {"matcher": matcher, **entry}
    return script, entry

workflow_hooks = {
    # The write guard: file ownership for the workflow's documents.
    "PreToolUse": [command_hook("log-agent-lifecycle.sh", "GUARD", matcher="Write|Edit")],
    "SubagentStart": [command_hook("log-agent-lifecycle.sh", "START")],
    "SubagentStop": [command_hook("log-agent-lifecycle.sh", "STOP")],
    "SessionStart": [
        command_hook("check-workflow-version.sh"),
        command_hook("apply-workflow-config.sh"),
    ],
}

try:
    with open(settings_path) as f:
        settings = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    settings = {}

if "hooks" not in settings:
    settings["hooks"] = {}

for event, wanted in workflow_hooks.items():
    entries = settings["hooks"].get(event, [])

    entries = [
        e for e in entries
        if not any(
            LEGACY_KEY in h.get("command", "") and "agent-workflow.log" in h.get("command", "")
            for h in e.get("hooks", [])
        )
    ]

    for hook_key, hook_entry in wanted:
        already_installed = any(
            hook_key in h.get("command", "")
            for e in entries
            for h in e.get("hooks", [])
        )
        if not already_installed:
            entries.append(hook_entry)

    settings["hooks"][event] = entries

# A Codex review may take up to 19 minutes; Claude Code stops a Bash call at
# 10 unless this ceiling is raised. A higher value of the project's own stays.
BASH_MAX_TIMEOUT_MS = 1200000
env = settings.setdefault("env", {})
try:
    current = int(env.get("BASH_MAX_TIMEOUT_MS", 0))
except (TypeError, ValueError):
    current = 0
if current < BASH_MAX_TIMEOUT_MS:
    env["BASH_MAX_TIMEOUT_MS"] = str(BASH_MAX_TIMEOUT_MS)

with open(settings_path, "w") as f:
    json.dump(settings, f, indent=2)
    f.write("\n")
PYEOF
}

merge_hooks
ok "Merged lifecycle + update-check hooks and the Bash timeout ceiling into settings.json"

# ── Create directory structure ───────────────────────────

# Living docs live at docs/ top level; sprint-scoped artifacts (reviews,
# test plans, security reports, summaries) go under docs/sprints/sprint-NN/,
# created by the agents. Release reports go under docs/reports/<date>/.
dirs=("docs/stories" "docs/ux" "docs/sprints" "docs/reports" "logs")
for dir in "${dirs[@]}"; do
  mkdir -p "$dir"
done
touch logs/.gitkeep

ok "Created docs/ and logs/ directories"

# ── Update .gitignore ────────────────────────────────────

# Line-by-line so a partially-present block is completed, not duplicated.
# Terraform entries matter because the DevOps agent generates infra/ code:
# state files contain plaintext secrets and must never be committed.
gitignore_lines=(
  "logs/*.log"
  "logs/*.jsonl"
  "logs/.pipeline/"
  "*.tfstate"
  "*.tfstate.*"
  ".terraform/"
  "*.tfvars"
  "!*.tfvars.example"
  ".claude/settings.local.json"
  ".claude/.${PREFIX}-last-update-check"
)

touch .gitignore
added=0
for line in "${gitignore_lines[@]}"; do
  if ! grep -qxF "$line" .gitignore 2>/dev/null; then
    if [ "$added" -eq 0 ]; then
      { echo ""; echo "# Agent workflow (logs + generated Terraform)"; } >> .gitignore
    fi
    echo "$line" >> .gitignore
    added=1
  fi
done
if [ "$added" -eq 1 ]; then
  ok "Updated .gitignore (logs + Terraform state)"
fi

# The root .gitignore is inert when the root is not a repository. Say so
# rather than silently editing other repositories' ignore files.
if [ ! -d ".git" ] && [ ${#COMPONENT_REPOS[@]} -gt 0 ]; then
  warn "Project root is not a git repository, so its .gitignore is not enforced."
  warn "  Terraform state holds plaintext secrets — add these to the .gitignore of"
  warn "  whichever component repository holds your infrastructure code:"
  warn "    *.tfstate  *.tfstate.*  .terraform/  *.tfvars  !*.tfvars.example"
fi

# Two CLAUDE.md files is intentional and additive, but surprising if unannounced.
if [ -f "CLAUDE.md" ]; then
  warn "Existing CLAUDE.md found at the project root — left untouched."
  warn "  Workflow conventions were installed separately at .claude/CLAUDE.md. Both are read."
fi

# ── Done ─────────────────────────────────────────────────

echo ""
info "Agent workflow installed! Available commands:"
echo ""
echo "  /${PREFIX}-kickoff        — Product Owner writes PRD + stories from your idea"
echo "  /${PREFIX}-ux             — UX Designer creates wireframes"
echo "  /${PREFIX}-design         — Architect creates technical design"
echo "  /${PREFIX}-design-review  — An independent reviewer checks the design (profile switch design-review)"
echo "  /${PREFIX}-plan           — Tech Lead writes the development plans (profile switch plan)"
echo "  /${PREFIX}-plan-review    — An independent reviewer checks a story's plan (profile switch plan-review)"
echo "  /${PREFIX}-develop        — Developer implements the code"
echo "  /${PREFIX}-review         — Code Reviewer checks the implementation"
echo "  /${PREFIX}-audit          — Security Reviewer audits and writes ISRs"
echo "  /${PREFIX}-infra          — DevOps creates infrastructure and CI/CD"
echo "  /${PREFIX}-test           — QA Tester writes and runs tests"
echo "  /${PREFIX}-sprint         — Scrum Master reviews everything"
echo ""
echo "  /${PREFIX}-feeling-lucky  — Runs the entire pipeline automatically"
echo "  /${PREFIX}-adopt          — Adopts an existing codebase (reverse-engineers founding docs)"
echo "  /${PREFIX}-change         — Runs a change request through the team (docs stay in sync)"
echo "  /${PREFIX}-report         — Generates the 4-report release pack (internal / client / release note / QA)"
echo "  /${PREFIX}-config         — Shows or changes the profile, feature switches and agent models"
echo ""
echo "  Profile:           .claude/${PREFIX}-config.json (python3 .claude/bin/${PREFIX}-config.py show;"
echo "                     re-run this installer with --profile <name> to switch)"
echo "  Watch a run live:  python3 .claude/bin/${PREFIX}-dashboard.py   (q to quit)"
echo "  Inside herdr the dashboard opens itself as a side pane once the"
echo "  workflow repo is linked: herdr plugin link $SCRIPT_DIR"
echo ""
if [ "$BROWNFIELD" -eq 1 ]; then
  warn "Existing project detected without founding docs (no docs/prd.md)."
  warn "The workflow needs docs that describe what already exists before any"
  warn "phase can run honestly."
  if [ ${#COMPONENTS[@]} -gt 0 ]; then
    warn "Candidate components: ${COMPONENTS[*]}"
    warn "  /${PREFIX}-adopt proposes which of these are in scope and asks you to confirm."
  fi
  echo ""
  info "To get started, open Claude Code and run: /${PREFIX}-adopt"
else
  info "To get started, open Claude Code and run: /${PREFIX}-kickoff"
fi
if [ "$PREFIX" != "$SRC_PREFIX" ]; then
  echo ""
  warn "Rebranded install: to update later, re-run this installer with the SAME"
  warn "prefix (--prefix ${PREFIX}). Hand-edits to the installed workflow files"
  warn "will be overwritten on update — customize upstream instead."
fi
