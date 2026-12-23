# dev-cleanup: remove what coding agents leave behind, but only when nothing can be lost.
#
# Worktrees under $WORKTREE_ROOT/<repo>/<name> are removed only if ALL hold:
#   - no uncommitted or untracked changes
#   - HEAD is merged: in origin/<default branch>, or the head commit of a merged PR
#     (repos without a remote: in the local main/master)
#   - nothing changed inside it (files, commits or checkouts) for $IDLE_DAYS days
#   - no running process has its working directory inside it
#   - its gitignored files are only known build output ($IGNORED_OK, $DEV_CLEANUP_EXTRA_IGNORED)
# Removal is `git worktree remove` without --force; branches are kept, so any
# removed worktree can be checked out again. Then the Docker Compose volumes
# named after the worktree are removed (Docker refuses volumes still in use).
#
# In $AGENT_FILES, a task folder untouched for $AGENT_IDLE_DAYS days loses its
# node_modules and Python virtualenvs (rebuildable); its other files stay.
#
# Anything unclear is kept and listed in the report with the reason.
# Report-only (nothing deleted) with --report, or before $DEV_CLEANUP_REPORT_ONLY_UNTIL.

WORKTREE_ROOT="${WORKTREE_ROOT:-$HOME/.t3/worktrees}"
AGENT_FILES="${AGENT_FILES:-$HOME/agent-files}"
IDLE_DAYS="${IDLE_DAYS:-3}"
AGENT_IDLE_DAYS="${AGENT_IDLE_DAYS:-14}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dev-cleanup"
REPORT="$STATE_DIR/report.tsv"
GH_USERS="${DEV_CLEANUP_GH_USERS:-}"
IGNORED_OK='(^|/)(node_modules|\.venv|venv|__pycache__|\.pytest_cache|\.mypy_cache|\.ruff_cache|\.hypothesis|\.cache|dist|build|\.next|\.turbo|\.vite|coverage|htmlcov|\.coverage|test-results|playwright-report|\.tmp|[^/]*\.egg-info|[^/]*\.pyc|[^/]*\.tsbuildinfo)/?$'
EXTRA_OK="${DEV_CLEANUP_EXTRA_IGNORED:-}"

report_only=0
[[ "${1:-}" == --report ]] && report_only=1
until_date="${DEV_CLEANUP_REPORT_ONLY_UNTIL:-}"
if [[ -n "$until_date" && "$(date +%F)" < "$until_date" ]]; then report_only=1; fi

mkdir -p "$STATE_DIR"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tmp="$work/log"
: >"$tmp"
log() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$tmp"; }

export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15"

busy_dirs="$(for p in /proc/[0-9]*; do readlink "$p/cwd" 2>/dev/null || true; done | sort -u)"

declare -A PREPARED DEFAULT_REF PR_FILE
prepare_repo() { # once per repo: fetch, find the default branch, list merged PR head SHAs
  local dir="$1" url slug out u tok
  [[ -n "${PREPARED[$dir]:-}" ]] && return
  PREPARED[$dir]=1
  timeout 120 git -C "$dir" fetch --quiet --prune origin 2>/dev/null || true # stale refs only make us keep more
  DEFAULT_REF[$dir]="$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo origin/main)"
  out="$work/prs-${#PREPARED[@]}"; : >"$out"; PR_FILE[$dir]="$out"
  url="$(git -C "$dir" remote get-url origin 2>/dev/null || true)"
  slug="$(sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##' <<<"$url")"
  [[ "$slug" == */* ]] || return 0
  local q=(pr list --repo "$slug" --state merged --limit 1000 --json headRefOid --jq '.[].headRefOid')
  timeout 60 gh "${q[@]}" >"$out" 2>/dev/null && return 0
  for u in $GH_USERS; do # the active gh account may not see this repo
    tok="$(gh auth token --user "$u" 2>/dev/null)" || continue
    GH_TOKEN="$tok" timeout 60 gh "${q[@]}" >"$out" 2>/dev/null && return 0
  done
  : >"$out" # PR state unknown: only the ancestor check can mark it merged
}

changed_within() { # dir days -> true if any file changed in the last N days
  [[ -n "$(find "$1" -xdev -mtime "-$2" -print -quit 2>/dev/null)" ]]
}

removed_wts=()
for wt in "$WORKTREE_ROOT"/*/*/; do
  wt="${wt%/}"
  [[ -d "$wt" ]] || continue
  if [[ ! -e "$wt/.git" ]]; then
    log kept "$wt" "not a git worktree anymore (leftover folder); check and delete by hand"
    continue
  fi
  common="$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || {
    log kept "$wt" "broken worktree (git can't read it)"; continue; }
  repo="${common%/.git}"
  if [[ -n "$(git -C "$wt" --no-optional-locks status --porcelain 2>/dev/null)" ]]; then
    log kept "$wt" "uncommitted or untracked changes"; continue
  fi
  if awk -v w="$wt" '$0 == w || index($0, w "/") == 1 { f = 1 } END { exit !f }' <<<"$busy_dirs"; then
    log kept "$wt" "a running process is inside it"; continue
  fi
  # The worktree's files, plus its HEAD log (commits, checkouts, resets). The rest of
  # its gitdir is skipped: any `git status` rewrites the index there.
  gitdir="$(git -C "$wt" rev-parse --path-format=absolute --git-dir)"
  if changed_within "$wt" "$IDLE_DAYS" || changed_within "$gitdir/logs/HEAD" "$IDLE_DAYS"; then
    log kept "$wt" "changed in the last $IDLE_DAYS days"; continue
  fi
  head="$(git -C "$wt" rev-parse HEAD)"
  merged=""
  if git -C "$repo" remote get-url origin >/dev/null 2>&1; then
    prepare_repo "$repo"
    def="${DEFAULT_REF[$repo]}"
    if git -C "$repo" merge-base --is-ancestor "$head" "$def" 2>/dev/null; then
      merged="in $def"
    elif grep -qxF "$head" "${PR_FILE[$repo]}"; then
      merged="head of a merged PR"
    fi
    if [[ -n "$merged" && -z "$(git -C "$repo" branch -r --contains "$head" 2>/dev/null)" ]]; then
      merged="" # merged PR but commit not on any remote branch: keep, to be safe
    fi
  else
    for b in main master; do
      if git -C "$repo" merge-base --is-ancestor "$head" "$b" 2>/dev/null; then merged="in local $b"; break; fi
    done
  fi
  if [[ -z "$merged" ]]; then
    log kept "$wt" "not merged (or PR state unknown)"; continue
  fi
  bad_ignored="$(git -C "$wt" --no-optional-locks status --porcelain --ignored 2>/dev/null | sed -n 's/^!! //p' \
    | grep -Ev "$IGNORED_OK" | { if [[ -n "$EXTRA_OK" ]]; then grep -Ev "$EXTRA_OK"; else cat; fi; } \
    | head -5 | tr '\n' ' ' || true)"
  if [[ -n "$bad_ignored" ]]; then
    log kept "$wt" "merged, but has local ignored files: $bad_ignored"; continue
  fi
  if ((report_only)); then
    log would-delete "$wt" "clean, $merged, idle ${IDLE_DAYS}d+"; removed_wts+=("$wt"); continue
  fi
  if err="$(git -C "$repo" worktree remove "$wt" 2>&1)"; then
    log deleted "$wt" "clean, $merged, idle ${IDLE_DAYS}d+"; removed_wts+=("$wt")
  else
    log failed "$wt" "git worktree remove: $err (files owned by root? sudo rm -rf it)"
  fi
done

# Docker Compose volumes named after a removed worktree (compose project = folder name).
if ((${#removed_wts[@]})) && command -v docker >/dev/null && docker info >/dev/null 2>&1; then
  for wt in "${removed_wts[@]}"; do
    proj="$(basename "$wt" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
    while read -r vol; do
      [[ -n "$vol" ]] || continue
      if ((report_only)); then log would-delete "docker volume $vol" "belongs to $wt"
      elif docker volume rm "$vol" >/dev/null 2>&1; then log deleted "docker volume $vol" "belonged to $wt"
      else log failed "docker volume $vol" "in use or not removable"
      fi
    done < <(docker volume ls -q --filter "label=com.docker.compose.project=$proj")
  done
fi

# agent-files: rebuildable dependency folders in task folders nobody touched lately.
for task in "$AGENT_FILES"/*/; do
  task="${task%/}"
  [[ -d "$task" ]] || continue
  changed_within "$task" "$AGENT_IDLE_DAYS" && continue
  while read -r dep; do
    [[ -n "$dep" ]] || continue
    if ((report_only)); then log would-delete "$dep" "dependencies, task untouched ${AGENT_IDLE_DAYS}d+"
    elif rm -rf "$dep" 2>/dev/null; then log deleted "$dep" "dependencies, task untouched ${AGENT_IDLE_DAYS}d+"
    else log failed "$dep" "rm failed (files owned by root?)"
    fi
  done < <({ find "$task" -xdev -type d -name node_modules -prune -print
             find "$task" -xdev -maxdepth 5 -name pyvenv.cfg -printf '%h\n'; } 2>/dev/null | sort -u)
done

{
  printf '# dev-cleanup %s (%s)\n' "$(date -Is)" "$( ((report_only)) && echo "report only, nothing deleted" || echo "deleting")"
  printf 'action\tpath\treason\n'
  sort "$tmp"
} >"$REPORT"
summary="$(cut -f1 "$tmp" | sort | uniq -c | tr -s ' ' | tr '\n' ',' | sed 's/,$//')"
echo "dev-cleanup: ${summary:-nothing found}; report: $REPORT"
grep -E '^(deleted|would-delete|failed)' "$tmp" || true
