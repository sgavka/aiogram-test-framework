#!/usr/bin/env bash
set -euo pipefail

# Allow `claude --dangerously-skip-permissions` to run as root inside the container.
# Without this, the CLI refuses the flag for root/sudo and exits silently with no output
# (empty iteration logs, in=0/out=0/turns=0, "finished (no signal)").
export IS_SANDBOX=1

# ── Self-replacement guard ───────────────────────────────────────────────────
# Bash reads a script lazily, by byte offset, WHILE executing it. Overwriting
# this file in place mid-run (`cp`/`>` onto the same inode) makes the still
# running shell resume at a now-meaningless offset: it silently stops with
# exit 0 and no error. That is not hypothetical — a ralph task in this repo
# copied a new template/scripts/ralph-plane.sh over its own running
# docs/ralph-plane.sh on 2026-08-26 and killed the session (see task #1453).
# Any project whose ralph task edits its own deployed loop script can hit it.
#
# Defence, in two parts:
#   1. Here: immediately re-exec from a private temp copy, so the on-disk
#      original can be replaced freely while a run is in flight.
#   2. self_update_check() below: between iterations, checksum the on-disk
#      original and, if it changed, exec the new version deliberately at a
#      safe point instead of being corrupted mid-iteration.
#
# The temp copy must NOT change how siblings are resolved — PLANE.md,
# plane.sh, github.sh and ralph-logs/ are located relative to this script (see
# CLAUDE.md, "Architecture: the scripts"), which for the copy would be the
# temp dir. RALPH_SELF_DIR is exported before the re-exec and RALPH_DIR is
# taken from it, so resolution stays anchored to the real deployment dir.
# (Note the copy still only protects an in-place overwrite. Replacing the file
# by atomic rename — write a temp file, then `mv` it over — is safe with or
# without this guard, because the running shell keeps its fd on the old inode.
# Prefer `mv` over `cp` when syncing a loop script into a live project.)
RALPH_SELF_PATH="${RALPH_SELF_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")}"
RALPH_SELF_DIR="${RALPH_SELF_DIR:-$(dirname "$RALPH_SELF_PATH")}"
export RALPH_SELF_PATH RALPH_SELF_DIR

# Original argv, replayed verbatim on a deliberate self-update re-exec below.
RALPH_ARGS=("$@")

if [ -z "${RALPH_SELF_COPY:-}" ]; then
    _self_copy=$(mktemp "${TMPDIR:-/tmp}/ralph-plane-XXXXXX.sh" 2>/dev/null || echo "")
    if [ -n "$_self_copy" ] && cp "$RALPH_SELF_PATH" "$_self_copy" 2>/dev/null; then
        chmod +x "$_self_copy" 2>/dev/null || true
        export RALPH_SELF_COPY="$_self_copy"
        exec bash "$_self_copy" ${RALPH_ARGS[@]+"${RALPH_ARGS[@]}"}
    fi
    # No usable temp dir: keep running from the original rather than refusing
    # to start — the loop still works, it just stays vulnerable to an in-place
    # overwrite, so say so loudly.
    rm -f "$_self_copy" 2>/dev/null || true
    echo "WARNING: could not create a temp copy of $RALPH_SELF_PATH — running in place (an in-place edit of this file mid-run will kill the loop)" >&2
fi

# Checksum of the on-disk original as of this process start. Recomputed fresh
# in every process (deliberately NOT exported), so a self-update re-exec
# baselines against the new file.
_self_checksum() { md5sum "$RALPH_SELF_PATH" 2>/dev/null | awk '{print $1}'; }
RALPH_SELF_SUM="$(_self_checksum)"

MODEL=""
CLI_MODEL=""
CONTINUE_MODE=false
ITERATION=0
# The dir this script (and PLANE.md, plane.sh, github.sh, ...) lives in —
# derived from the script's own location so the same file works from docs/,
# ralph/, or any other folder (see RALPH_SCRIPT in ralph.md / render.sh).
# Taken from RALPH_SELF_DIR (resolved above from the ORIGINAL file's location)
# rather than from BASH_SOURCE directly, because when running from the temp
# self-copy BASH_SOURCE points at the temp dir, which has no siblings.
RALPH_DIR="$RALPH_SELF_DIR"
PROMPT_FILE="$RALPH_DIR/PLANE.md"

# This deployment's project root (one level up from docs/ralph/.../RALPH_DIR)
# — used below as the identity a resumable Claude session is checked against
# (see ITER_RESUME_SESSION_ID / Resume-Cwd), since a session recorded under a
# different checkout path cannot actually be resumed from this one.
RALPH_PROJECT_ROOT="$(dirname "$RALPH_DIR")"

# Live status for the `agent` script / Telegram watcher (see ralph.md) — a fixed
# VM-global path, not a RALPH_* config key, so every project's loop and the
# VM-wide tooling reading across all of them agree on the same location.
REPO_NAME="$(basename "$RALPH_PROJECT_ROOT")"
AGENT_STATE_DIR="/root/agent-state"
STATE_FILE="$AGENT_STATE_DIR/${REPO_NAME}.json"
mkdir -p "$AGENT_STATE_DIR" 2>/dev/null || true
LIVE_CTX=0
LIVE_CTX_WINDOW=200000
WATCHER_PID=""

# status is "running" only while a claude call for the current iteration is
# actually executing; "idle" the rest of the time (waiting for a task, waiting
# on API limits, between iterations).
write_state() {
    local status="$1"
    mkdir -p "$AGENT_STATE_DIR" 2>/dev/null || true
    cat > "$STATE_FILE" 2>/dev/null <<EOF || true
{"repo":"$REPO_NAME","status":"$status","iteration":${ITERATION},"started_at":${ITER_STARTED_AT:-0},"context_tokens":${LIVE_CTX:-0},"context_window":${LIVE_CTX_WINDOW:-200000},"task_id":"${TASK_ID:-}","updated_at":$(date +%s)}
EOF
}

# Background side-reader of the raw stream-json capture ($RAWFILE, already
# written by the existing `tee` in the claude pipeline below) — polls the
# latest assistant message's usage and refreshes the state file, without
# touching the existing display jq filter.
state_watcher() {
    local rawfile="$1"
    while true; do
        sleep 5
        if [ -f "$rawfile" ]; then
            local usage ctx
            usage=$(tail -c 300000 "$rawfile" 2>/dev/null | grep '^{' | jq -c 'select(.type=="assistant") | .message.usage // empty' 2>/dev/null | tail -1)
            if [ -n "$usage" ]; then
                ctx=$(echo "$usage" | jq -r '((.input_tokens // 0)+(.cache_creation_input_tokens // 0)+(.cache_read_input_tokens // 0))' 2>/dev/null || echo 0)
                LIVE_CTX="${ctx:-0}"
            fi
        fi
        write_state "running"
    done
}

trap '[ -n "$WATCHER_PID" ] && kill "$WATCHER_PID" 2>/dev/null; rm -f "$STATE_FILE" "$AGENT_STATE_DIR/tasks/${REPO_NAME}.want" "$AGENT_STATE_DIR/tasks/${REPO_NAME}.granted" ${RALPH_SELF_COPY:+"$RALPH_SELF_COPY"} 2>/dev/null' EXIT

# Task-lookup guards. A Plane API failure (5xx, Cloudflare "error code: 524",
# any non-JSON body) must never be mistaken for "a task is available": an empty
# TASK_JSON used to fall through and burn a whole claude iteration on an empty
# "## Your task" block. Treat "not valid JSON" and "no .id" as lookup failures.
_is_json() { printf '%s' "$1" | jq -e . >/dev/null 2>&1; }
_task_id_of() { printf '%s' "$1" | jq -r '.id // ""' 2>/dev/null || echo ""; }

# Strip a "Resume-Session: <uuid>" marker (see the rate-limit handling in the
# main loop below) from a task's CURRENT description — re-fetched fresh here
# rather than reusing the in-memory TASK_JSON, since the agent may have
# appended its own checklist/investigation notes to the description during
# the iteration this marker is being cleared after. sed substitution (not
# grep -v line filtering) because description_html from Plane is not
# reliably newline-delimited — it can arrive as one long line — so removing
# "the line containing it" could just as easily remove the entire
# description as remove nothing.
# Failures are logged, not swallowed: a Plane 429 here used to leave the marker
# behind with no trace, and the next pickup silently resumed the old session.
# Returns non-zero on failure; callers guard it (set -e).
_clear_resume_marker() {
    local id="$1" issue desc attempt
    "$RALPH_DIR/plane.sh" set-field "$id" session_id "" >/dev/null 2>&1 || true
    for attempt in 1 2 3; do
        issue=$("$RALPH_DIR/plane.sh" get-issue "$id" 2>/dev/null) && _is_json "$issue" && break
        issue=""
        sleep 10
    done
    if [ -z "$issue" ]; then
        echo "  could not re-read task $id to clear its Resume-Session/Resume-Cwd/No-Signal-Streak/Blocked-Streak markers (3 tries)" >&2
        return 1
    fi
    desc=$(printf '%s' "$issue" | jq -r '.description_html // ""')
    printf '%s' "$desc" | grep -qE 'Resume-Session:|Resume-Cwd:|No-Signal-Streak:|Blocked-Streak:' || return 0
    if ! printf '%s' "$desc" | sed -E 's#<p>Resume-Session:[^<]*</p>##g; s#<p>Resume-Cwd:[^<]*</p>##g; s#<p>No-Signal-Streak:[^<]*</p>##g; s#<p>Blocked-Streak:[^<]*</p>##g' \
        | "$RALPH_DIR/plane.sh" update-description "$id" >/dev/null 2>&1; then
        echo "  could not write task $id's description to clear its Resume-Session/Resume-Cwd/No-Signal-Streak/Blocked-Streak markers" >&2
        return 1
    fi
}

# Record a captured Claude session id so the next pickup can --resume it, with
# an explicit "resume is expected" marker/message (rate-limit/no-signal cutoff
# — see the call sites below): the Resume-Session description marker, on top
# of whatever _record_session already writes unconditionally every iteration.
_persist_resume_session() {
    local id="$1" session="$2"
    printf '<p>Resume-Session: %s</p>' "$session" | "$RALPH_DIR/plane.sh" append-description "$id" >/dev/null 2>&1 || true
    _record_session "$id" "$session"
}

# Write the session_id custom field (read first on pickup, see TASK_FIELDS
# below — the Resume-Session description marker above is only a fallback for
# when this field is unset or unwritable) plus a Resume-Cwd description
# marker recording this project's own checkout path (RALPH_PROJECT_ROOT), so
# the next pickup can tell whether that session was captured under the same
# checkout it is about to resume from. Called every iteration regardless of
# outcome, not only on a rate-limit/no-signal cutoff — this run's session is
# always worth recording as a resume candidate for whatever picks this task
# up next, whether that is a rate-limit retry, a test-failure requeue, a new
# review comment, or a brand new follow-up on the same task. Skipped when the
# run captured no session id.
_record_session() {
    local id="$1" session="$2"
    [ -n "$session" ] || return 0
    "$RALPH_DIR/plane.sh" set-field "$id" session_id "$session" >/dev/null 2>&1 || true
    printf '<p>Resume-Cwd: %s</p>' "$RALPH_PROJECT_ROOT" | "$RALPH_DIR/plane.sh" append-description "$id" >/dev/null 2>&1 || true
}

# Explicitly blank the session_id custom field for a dead/dropped session.
# TASK_FIELDS.session_id (read into ITER_RESUME_SESSION_ID at the top of the
# loop) takes priority over the Resume-Session description marker, so
# clearing only the description marker (_clear_resume_marker) while leaving
# this field set means the very next pickup reads the same dead session id
# straight back out of the field and resumes it anyway — the drop never
# actually takes effect. Confirmed live: ats-php task #2583 cycled through
# ~80 no-op iterations alternating "resume dead session" / "drop it, starting
# fresh" for about 2 hours, because RESUME_FAILED/STUCK_RESUME below only
# ever blanked the local RUN_SESSION_ID variable (which _record_session
# no-ops on when empty) and never this field. Call this wherever a session is
# being dropped, alongside the existing RUN_SESSION_ID="" assignment.
_drop_session_field() {
    local id="$1"
    "$RALPH_DIR/plane.sh" set-field "$id" session_id "" >/dev/null 2>&1 || true
}

# Write the last_comment_id custom field to the id of the newest comment now
# on the task, so the next pickup's TASK_JSON only carries comments posted
# after this point (see the TASK_FIELDS-driven trim below). Comment ids are
# UUIDs, not sequential, so this is a position marker, not a counter — "new"
# is always resolved against the full id-ordered list, never the id's value.
# Called unconditionally every iteration, like _record_session, but — unlike
# _record_session — only after this iteration's own stats/gist comment
# (ITER_COMMENT) has already been posted, not right alongside _record_session
# up near the top of the finishing block: the operator and the agent post
# through the same Plane account, so authorship cannot tell "new to the
# agent" apart from "the agent's own," and the same is true of ralph-plane.sh
# itself — re-fetching after both the agent's run AND this iteration's own
# stats comment already exist is what keeps either one from reappearing as
# "new" on the next pickup, without having to know who/what posted what.
_record_last_comment_id() {
    local id="$1"
    local comments last_id
    comments=$("$RALPH_DIR/plane.sh" get-comments "$id" 2>/dev/null) || return 0
    last_id=$(jq -r '.[-1].id // ""' <<< "$comments" 2>/dev/null) || return 0
    [ -n "$last_id" ] || return 0
    "$RALPH_DIR/plane.sh" set-field "$id" last_comment_id "$last_id" >/dev/null 2>&1 || true
}

# Optional per-project daily iteration cap (RALPH_MAX_ITERATIONS_PER_DAY).
# Persisted outside the process (this loop runs forever, but the counter must
# survive a restart within the same day) as "<local-date>:<count>" so a new
# day's date mismatch naturally resets it without a separate cron/reset step.
DAILY_COUNT_FILE="$AGENT_STATE_DIR/${REPO_NAME}.daily"

_today() { date +%Y-%m-%d; }

_daily_iteration_count() {
    [ -f "$DAILY_COUNT_FILE" ] || { echo 0; return; }
    local stored_date stored_count
    IFS=: read -r stored_date stored_count < "$DAILY_COUNT_FILE" 2>/dev/null
    if [ "$stored_date" != "$(_today)" ]; then
        echo 0
    else
        echo "${stored_count:-0}"
    fi
}

_increment_daily_iteration_count() {
    local count
    count=$(_daily_iteration_count)
    count=$((count + 1))
    mkdir -p "$AGENT_STATE_DIR" 2>/dev/null || true
    echo "$(_today):$count" > "$DAILY_COUNT_FILE" 2>/dev/null || true
}

_seconds_until_midnight() {
    local now next_midnight
    now=$(date +%s)
    next_midnight=$(date -d "tomorrow 00:00:00" +%s)
    echo $(( next_midnight - now ))
}

# System-wide task-execution concurrency (see ralph.md's agent-scheduler.sh):
# this loop touches a .want file to signal it's ready to run its next
# iteration, then blocks until the broker grants it a .granted file — the
# broker is the ONLY writer of .granted files, so no distributed locking is
# needed, just polling. Concurrency is capped here, not at `agent start` —
# every project loop runs continuously; only starting a new iteration waits.
TASK_QUEUE_DIR="$AGENT_STATE_DIR/tasks"
WANT_FILE="$TASK_QUEUE_DIR/${REPO_NAME}.want"
GRANT_FILE="$TASK_QUEUE_DIR/${REPO_NAME}.granted"

request_task_slot() {
    mkdir -p "$TASK_QUEUE_DIR" 2>/dev/null || true
    rm -f "$GRANT_FILE" 2>/dev/null || true
    date +%s > "$WANT_FILE" 2>/dev/null || true
    write_state "queued"
    while [ ! -f "$GRANT_FILE" ]; do
        sleep 3
    done
    rm -f "$WANT_FILE" 2>/dev/null || true
}

release_task_slot() {
    rm -f "$GRANT_FILE" "$WANT_FILE" 2>/dev/null || true
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--continue)
            CONTINUE_MODE=true
            shift
            ;;
        --model|-m)
            CLI_MODEL="$2"
            shift 2
            ;;
        *)
            echo "ERROR: Unknown argument: $1"
                echo "Usage: $0 [--model MODEL] [-c|--continue]"
                exit 1
            shift
            ;;
    esac
done

# Load PLANE_* and RALPH_* vars from .env (avoids sourcing values with shell-special
# chars). Re-run at the top of every iteration (see the main loop below) so an
# operator can edit .env (branch, limits, model, ...) without restarting the loop —
# it only ever overwrites keys present in .env; a key removed from .env keeps its
# last-known value rather than reverting to the built-in default.
load_env() {
    if [ -f .env ]; then
        while IFS= read -r line; do
            # Skip blank lines and comments
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line// }" ]] && continue
            if [[ "$line" =~ ^((PLANE|RALPH)_[A-Z_]+)=(.*)$ ]]; then
                key="${BASH_REMATCH[1]}"
                val="${BASH_REMATCH[3]}"
                # Strip surrounding quotes if present
                val="${val%\"}"
                val="${val#\"}"
                val="${val%\'}"
                val="${val#\'}"
                export "$key=$val"
            fi
        done < .env
    fi

    RALPH_BASE_BRANCH="${RALPH_BASE_BRANCH:-main}"
    RALPH_MAX_LIMIT_PCT="${RALPH_MAX_LIMIT_PCT:-80}"
    RALPH_WAIT_INTERVAL="${RALPH_WAIT_INTERVAL:-60}"
    # Higher limit allowed during off-hours (22:00-07:00 local time)
    RALPH_NIGHT_MAX_LIMIT_PCT="${RALPH_NIGHT_MAX_LIMIT_PCT:-90}"
    RALPH_NIGHT_START="${RALPH_NIGHT_START:-22}"
    RALPH_NIGHT_END="${RALPH_NIGHT_END:-7}"
    # Optional per-project cap on iterations (claude calls) per local day; 0 = unlimited.
    RALPH_MAX_ITERATIONS_PER_DAY="${RALPH_MAX_ITERATIONS_PER_DAY:-0}"
    # Optional weekly-window gate, sibling to RALPH_MAX_LIMIT_PCT but checked
    # against the "/usage" output's "Current week (all models)" line instead
    # of "Current session"; 0 = disabled (default — matches
    # RALPH_MAX_ITERATIONS_PER_DAY's "0 = unlimited" convention, so rolling
    # this out to an already-deployed project cannot suddenly stall a loop
    # that is already sitting above whatever threshold an operator would
    # have picked). Unlike RALPH_MAX_LIMIT_PCT, there is no night-time bump —
    # the weekly window does not reset until the week does regardless of
    # local time, so a higher off-hours threshold would not buy anything back.
    RALPH_MAX_WEEK_PCT="${RALPH_MAX_WEEK_PCT:-0}"
    # Iteration post-mortem thresholds (see end of the main loop below) — either
    # set to 0 disables that trigger; both 0 disables the analysis entirely.
    # TEMPORARILY DISABLED for every project (both default to 0, v62): the
    # post-mortem costs an extra `claude` call per long iteration and was
    # firing often enough to be noise rather than signal. The feature itself
    # is untouched — a project that still wants it sets non-zero values in its
    # own deployed .env (the previous defaults were 600s / 150000 tokens, the
    # same durations the VM-global Telegram watcher in ralph.md uses).
    RALPH_ANALYZE_SECONDS="${RALPH_ANALYZE_SECONDS:-0}"
    RALPH_ANALYZE_TOKENS="${RALPH_ANALYZE_TOKENS:-0}"
    RALPH_ANALYZE_MODEL="${RALPH_ANALYZE_MODEL:-haiku}"
    # CLI --model always wins over RALPH_MODEL, every reload.
    MODEL="${CLI_MODEL:-${RALPH_MODEL:-claude-opus-5}}"
    # Reasoning-effort level passed to every `claude` call (--effort). Default
    # "medium" regardless of whatever the CLI's own built-in default happens to
    # be, so behavior here doesn't silently drift across claude-code releases.
    # A task can override this per-iteration via "Effort: <level>" in its
    # description (see below) the same way "Model: <name>" does.
    EFFORT="${RALPH_EFFORT:-medium}"
    case "$EFFORT" in
        low|medium|high|xhigh|max) ;;
        *)
            echo "WARNING: invalid RALPH_EFFORT \"$EFFORT\" (use low, medium, high, xhigh, or max) — falling back to medium" >&2
            EFFORT="medium"
            ;;
    esac
}

load_env

# Resolve a short model name (opus, sonnet, haiku, fable) to its full model
# id. Anything that is not one of these short names passes through unchanged,
# so a full id (e.g. claude-sonnet-5, claude-haiku-4-5-20251001) also works —
# this lets a task's "Model: <name>" override (see below) accept either form.
resolve_model_alias() {
    local name
    name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$name" in
        opus)   echo "claude-opus-5" ;;
        sonnet) echo "claude-sonnet-5" ;;
        haiku)  echo "claude-haiku-4-5-20251001" ;;
        fable)  echo "claude-fable-5" ;;
        *)      echo "$1" ;;
    esac
}

# Validate required Plane.so env vars
for var in PLANE_HOST PLANE_TOKEN PLANE_USERNAME; do
    val="${!var:-}"
    if [ -z "$val" ]; then
        echo "ERROR: $var is not set in .env" >&2
        exit 1
    fi
done

if [ ! -f "$PROMPT_FILE" ]; then
    echo "ERROR: $PROMPT_FILE not found" >&2
    exit 1
fi

# Token tracking
declare -a ITER_INPUT_TOKENS=()
declare -a ITER_OUTPUT_TOKENS=()
declare -a ITER_COSTS=()
declare -a ITER_CONTEXTS=()
TOTAL_INPUT=0
TOTAL_OUTPUT=0
TOTAL_COST=0

print_usage_summary() {
    echo ""
    echo -e "\033[1;35m═══════════════════════════════════════════════════════════════\033[0m"
    echo -e "\033[1;35m  Token Usage Summary\033[0m"
    echo -e "\033[1;35m═══════════════════════════════════════════════════════════════\033[0m"
    for i in "${!ITER_INPUT_TOKENS[@]}"; do
        local iter=$((i + 1))
        local inp=${ITER_INPUT_TOKENS[$i]}
        local out=${ITER_OUTPUT_TOKENS[$i]}
        local sum=$((inp + out))
        local cost=${ITER_COSTS[$i]}
        local ctx=${ITER_CONTEXTS[$i]}
        local peak=${ctx%%/*}
        local ctx_max=${ctx##*/}
        local ctx_pct
        if [ "$peak" -gt 0 ] && [ "$ctx_max" -gt 0 ]; then
            ctx_pct=$(echo "scale=1; $peak * 100 / $ctx_max" | bc)
        else
            ctx_pct="0"
        fi
        printf "  \033[90mIteration %d:\033[0m  in: \033[33m%'d\033[0m  out: \033[33m%'d\033[0m  peak ctx: \033[36m%'d/%'d (%s%%)\033[0m  cost: \033[32m\$%s\033[0m\n" "$iter" "$inp" "$out" "$peak" "$ctx_max" "$ctx_pct" "$cost"
    done
    echo -e "\033[1;35m───────────────────────────────────────────────────────────────\033[0m"
    local grand=$((TOTAL_INPUT + TOTAL_OUTPUT))
    printf "  \033[1mTotal:\033[0m        in: \033[33m%'d\033[0m  out: \033[33m%'d\033[0m  tokens: \033[1;33m%'d\033[0m  cost: \033[1;32m\$%s\033[0m\n" "$TOTAL_INPUT" "$TOTAL_OUTPUT" "$grand" "$TOTAL_COST"
    echo -e "\033[1;35m═══════════════════════════════════════════════════════════════\033[0m"
}

# Returns true (exit 0) if the current local hour is within the night window.
# Night window crosses midnight: RALPH_NIGHT_START (default 22) to RALPH_NIGHT_END (default 7).
is_night_time() {
    local h
    h=$(date +%-H)
    local s="${RALPH_NIGHT_START:-22}" e="${RALPH_NIGHT_END:-7}"
    if [ "$s" -gt "$e" ]; then
        # Overnight range: e.g. 22–7 → true if h>=22 OR h<7
        [ "$h" -ge "$s" ] || [ "$h" -lt "$e" ]
    else
        [ "$h" -ge "$s" ] && [ "$h" -lt "$e" ]
    fi
}

# Check current Claude subscription usage via `claude -p "/usage"`. Its output
# always has (at least) two separate rolling-window lines, "Current session"
# and "Current week (all models)" — sets CLAUDE_SESSION_PCT/CLAUDE_WEEK_PCT
# from each rather than returning a single number, since RALPH_MAX_LIMIT_PCT
# and RALPH_MAX_WEEK_PCT below gate on them independently. Either defaults to
# 99 (treated as "at the limit") if its line cannot be parsed, so a parse
# failure blocks a new iteration rather than silently allowing one past a
# limit that could not be read.
check_claude_limits() {
    local output
    output=$(claude -p "/usage" 2>/dev/null) || output=""
    # Strip ANSI escape codes before parsing (output differs in non-interactive mode)
    local clean
    clean=$(printf '%s' "$output" | sed 's/\x1b\[[0-9;]*m//g')
    # The `|| true` on each pipeline matters under `set -o pipefail`: grep exits 1
    # when "Current session:"/"Current week (all models):" is not found (a
    # transient `claude -p "/usage"` hiccup or output-format change), which would
    # otherwise propagate through the pipe and, being an unguarded assignment,
    # kill the whole loop under `set -e` (same bug class as cleanup_docker_containers,
    # see v53 — this function used the same unguarded pattern and was never fixed).
    # The existing ${CLAUDE_SESSION_PCT:-99}/${CLAUDE_WEEK_PCT:-99} fallback below
    # already treats an empty match as "near limit", so this is a pure crash fix.
    CLAUDE_SESSION_PCT=$(printf '%s' "$clean" | grep "Current session:" | sed -n 's/.*: \([0-9]*\)% used.*/\1/p') || true
    CLAUDE_WEEK_PCT=$(printf '%s' "$clean" | grep "Current week (all models):" | sed -n 's/.*: \([0-9]*\)% used.*/\1/p') || true
    # Claude Code 2.1.x dropped the "Current session"/"Current week" lines from
    # `claude -p "/usage"` (it now prints only a "what is contributing" breakdown),
    # so the text parse above yields nothing and every loop blocked forever at the
    # 99 default. Fall back to the same OAuth usage endpoint the TUI uses.
    if [ -z "$CLAUDE_SESSION_PCT" ] || [ -z "$CLAUDE_WEEK_PCT" ]; then
        local tok api
        tok=$(jq -r '.claudeAiOauth.accessToken // empty' "$HOME/.claude/.credentials.json" 2>/dev/null) || tok=""
        if [ -n "$tok" ]; then
            api=$(curl -s -m 20 https://api.anthropic.com/api/oauth/usage \
                -H "Authorization: Bearer $tok" -H "anthropic-beta: oauth-2025-04-20" \
                -H "User-Agent: claude-code/2.1" 2>/dev/null) || api=""
            [ -z "$CLAUDE_SESSION_PCT" ] && CLAUDE_SESSION_PCT=$(printf '%s' "$api" | jq -r '.five_hour.utilization // empty | floor' 2>/dev/null) || true
            [ -z "$CLAUDE_WEEK_PCT" ] && CLAUDE_WEEK_PCT=$(printf '%s' "$api" | jq -r '.seven_day.utilization // empty | floor' 2>/dev/null) || true
        fi
    fi
    CLAUDE_SESSION_PCT="${CLAUDE_SESSION_PCT:-99}"
    CLAUDE_WEEK_PCT="${CLAUDE_WEEK_PCT:-99}"
}

# Extract the branch a Review task's CI/mergeability should be checked
# against for the two sweeps below. Primary source is the "Branch:
# <code>...</code>" tag set-branch writes; if that tag is missing — e.g. an
# agent committed its work onto a different task's already-open branch/PR
# instead of creating its own per PLANE.md step 1, then called set-pr without
# ever calling set-branch (confirmed live: ats-php #3768 landed in sibling
# task #3769's PR #797 this way, and was invisible to both sweeps as a
# result, Plane task #3776) — fall back to resolving the branch from the
# task's own "PR: <a href=".../pull/<n>">" link via `github.sh pr-branch`.
# Empty if neither resolves.
_review_task_branch() {
    local desc_html="$1" branch pr_num
    branch=$(printf '%s' "$desc_html" | grep -oP 'Branch:\s*(?:<code[^>]*>)?\K[^<]+' | tail -1 || echo "")
    if [ -n "$branch" ]; then
        printf '%s' "$branch"
        return 0
    fi
    pr_num=$(printf '%s' "$desc_html" | grep -oP '/pull/\K[0-9]+' | tail -1 || echo "")
    [ -z "$pr_num" ] && return 0
    "$RALPH_DIR/github.sh" pr-branch "$pr_num" 2>/dev/null || echo ""
}

# Pre-iteration sweep: any task in Review whose PR has a FAILURE among the CI
# checks matched by that project's PR_CI_CHECK_PATTERNS (github.sh tests-status;
# default "test") is moved back to Todo so next-task can re-pick it (next-task
# still decides ordering). A check that does not match any configured pattern
# is ignored — whether a code-quality/build/deploy job counts depends entirely
# on whether the project's PR_CI_CHECK_PATTERNS includes it (see configs/*.env,
# e.g. ats-php/jobscanner-new/jobscanner-python add a "quality" pattern).
# PENDING/NONE leaves it in Review.
sweep_failed_tests() {
    local review_json count
    review_json=$("$RALPH_DIR/plane.sh" list-review 2>/dev/null) || return 0
    [ -z "$review_json" ] && return 0
    count=$(echo "$review_json" | jq 'length' 2>/dev/null || echo 0)
    [ "${count:-0}" -eq 0 ] && return 0

    local i id seq branch status pr_url cmt
    for i in $(seq 0 $((count - 1))); do
        id=$(echo "$review_json" | jq -r ".[$i].id")
        seq=$(echo "$review_json" | jq -r ".[$i].sequence_id // \"?\"")
        branch=$(_review_task_branch "$(echo "$review_json" | jq -r ".[$i].description_html // \"\"")")
        [ -z "$branch" ] && continue
        status=$("$RALPH_DIR/github.sh" tests-status "$branch" 2>/dev/null || echo "NONE")
        if [ "$status" = "FAILURE" ]; then
            printf "\033[90m[%s]\033[0m \033[31mTests failed on #%s (%s) — moving → Todo\033[0m\n" \
                "$(date +%H:%M:%S)" "$seq" "$branch"
            pr_url=$("$RALPH_DIR/github.sh" pr-url "$branch" 2>/dev/null || echo "")
            cmt="<p>CI <strong>tests failed</strong> on branch <code>${branch}</code> — moved back to Todo to fix."
            if [ -n "$pr_url" ]; then
                cmt="${cmt} See <a href=\"${pr_url}/checks\">PR checks</a>."
            fi
            cmt="${cmt}</p>"
            "$RALPH_DIR/plane.sh" add-comment "$id" "$cmt" 2>/dev/null || true
            "$RALPH_DIR/plane.sh" set-todo "$id" 2>/dev/null || true
        fi
    done
}

# Pre-iteration sweep: any task in Review whose PR now has a merge conflict
# against its base branch is moved back to Todo so next-task can re-pick it
# and rebase/resolve. GitHub computes mergeability asynchronously, so UNKNOWN
# (not yet settled) and MERGEABLE both leave the task alone — only a
# confirmed CONFLICTING result demotes it. Forces "Effort: medium" onto the
# description (appended, so the last-wins "Effort:" parser in the main loop
# picks it up on the next pickup) since resolving a conflict is rarely a
# low-effort fix, even if the task originally ran cheaper.
sweep_merge_conflicts() {
    local review_json count
    review_json=$("$RALPH_DIR/plane.sh" list-review 2>/dev/null) || return 0
    [ -z "$review_json" ] && return 0
    count=$(echo "$review_json" | jq 'length' 2>/dev/null || echo 0)
    [ "${count:-0}" -eq 0 ] && return 0

    local i id seq branch mergeable pr_url cmt
    for i in $(seq 0 $((count - 1))); do
        id=$(echo "$review_json" | jq -r ".[$i].id")
        seq=$(echo "$review_json" | jq -r ".[$i].sequence_id // \"?\"")
        branch=$(_review_task_branch "$(echo "$review_json" | jq -r ".[$i].description_html // \"\"")")
        [ -z "$branch" ] && continue
        mergeable=$("$RALPH_DIR/github.sh" mergeable "$branch" 2>/dev/null || echo "NONE")
        if [ "$mergeable" = "CONFLICTING" ]; then
            printf "\033[90m[%s]\033[0m \033[31mMerge conflict on #%s (%s) — moving → Todo\033[0m\n" \
                "$(date +%H:%M:%S)" "$seq" "$branch"
            pr_url=$("$RALPH_DIR/github.sh" pr-url "$branch" 2>/dev/null || echo "")
            cmt="<p>PR has a <strong>merge conflict</strong> with its base branch on <code>${branch}</code> — moved back to Todo to rebase/resolve."
            if [ -n "$pr_url" ]; then
                cmt="${cmt} See <a href=\"${pr_url}\">the PR</a>."
            fi
            cmt="${cmt}</p>"
            "$RALPH_DIR/plane.sh" add-comment "$id" "$cmt" 2>/dev/null || true
            printf '<p>Effort: medium</p>' | "$RALPH_DIR/plane.sh" append-description "$id" 2>/dev/null || true
            "$RALPH_DIR/plane.sh" set-todo "$id" 2>/dev/null || true
        fi
    done
}

# The VM this loop runs on hosts many concurrent project loops with only
# 14GB RAM (see ralph.md) — a container an agent starts (e.g. via
# docker-compose to run tests) and forgets to tear down accumulates across
# iterations and across projects. Run unconditionally after every iteration,
# regardless of outcome: kills every running container on the host except
# ones whose name matches RALPH_DOCKER_KILL_EXCLUDE (comma list of
# case-insensitive substrings, default: shoper,crypto-trader,optizium — those
# run persistent services that must never be interrupted by another project's
# iteration finishing. "optizium" alone covers all three optizium/new-optizium/
# optizium-nginx containers since Docker Compose's default container naming
# (<project-dir-name>-<service>-<n>) makes every one of their container names
# contain that substring). Best-effort: silently skipped if docker is not
# installed.
cleanup_docker_containers() {
    command -v docker >/dev/null 2>&1 || return 0
    local exclude="${RALPH_DOCKER_KILL_EXCLUDE:-shoper,crypto-trader,optizium}"
    local pattern="${exclude//,/|}"
    local victims
    # The trailing `|| true` matters under `set -o pipefail`: grep exits 1 when
    # every running container matches the exclude pattern (or none are running
    # at all), which would otherwise propagate through the pipe and, being an
    # unguarded assignment, kill the whole loop under `set -e` (see v53).
    victims=$(docker ps --format '{{.ID}} {{.Names}}' 2>/dev/null | grep -viE "$pattern" | awk '{print $1}' || true)
    [ -z "$victims" ] && return 0
    printf "\033[90m[%s] Killing docker containers (except %s)...\033[0m" "$(date +%H:%M:%S)" "$exclude"
    # shellcheck disable=SC2086
    docker kill $victims >/dev/null 2>&1 && printf " \033[32mOK\033[0m\n" || printf " \033[33mfailed\033[0m\n"
}

# Part 2 of the self-replacement guard (see the top of this file): between
# iterations — no task in flight, no task slot held, no claude subprocess — pick
# up a new version of the on-disk original deliberately, by re-exec'ing it. The
# re-exec drops RALPH_SELF_* so the fresh process makes its own temp copy and
# re-baselines its checksum against the new file.
self_update_check() {
    local now orig
    now=$(_self_checksum)
    [ -n "$now" ] || return 0
    [ "$now" = "$RALPH_SELF_SUM" ] && return 0

    orig="$RALPH_SELF_PATH"
    # Never exec a half-written or broken file: a syntax error here would take
    # the whole loop down permanently, which is exactly what this guard exists
    # to prevent. Re-baseline anyway so this does not warn every iteration —
    # the next edit changes the checksum again and re-triggers the check.
    if ! bash -n "$orig" 2>/dev/null; then
        echo -e "\033[1;31m[$(date +%H:%M:%S)] $orig changed on disk but does not parse (bash -n) — staying on the running version\033[0m" >&2
        RALPH_SELF_SUM="$now"
        return 0
    fi

    echo ""
    echo -e "\033[1;36m[$(date +%H:%M:%S)] $orig changed on disk — restarting the loop with the new version\033[0m"
    echo ""
    print_usage_summary
    release_task_slot
    [ -n "${WATCHER_PID:-}" ] && kill "$WATCHER_PID" 2>/dev/null
    rm -f "$STATE_FILE" 2>/dev/null || true
    [ -n "${RALPH_SELF_COPY:-}" ] && rm -f "$RALPH_SELF_COPY"
    unset RALPH_SELF_COPY RALPH_SELF_PATH RALPH_SELF_DIR
    exec bash "$orig" ${RALPH_ARGS[@]+"${RALPH_ARGS[@]}"}
}

LOGS_DIR="$RALPH_DIR/ralph-logs/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS_DIR"

echo -e "\033[1;35m════════════════════════════════════════\033[0m"
echo -e "\033[1;35m  Ralph (Plane.so)\033[0m"
echo -e "\033[1;35m  Model: $MODEL (default -- a task can override via its model custom field or a Model: <name> line in its description)\033[0m"
echo -e "\033[1;35m  Effort: $EFFORT (default -- a task can override via its effort custom field or an Effort: <level> line in its description)\033[0m"
echo -e "\033[1;35m  Continue mode: $CONTINUE_MODE\033[0m"
echo -e "\033[1;35m  Prompt file: $PROMPT_FILE\033[0m"
echo -e "\033[1;35m  Logs: $LOGS_DIR\033[0m"
echo -e "\033[1;35m  Base branch: $RALPH_BASE_BRANCH\033[0m"
echo -e "\033[1;35m  Plane host: $PLANE_HOST\033[0m"
echo -e "\033[1;35m  Workspace: $PLANE_USERNAME\033[0m"
echo -e "\033[1;35m  Max limit usage: ${RALPH_MAX_LIMIT_PCT}%\033[0m"
echo -e "\033[1;35m  Wait interval: ${RALPH_WAIT_INTERVAL}s\033[0m"
echo -e "\033[1;35m  Night limit: ${RALPH_NIGHT_MAX_LIMIT_PCT}% (${RALPH_NIGHT_START}:00-${RALPH_NIGHT_END}:00 local)\033[0m"
echo -e "\033[1;35m════════════════════════════════════════\033[0m"
echo ""

while true; do
    # Safe point to adopt an edited copy of this script (see self_update_check).
    self_update_check

    ITER_RESUME=false
    TASK_JSON=""
    TASK_ID=""

    # Re-read .env each iteration so an operator can edit it (branch, limits,
    # model, ...) without restarting the loop.
    load_env

    ITER_STARTED_AT=0
    LIVE_CTX=0
    write_state "idle"

    # Pre-iteration sweep: demote Review tasks whose PR tests failed back to Todo.
    sweep_failed_tests

    # Pre-iteration sweep: demote Review tasks whose PR now conflicts with its base branch back to Todo.
    sweep_merge_conflicts

    # Pre-iteration gate: wait until a task exists AND Claude API limits are acceptable
    while true; do
        # Re-read .env on every retry, not just once per outer iteration
        # above: a project stuck here specifically because usage is over
        # threshold would otherwise never see a live-edited RALPH_MAX_LIMIT_PCT
        # (e.g. via Telegram's /maxlimit) until it happened to break out of this
        # loop on its own — exactly the case an operator raising the threshold
        # live is trying to unstick immediately. Cheap: local file parse, no
        # network call.
        load_env
        printf "\033[90m[%s] Checking tasks...\033[0m" "$(date +%H:%M:%S)"

        # Check for an interrupted in-progress task first (resume after restart)
        IP_RESULT=""
        IP_RC=0
        IP_RESULT=$("$RALPH_DIR/plane.sh" task-in-progress 2>/dev/null) || IP_RC=$?
        if [ "$IP_RC" -ne 0 ] || ! _is_json "$IP_RESULT"; then
            printf " \033[31mtask-in-progress lookup failed (exit %s). Waiting %ss...\033[0m\n" "$IP_RC" "$RALPH_WAIT_INTERVAL"
            sleep "$RALPH_WAIT_INTERVAL"
            continue
        fi
        IP_DONE=$(echo "$IP_RESULT" | jq -r '.done // false' 2>/dev/null || echo "false")
        if [ "$IP_DONE" != "true" ] && [ -n "$(_task_id_of "$IP_RESULT")" ]; then
            ITER_RESUME=true
            TASK_JSON="$IP_RESULT"
            printf " \033[33mresuming in-progress task\033[0m\n"
        fi

        if [ "$ITER_RESUME" = "false" ]; then
            NEXT_TASK_CHECK=""
            NEXT_TASK_RC=0
            NEXT_TASK_CHECK=$("$RALPH_DIR/plane.sh" next-task 2>/dev/null) || NEXT_TASK_RC=$?
            if [ "$NEXT_TASK_RC" -ne 0 ] || ! _is_json "$NEXT_TASK_CHECK"; then
                printf " \033[31mnext-task lookup failed (exit %s). Waiting %ss...\033[0m\n" "$NEXT_TASK_RC" "$RALPH_WAIT_INTERVAL"
                sleep "$RALPH_WAIT_INTERVAL"
                continue
            fi

            TASK_IS_DONE=$(echo "$NEXT_TASK_CHECK" | jq -r '.done // false' 2>/dev/null || echo "false")
            if [ "$TASK_IS_DONE" = "true" ]; then
                printf " \033[33mno tasks. Waiting %ss...\033[0m\n" "$RALPH_WAIT_INTERVAL"
                sleep "$RALPH_WAIT_INTERVAL"
                continue
            fi
            if [ -z "$(_task_id_of "$NEXT_TASK_CHECK")" ]; then
                printf " \033[31mnext-task returned no task id. Waiting %ss...\033[0m\n" "$RALPH_WAIT_INTERVAL"
                sleep "$RALPH_WAIT_INTERVAL"
                continue
            fi
            TASK_JSON="$NEXT_TASK_CHECK"
            printf " \033[32mOK\033[0m\n"
        fi


        if [ "$RALPH_MAX_ITERATIONS_PER_DAY" -gt 0 ] 2>/dev/null; then
            DAILY_COUNT=$(_daily_iteration_count)
            if [ "$DAILY_COUNT" -ge "$RALPH_MAX_ITERATIONS_PER_DAY" ]; then
                WAIT_SECS=$(_seconds_until_midnight)
                printf "\033[90m[%s] Daily iteration cap reached (%s/%s). Sleeping %ss until local midnight...\033[0m\n" \
                    "$(date +%H:%M:%S)" "$DAILY_COUNT" "$RALPH_MAX_ITERATIONS_PER_DAY" "$WAIT_SECS"
                sleep "$WAIT_SECS"
                continue
            fi
        fi
        printf "\033[90m[%s] Checking limits...\033[0m" "$(date +%H:%M:%S)"
        check_claude_limits
        LIMIT_PCT="${CLAUDE_SESSION_PCT:-0}"
        WEEK_PCT="${CLAUDE_WEEK_PCT:-0}"
        EFFECTIVE_MAX_PCT="$RALPH_MAX_LIMIT_PCT"
        is_night_time && EFFECTIVE_MAX_PCT="${RALPH_NIGHT_MAX_LIMIT_PCT:-90}"
        if [ "$LIMIT_PCT" -ge "$EFFECTIVE_MAX_PCT" ] 2>/dev/null; then
            printf " \033[33msession %s%% used >= %s%% threshold. Waiting %ss...\033[0m\n" \
                "$LIMIT_PCT" "$EFFECTIVE_MAX_PCT" "$RALPH_WAIT_INTERVAL"
            sleep "$RALPH_WAIT_INTERVAL"
            continue
        fi
        if [ "$RALPH_MAX_WEEK_PCT" -gt 0 ] 2>/dev/null && [ "$WEEK_PCT" -ge "$RALPH_MAX_WEEK_PCT" ] 2>/dev/null; then
            printf " \033[33mweek %s%% used >= %s%% threshold. Waiting %ss...\033[0m\n" \
                "$WEEK_PCT" "$RALPH_MAX_WEEK_PCT" "$RALPH_WAIT_INTERVAL"
            sleep "$RALPH_WAIT_INTERVAL"
            continue
        fi
        WEEK_LIMIT_DISPLAY=""
        [ "$RALPH_MAX_WEEK_PCT" -gt 0 ] 2>/dev/null && WEEK_LIMIT_DISPLAY=" (limit ${RALPH_MAX_WEEK_PCT}%)"
        printf " \033[32msession %s%% (limit %s%%), week %s%%%s\033[0m\n" \
            "$LIMIT_PCT" "$EFFECTIVE_MAX_PCT" "$WEEK_PCT" "$WEEK_LIMIT_DISPLAY"

        break
    done

    # Last line of defence: never invoke claude with an empty "## Your task"
    # block. Both selection paths above already reject a failed lookup, so this
    # only fires on an unforeseen shape — cheap enough to keep, since the cost of
    # missing it is a wasted iteration plus one of the global task slots.
    TASK_ID=$(_task_id_of "$TASK_JSON")
    if [ -z "$TASK_ID" ]; then
        printf "\033[31m[%s] Selected task has no id - skipping. Waiting %ss...\033[0m\n" "$(date +%H:%M:%S)" "$RALPH_WAIT_INTERVAL"
        sleep "$RALPH_WAIT_INTERVAL"
        continue
    fi

    # System-wide task-execution concurrency: request a slot from the
    # agent-scheduler.sh broker (see ralph.md) before actually starting this
    # iteration. All project loops run continuously and unthrottled — only
    # the moment a loop is about to invoke claude for its next iteration is
    # gated, so a project waiting for a slot still shows as a live, running
    # tmux session (status "queued"), not stopped.
    printf "\033[90m[%s] Requesting task-execution slot...\033[0m" "$(date +%H:%M:%S)"
    request_task_slot
    printf " \033[32mgranted\033[0m\n"

    ITERATION=$((ITERATION + 1))
    echo ""
    echo -e "\033[1;32m┌──────────────────────────────────────┐\033[0m"
    echo -e "\033[1;32m│  Iteration $ITERATION  \033[90m$(date +%H:%M:%S)\033[0m"
    echo -e "\033[1;32m└──────────────────────────────────────┘\033[0m"

    if [ "$ITER_RESUME" = "false" ]; then
        printf "\033[90m[%s] Checking out %s + pulling...\033[0m" "$(date +%H:%M:%S)" "$RALPH_BASE_BRANCH"
        git checkout "$RALPH_BASE_BRANCH" 2>/dev/null && git pull origin "$RALPH_BASE_BRANCH" 2>/dev/null && printf " \033[32mOK\033[0m\n" || printf " \033[33mskipped\033[0m\n"
    fi
    TMPFILE=$(mktemp)
    RAWFILE="$LOGS_DIR/iteration-${ITERATION}.json"
    PROMPT_INPUT=$(mktemp)

    # The loop owns task selection and state. Log the task, then start it.
    TASK_SEQ=$(echo "$TASK_JSON" | jq -r '.sequence_id // "?"' 2>/dev/null || echo "?")
    TASK_NAME=$(echo "$TASK_JSON" | jq -r '.name // ""' 2>/dev/null || echo "")
    echo -e "\033[1;36m[$(date +%H:%M:%S)] Task #${TASK_SEQ}: ${TASK_NAME}\033[0m"
    echo -e "\033[90m  task id: ${TASK_ID}\033[0m"

    # Move fresh tasks to In Progress (start); resumed tasks are already In Progress.
    if [ "$ITER_RESUME" = "false" ] && [ -n "$TASK_ID" ]; then
        printf "\033[90m[%s] Starting task %s (→ In Progress)...\033[0m" "$(date +%H:%M:%S)" "$TASK_ID"
        "$RALPH_DIR/plane.sh" set-in-progress "$TASK_ID" >/dev/null 2>&1 && printf " \033[32mOK\033[0m\n" || printf " \033[33mfailed\033[0m\n"
    else
        printf "\033[90m[%s] Resuming task %s (already In Progress)\033[0m\n" "$(date +%H:%M:%S)" "$TASK_ID"
    fi

    # Enrich the task JSON with unresolved GitHub PR review threads (if a branch
    # is already assigned) so the agent does not have to fetch them itself every
    # iteration (formerly PLANE.md.tpl step 0.1's manual unresolved-threads call).
    TASK_BRANCH=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
        | grep -oP 'Branch:\s*(?:<code[^>]*>)?\K[^<]+' | tail -1 || echo "")
    PR_THREADS="[]"
    if [ -n "$TASK_BRANCH" ]; then
        PR_THREADS=$("$RALPH_DIR/github.sh" unresolved-threads "$TASK_BRANCH" 2>/dev/null || echo "[]")
        [ -z "$PR_THREADS" ] && PR_THREADS="[]"
    fi
    # Route through a temp file, not --argjson: a PR with enough review
    # comment volume pushes $PR_THREADS past Linux's 128KiB single-argv-string
    # cap (MAX_ARG_STRLEN), which fails jq with "Argument list too long" and
    # takes down the whole loop process, not just this iteration (see
    # CLAUDE.md's plane.sh gotcha for the same class of bug, fixed there via
    # _jq_with_desc/--rawfile).
    PR_THREADS_FILE=$(mktemp)
    printf '%s' "$PR_THREADS" > "$PR_THREADS_FILE"
    TASK_JSON=$(echo "$TASK_JSON" | jq --slurpfile threads "$PR_THREADS_FILE" '. + {pr_unresolved_threads: $threads[0]}')
    rm -f "$PR_THREADS_FILE"

    # Per-task overrides from the Plane custom fields (model, effort,
    # session_id). Read first; each one that is unset falls back to its
    # description marker below. A failed lookup is logged and treated as "no
    # fields set" so the task still runs on the description/default values.
    # Plane rate-limits (HTTP 429) show up here as a failed read; retry before
    # falling back, since a silent fallback runs the iteration on RALPH_MODEL/
    # RALPH_EFFORT and ignores the task's model/effort fields entirely.
    TASK_FIELDS=""
    for _ in 1 2 3; do
        TASK_FIELDS=$("$RALPH_DIR/plane.sh" task-overrides "$TASK_ID" 2>/dev/null) && _is_json "$TASK_FIELDS" && break
        TASK_FIELDS=""
        sleep "$RALPH_WAIT_INTERVAL"
    done
    if [ -z "$TASK_FIELDS" ]; then
        echo -e "\033[31m  could not read custom fields for task ${TASK_ID} after 3 tries — using description markers and defaults\033[0m"
        TASK_FIELDS='{}'
    fi

    # Trim TASK_JSON.comments down to only the comments after the one
    # last_comment_id names (written by _record_last_comment_id at the end of
    # whichever iteration last touched this task) — avoids re-sending a long
    # comment history this task's own checklist has already absorbed. Falls
    # back to the full list, exactly as before this field existed, whenever
    # it is unset or the id it names is no longer in the list (comment
    # deleted, field never written, or this project has not created the
    # custom field yet) — this never silently drops context, it only skips
    # resending what a prior iteration already synced.
    TASK_LAST_COMMENT_ID=$(jq -r '.last_comment_id // ""' <<< "$TASK_FIELDS")
    if [ -n "$TASK_LAST_COMMENT_ID" ]; then
        TASK_JSON=$(echo "$TASK_JSON" | jq --arg lid "$TASK_LAST_COMMENT_ID" '
            (.comments | map(.id) | index($lid)) as $idx
            | if $idx == null then . else .comments = .comments[($idx + 1):] end
        ')
    fi

    # Per-task model override: a task's model field (or, when unset, a
    # "Model: <name>" line in its description) may name a model (short name
    # like opus/sonnet/haiku/fable, or a full model id) to run just this task on
    # a different model than RALPH_MODEL — e.g. a cheap/simple follow-up task on
    # haiku. Falls back to the configured default when absent.
    # The negative lookbehinds for "[x] "/"[ ] " exclude a checklist item like
    # "[x] Model: add comment property, fillable, casts" (step 0.1's own
    # checklist convention, referring to an Eloquent Model layer, not a
    # per-task override) — without them this matched "add" as a model name,
    # which resolve_model_alias passes through unresolved, so every iteration
    # ran `claude --model add`, failed instantly (0 tokens, 1 turn), and the
    # task cycled forever (Plane task #2736 / TM-2716, 2026-10-22).
    TASK_MODEL_RAW=$(jq -r '.model // ""' <<< "$TASK_FIELDS")
    if [ -z "$TASK_MODEL_RAW" ]; then
        TASK_MODEL_RAW=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
            | grep -ioP '(?<!\[x\] )(?<!\[ \] )model:[[:space:]]*\K[a-z0-9._-]+' | tail -1 || echo "")
    fi
    ITER_MODEL="$MODEL"
    if [ -n "$TASK_MODEL_RAW" ]; then
        ITER_MODEL=$(resolve_model_alias "$TASK_MODEL_RAW")
        echo -e "\033[90m  model override: ${TASK_MODEL_RAW} → ${ITER_MODEL}\033[0m"
    fi

    # Per-task effort override: a task's description may contain "Effort: <level>"
    # (low/medium/high/xhigh/max) to run just this task at a different reasoning
    # depth than RALPH_EFFORT — e.g. "Effort: low" on a small, well-specified
    # follow-up, or "Effort: xhigh" on a genuinely hard one. Falls back to the
    # configured default when absent or invalid.
    # Same checklist-collision guard as the model override above.
    TASK_EFFORT_RAW=$(jq -r '.effort // ""' <<< "$TASK_FIELDS")
    if [ -z "$TASK_EFFORT_RAW" ]; then
        TASK_EFFORT_RAW=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
            | grep -ioP '(?<!\[x\] )(?<!\[ \] )effort:[[:space:]]*\K[a-z]+' | tail -1 || echo "")
    fi
    ITER_EFFORT="$EFFORT"
    if [ -n "$TASK_EFFORT_RAW" ]; then
        case "${TASK_EFFORT_RAW,,}" in
            low|medium|high|xhigh|max)
                ITER_EFFORT="${TASK_EFFORT_RAW,,}"
                echo -e "\033[90m  effort override: ${TASK_EFFORT_RAW} → ${ITER_EFFORT}\033[0m"
                ;;
            *)
                echo -e "\033[33m  ignoring invalid effort override \"${TASK_EFFORT_RAW}\" — using ${ITER_EFFORT}\033[0m"
                ;;
        esac
    fi

    # Session resume: a task's session_id custom field — or, as a fallback for
    # when that field is unset/unwritable, a "Resume-Session: <uuid>"
    # description marker — holds the Claude session from this task's last
    # run, written every iteration regardless of outcome (see
    # _record_session). Reused unconditionally whenever present, not only
    # after a rate-limit/no-signal cutoff: a task re-picked after an ordinary
    # clean TASK_DONE (bounced back to Todo by a failed test or merge
    # conflict, or reopened by a new review comment/follow-up) resumes that
    # same conversation too, instead of starting cold with no memory of the
    # prior work. A narrower version of this check (requiring the
    # Resume-Session marker specifically, which was only ever written for the
    # rate-limit/no-signal cases) used to miss exactly that: a session_id
    # field value with no accompanying marker was silently never read on the
    # next pickup. Confirmed live on Plane task #2496, which needed a second
    # branch/PR (-v2 — see Iteration detection above) and started that
    # iteration cold despite a usable session_id already on the task.
    #
    # Guarded by Resume-Cwd (also written every iteration, see
    # _record_session): a Claude session can only be resumed from the exact
    # project checkout path it was captured under, so a recorded path that no
    # longer matches this deployment's own RALPH_PROJECT_ROOT (a
    # relocated/re-cloned checkout) means `--resume` would just fail with
    # "session not found" — skip it up front rather than paying for a doomed
    # claude invocation. A task with no recorded path at all (written before
    # this check existed) is treated as a match, so already-pending
    # Resume-Session markers keep working.
    RESUME_MARKER_SESSION=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
        | grep -ioP '(?<=resume-session:)[[:space:]]*\K[0-9a-f-]{36}' | tail -1 || echo "")
    RESUME_MARKER_CWD=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
        | grep -ioP '(?<=resume-cwd:)[[:space:]]*\K[^<]+' | tail -1 || echo "")
    ITER_RESUME_SESSION_ID=$(jq -r '.session_id // ""' <<< "$TASK_FIELDS")
    if [ -n "$ITER_RESUME_SESSION_ID" ] && ! [[ "$ITER_RESUME_SESSION_ID" =~ ^[0-9a-f-]{36}$ ]]; then
        echo -e "\033[33m  ignoring session_id field \"${ITER_RESUME_SESSION_ID}\" — not a session UUID\033[0m"
        ITER_RESUME_SESSION_ID=""
    fi
    [ -z "$ITER_RESUME_SESSION_ID" ] && ITER_RESUME_SESSION_ID="$RESUME_MARKER_SESSION"
    if [ -n "$ITER_RESUME_SESSION_ID" ] && [ -n "$RESUME_MARKER_CWD" ] && [ "$RESUME_MARKER_CWD" != "$RALPH_PROJECT_ROOT" ]; then
        echo -e "\033[33m  ignoring session ${ITER_RESUME_SESSION_ID} — recorded under a different project path (${RESUME_MARKER_CWD} vs ${RALPH_PROJECT_ROOT})\033[0m"
        ITER_RESUME_SESSION_ID=""
    fi
    if [ -n "$ITER_RESUME_SESSION_ID" ]; then
        echo -e "\033[90m  resuming Claude session: ${ITER_RESUME_SESSION_ID}\033[0m"
    fi

    # Only prepend the full PLANE.md prompt for a fresh Claude process. A
    # --resume of ITER_RESUME_SESSION_ID reuses the exact same conversation,
    # which already has PLANE.md's instructions in its history from whichever
    # iteration first started it — resending the whole prompt file on every
    # subsequent resume just repeats tokens Claude already has. Only the
    # latest task data (injected below) needs to go in fresh each time.
    if [ -z "$ITER_RESUME_SESSION_ID" ]; then
        cat "$PROMPT_FILE" > "$PROMPT_INPUT"
    fi

    # Inject the task JSON directly so Claude already has it and does not fetch it.
    {
        echo ""
        echo "---"
        echo ""
        echo "## Your task"
        echo ""
        if [ -n "$ITER_RESUME_SESSION_ID" ]; then
            echo "NOTE: Your previous Claude session for this task hit the subscription's usage limit and was cut short mid-work. You are being resumed in that exact same session — your prior reasoning and progress are already in context. Do not restart or re-investigate from scratch; continue exactly where you left off."
        elif [ "$ITER_RESUME" = true ]; then
            echo "NOTE: This task was already In Progress from a previous session — resume where it left off."
        else
            echo "NOTE: This task has already been moved to In Progress for you."
        fi
        echo "The automation owns task selection and ALL Plane state transitions. Do NOT call next-task, task-in-progress, set-in-progress, or set-review. Work the task described in the JSON below (description is in description_html; comments are in the comments array):"
        echo ""
        echo '```json'
        echo "$TASK_JSON"
        echo '```'
    } >> "$PROMPT_INPUT"

    if [ "$CONTINUE_MODE" = true ] || [ "$ITER_RESUME" = true ]; then
        GIT_DIFF=$(git diff HEAD 2>/dev/null || echo "")
        GIT_DIFF_CACHED=$(git diff --cached 2>/dev/null || echo "")
        {
            echo ""
            echo "---"
            if [ "$ITER_RESUME" = true ]; then
                echo "NOTE: An in-progress task was detected from a previous session. Review the recent code changes below and resume where it left off."
            else
                echo "NOTE: You are continuing implementation of the task. Review the recent code changes below to understand what has already been done, then continue from where it left off."
            fi
            if [ -n "$GIT_DIFF_CACHED" ]; then
                echo ""
                echo "Staged changes (git diff --cached):"
                echo '```'
                echo "$GIT_DIFF_CACHED"
                echo '```'
            fi
            if [ -n "$GIT_DIFF" ]; then
                echo ""
                echo "Unstaged changes (git diff HEAD):"
                echo '```'
                echo "$GIT_DIFF"
                echo '```'
            fi
            if [ -z "$GIT_DIFF" ] && [ -z "$GIT_DIFF_CACHED" ]; then
                echo ""
                echo "No uncommitted changes found. Check recent commits with git log for context."
            fi
        } >> "$PROMPT_INPUT"
    fi

    echo -e "\033[90m[$(date +%H:%M:%S)] Working on task ${TASK_ID} (running Claude)...\033[0m"

    ITER_STARTED_AT=$(date +%s)
    LIVE_CTX=0
    write_state "running"
    state_watcher "$RAWFILE" &
    WATCHER_PID=$!

    CLAUDE_ARGS=(--model "$ITER_MODEL" --effort "$ITER_EFFORT")
    [ -n "$ITER_RESUME_SESSION_ID" ] && CLAUDE_ARGS+=(--resume "$ITER_RESUME_SESSION_ID")
    CLAUDE_ARGS+=(--print --verbose --dangerously-skip-permissions --output-format stream-json)

    while IFS= read -r line; do
        if [ -n "$line" ]; then
            printf "\033[90m[%s]\033[0m %s\n" "$(date +%H:%M:%S)" "$line"
            echo "$line" >> "$TMPFILE"
        fi
    done < <(cat "$PROMPT_INPUT" | claude "${CLAUDE_ARGS[@]}" 2>/dev/null \
        | tee "$RAWFILE" \
        | grep --line-buffered '^{' \
        | jq --unbuffered -r '
            if .type == "assistant" then
                .message.content[]? |
                if .type == "text" then
                    .text // empty
                elif .type == "thinking" then
                    "\u001b[90m💭 thinking... (\(.thinking | length) chars)\u001b[0m"
                elif .type == "tool_use" then
                    "\n\u001b[36m⚡ \(.name)\u001b[0m" + (
                        if .name == "Read" then " \u001b[33m\(.input.file_path // "")\u001b[0m"
                        elif .name == "Write" then " \u001b[33m\(.input.file_path // "")\u001b[0m"
                        elif .name == "Edit" then " \u001b[33m\(.input.file_path // "")\u001b[0m"
                        elif .name == "Glob" then " \u001b[33m\(.input.pattern // "")\u001b[0m"
                        elif .name == "Grep" then " \u001b[33m\(.input.pattern // "")\u001b[0m"
                        elif .name == "Bash" then " \u001b[33m\(.input.command // "")\u001b[0m"
                        elif .name == "Agent" then " \u001b[33m\(.input.description // "")\u001b[0m"
                        elif .name == "Skill" then " \u001b[33m\(.input.skill // "")\u001b[0m"
                        elif .name == "LSP" then " \u001b[33m\(.input.method // "")\u001b[0m"
                        elif .name == "WebFetch" then " \u001b[33m\(.input.url // "")\u001b[0m"
                        elif .name == "WebSearch" then " \u001b[33m\(.input.query // "")\u001b[0m"
                        elif .name == "NotebookEdit" then " \u001b[33m\(.input.file_path // "")\u001b[0m"
                        elif .name == "TodoWrite" then "\n" + ([.input.todos[]? | "  " + (if .status == "in_progress" then "\u001b[33m▶\u001b[0m" elif .status == "completed" then "\u001b[32m✓\u001b[0m" else "\u001b[90m○\u001b[0m" end) + " " + (.content // "")] | join("\n"))
                        elif .name == "ToolSearch" then " \u001b[33m\(.input.query // "")\u001b[0m"
                        else
                            " \u001b[33m\(.input | keys[0:2] | join(", "))\u001b[0m"
                        end
                    )
                elif .type == "tool_result" then
                    "\u001b[90m  ↳ result (\(.content | tostring | length) chars)\u001b[0m"
                else
                    empty
                end
            elif .type == "tool_result" then
                "\u001b[90m  ↳ tool result (\(.content | tostring | length) chars)\u001b[0m"
            elif .type == "system" then
                if .subtype == "thinking_tokens" then
                    "\u001b[35m⚙ thinking_tokens\u001b[0m estimated=\u001b[33m\(.estimated_tokens // 0)\u001b[0m delta=\u001b[33m\(.estimated_tokens_delta // 0)\u001b[0m"
                else
                    "\u001b[35m⚙ system:\(.subtype // "")\u001b[0m model=\u001b[33m\(.model // "?")\u001b[0m tools=\u001b[33m\(.tools | length)\u001b[0m"
                end
            elif .type == "rate_limit_event" then
                "\u001b[90m⏱ rate_limit: \(.rate_limit_info.status // "?")\u001b[0m"
            elif .type == "result" then
                (if (.result // "") != "" then .result else empty end),
                "\n\u001b[1;32m✓ \(.subtype // "done")\u001b[0m \u001b[90mduration=\(.duration_ms // 0)ms turns=\(.num_turns // 0) cost=$\(.total_cost_usd // 0)\u001b[0m"
            else
                empty
            end
        ')

    kill "$WATCHER_PID" 2>/dev/null || true
    wait "$WATCHER_PID" 2>/dev/null || true
    WATCHER_PID=""

    # Release the task-execution slot now that claude has finished — frees it
    # up for the broker to grant to the next-highest-priority waiting repo.
    release_task_slot

    # Captured here, before ITER_STARTED_AT is reset to 0 below for the live
    # status display.
    ITER_ELAPSED_SECONDS=$(( $(date +%s) - ITER_STARTED_AT ))

    echo ""

    RESULT_JSON=$(grep '^{' "$RAWFILE" | jq -c 'select(.type == "result")' 2>/dev/null | tail -1 || echo "{}")
    # This run's own Claude session_id (present on every stream-json event,
    # not just "result") — captured unconditionally so the rate-limit
    # handling below can persist it if this run itself gets cut short.
    RUN_SESSION_ID=$(grep '^{' "$RAWFILE" 2>/dev/null | jq -r 'select(.session_id != null) | .session_id' 2>/dev/null | tail -1 || echo "")

    # If this run was itself a --resume attempt and Claude could not find that
    # session (expired/pruned/never existed), the stream-json "result" event
    # is an immediate error_during_execution with num_turns=0 and the SAME
    # session id we asked it to resume, not a new one. Treating that like an
    # ordinary no-signal cutoff would re-persist that identical dead id as the
    # next Resume-Session marker, so the next pickup fails to resume it again
    # — forever, with zero real work done each time (confirmed live:
    # `claude --resume <bogus-uuid>` exits 0 with exactly this shape). Detected
    # here so the no-signal fallback below drops the dead id and starts fresh
    # next time instead of re-resuming it.
    #
    # A second, narrower shape of the same "this session can never work
    # again" outcome: a long-lived resumed session's stored transcript grows
    # past the API's hard 32MB raw-text ceiling, at which point automatic
    # compaction can no longer run and every single --resume of it dies with
    # "Prompt is too long · automatic compaction failed: API Error: 400 too
    # many total text bytes: X > 32000000". Nothing about that is transient —
    # the transcript only ever grows — so the session is permanently dead and
    # must be dropped on the FIRST occurrence rather than left to the
    # No-Signal-Streak circuit breaker below, which needs three consecutive
    # no-signal iterations to trip and so costs three wasted paid iterations
    # at best. Detected against the raw stream-json, not RESULT_JSON, because
    # the message arrives as an error/assistant event rather than in the
    # result event's own fields. Confirmed live on jobscanner-new #3569 and
    # k8s-stack #3539 (ralph-loop task #3743), which between them burned
    # ~1550 no-op iterations this way.
    # Paired with num_turns=0 so an agent that merely *mentions* those strings
    # (one working on ralph-plane.sh itself, say — its tool output lands in
    # the same raw stream) does not get its own healthy session dropped: a
    # session actually over the cap never gets a single real turn in.
    SESSION_OVER_COMPACTION_CAP=false
    if [ "$(echo "$RESULT_JSON" | jq -r '.num_turns // 0')" = "0" ] \
        && grep -qiE 'too many total text bytes|automatic compaction failed' "$RAWFILE" 2>/dev/null; then
        SESSION_OVER_COMPACTION_CAP=true
    fi

    RESUME_FAILED=false
    if [ "$SESSION_OVER_COMPACTION_CAP" = true ]; then
        RESUME_FAILED=true
        echo -e "\033[31m  session ${ITER_RESUME_SESSION_ID:-$RUN_SESSION_ID} is past the API's 32MB transcript/compaction ceiling — permanently un-resumable, dropping it now\033[0m"
        RUN_SESSION_ID=""
        [ -n "$TASK_ID" ] && _drop_session_field "$TASK_ID"
    elif [ -n "$ITER_RESUME_SESSION_ID" ] \
        && [ "$(echo "$RESULT_JSON" | jq -r '.subtype // ""')" = "error_during_execution" ] \
        && [ "$(echo "$RESULT_JSON" | jq -r '.num_turns // 0')" = "0" ]; then
        RESUME_FAILED=true
        echo -e "\033[31m  --resume ${ITER_RESUME_SESSION_ID} failed (session not found) — falling back to a fresh session next pickup\033[0m"
        RUN_SESSION_ID=""
        [ -n "$TASK_ID" ] && _drop_session_field "$TASK_ID"
    fi
    ITER_IN=$(echo "$RESULT_JSON" | jq -r '.usage.input_tokens // 0' || echo "0")
    ITER_CACHE_CREATE=$(echo "$RESULT_JSON" | jq -r '.usage.cache_creation_input_tokens // 0' || echo "0")
    ITER_CACHE_READ=$(echo "$RESULT_JSON" | jq -r '.usage.cache_read_input_tokens // 0' || echo "0")
    ITER_OUT=$(echo "$RESULT_JSON" | jq -r '.usage.output_tokens // 0' || echo "0")
    ITER_COST=$(echo "$RESULT_JSON" | jq -r '.total_cost_usd // 0' || echo "0")
    ITER_CTX_WINDOW=$(echo "$RESULT_JSON" | jq -r 'if .modelUsage != null then ([.modelUsage[]] | first | .contextWindow // 200000) else 200000 end' || echo "200000")
    ITER_TURNS=$(echo "$RESULT_JSON" | jq -r '.num_turns // 0' || echo "0")
    ITER_IN=${ITER_IN:-0}
    ITER_CACHE_CREATE=${ITER_CACHE_CREATE:-0}
    ITER_CACHE_READ=${ITER_CACHE_READ:-0}
    ITER_OUT=${ITER_OUT:-0}
    ITER_COST=${ITER_COST:-0}
    ITER_CTX_WINDOW=${ITER_CTX_WINDOW:-200000}
    ITER_TURNS=${ITER_TURNS:-0}

    # Persist the real context window for the next iteration's live display,
    # and mark this repo idle again now that the claude call has finished.
    LIVE_CTX_WINDOW="$ITER_CTX_WINDOW"
    ITER_STARTED_AT=0
    LIVE_CTX=0
    write_state "idle"

    PEAK_CTX=$(grep '^{' "$RAWFILE" | jq -r '
        select(.type == "assistant") |
        .message.usage |
        ((.input_tokens // 0) + (.cache_creation_input_tokens // 0) + (.cache_read_input_tokens // 0))
    ' 2>/dev/null | sort -n | tail -1 || echo "0")
    PEAK_CTX=${PEAK_CTX:-0}
    if [ "$PEAK_CTX" -gt 0 ] && [ "$ITER_CTX_WINDOW" -gt 0 ]; then
        PEAK_PCT=$(echo "scale=1; $PEAK_CTX * 100 / $ITER_CTX_WINDOW" | bc)
    else
        PEAK_PCT="0"
    fi

    ITER_IN_TOTAL=$((ITER_IN + ITER_CACHE_CREATE + ITER_CACHE_READ))

    ITER_INPUT_TOKENS+=("$ITER_IN_TOTAL")
    ITER_OUTPUT_TOKENS+=("$ITER_OUT")
    ITER_COSTS+=("$ITER_COST")
    ITER_CONTEXTS+=("$PEAK_CTX/$ITER_CTX_WINDOW")
    TOTAL_INPUT=$((TOTAL_INPUT + ITER_IN_TOTAL))
    TOTAL_OUTPUT=$((TOTAL_OUTPUT + ITER_OUT))
    TOTAL_COST=$(echo "$TOTAL_COST + $ITER_COST" | bc)

    printf "\033[90m  tokens: in=%'d  out=%'d  turns=%d  peak ctx: %'d/%'d (%s%%)  cost=\$%s  elapsed=%ds\033[0m\n" \
        "$ITER_IN_TOTAL" "$ITER_OUT" "$ITER_TURNS" "$PEAK_CTX" "$ITER_CTX_WINDOW" "$PEAK_PCT" "$ITER_COST" "$ITER_ELAPSED_SECONDS"

    # Iteration post-mortem: when this iteration ran unusually long or used a
    # lot of context, ask a cheap model to read back its own raw transcript
    # ($RAWFILE) and explain why — repeated/failed tool calls, large file
    # reads, a retry loop, excessive back-and-forth, or simply a large task —
    # so whoever looks at the task afterward (or the Telegram "running long"
    # alert, if it also fired) gets a cause, not just a bare duration/token
    # count. Either RALPH_ANALYZE_SECONDS or RALPH_ANALYZE_TOKENS set to 0
    # disables that trigger; best-effort, never fails the iteration. Both
    # default to 0 as of v62, so this whole block is inert unless a project
    # opts back in via its own .env (see load_env above).
    ANALYSIS_HTML=""
    ANALYZE_REASON=""
    if [ "$RALPH_ANALYZE_SECONDS" -gt 0 ] 2>/dev/null && [ "$ITER_ELAPSED_SECONDS" -ge "$RALPH_ANALYZE_SECONDS" ]; then
        ANALYZE_REASON="ran ${ITER_ELAPSED_SECONDS}s (>= ${RALPH_ANALYZE_SECONDS}s)"
    fi
    if [ "$RALPH_ANALYZE_TOKENS" -gt 0 ] 2>/dev/null && [ "$PEAK_CTX" -ge "$RALPH_ANALYZE_TOKENS" ]; then
        [ -n "$ANALYZE_REASON" ] && ANALYZE_REASON="${ANALYZE_REASON}, "
        ANALYZE_REASON="${ANALYZE_REASON}peak context ${PEAK_CTX} tokens (>= ${RALPH_ANALYZE_TOKENS})"
    fi
    if [ -n "$ANALYZE_REASON" ]; then
        printf "\033[90m[%s] Analyzing why this iteration %s...\033[0m" "$(date +%H:%M:%S)" "$ANALYZE_REASON"
        ANALYZE_MODEL=$(resolve_model_alias "$RALPH_ANALYZE_MODEL")
        ANALYSIS_PROMPT_FILE=$(mktemp)
        {
            echo "You are reviewing one iteration's raw execution transcript (stream-json events, one per line) from an autonomous coding agent. This iteration ${ANALYZE_REASON}. In 2-4 sentences, explain the likely cause — repeated or failed tool calls, large file reads, a retry loop, excessive back-and-forth, or simply a large/complex task — so an operator glancing at the task can decide whether to intervene. Be concise and concrete. No preamble, no markdown headers."
            echo ""
            echo "Transcript excerpt (assistant turns only, truncated to the end):"
            tail -c 400000 "$RAWFILE" 2>/dev/null | grep '^{' | jq -c 'select(.type=="assistant") | {type, content: (.message.content // empty)}' 2>/dev/null
        } > "$ANALYSIS_PROMPT_FILE"
        ANALYSIS_TEXT=$(cat "$ANALYSIS_PROMPT_FILE" | claude --model "$ANALYZE_MODEL" --print --dangerously-skip-permissions 2>/dev/null || echo "")
        rm -f "$ANALYSIS_PROMPT_FILE"
        if [ -n "$ANALYSIS_TEXT" ]; then
            ANALYSIS_HTML="<p><strong>Why this iteration was slow/expensive:</strong> $(printf '%s' "$ANALYSIS_TEXT" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')</p>"
            printf " \033[32mOK\033[0m\n"
        else
            printf " \033[33mskipped\033[0m\n"
        fi
    fi

    # End of iteration: post stats, then move the task to Review (default) or back to
    # Todo — with signal or not. Blocked signals carry their reason (PLANE.md.tpl
    # step 9): TASK_BLOCKED_BY (another task must finish first) and
    # TASK_BLOCKED_RECHECK_AFTER (repeat later) go back to Todo, but only once
    # task-gate confirms a Blocked by:/Recheck-after: gate actually holds the
    # task — see BLOCK_UNGATED below. TASK_BLOCKED_NEED_HUMAN (questions, a
    # human decision/approval) goes to Review. Bare TASK_BLOCKED is the
    # pre-v141 signal, still emitted by projects whose PLANE.md has not been
    # re-rendered: handled like TASK_BLOCKED_BY, gate check included.
    TASK_BLOCKED=false
    TASK_NEED_HUMAN=false
    BLOCK_REASON=""
    if grep -q '<promise>TASK_BLOCKED_NEED_HUMAN</promise>' "$TMPFILE"; then
        TASK_NEED_HUMAN=true
        BLOCK_REASON="need-human"
    elif grep -q '<promise>TASK_BLOCKED_BY</promise>' "$TMPFILE"; then
        TASK_BLOCKED=true
        BLOCK_REASON="blocked-by"
    elif grep -q '<promise>TASK_BLOCKED_RECHECK_AFTER</promise>' "$TMPFILE"; then
        TASK_BLOCKED=true
        BLOCK_REASON="recheck-after"
    elif grep -q '<promise>TASK_BLOCKED</promise>' "$TMPFILE"; then
        TASK_BLOCKED=true
        BLOCK_REASON="legacy"
    fi
    TASK_DONE_SIGNAL=false
    if grep -q '<promise>TASK_DONE</promise>' "$TMPFILE"; then
        TASK_DONE_SIGNAL=true
    fi

    # Session-limit failure: neither promise fired, and the raw stream shows
    # the API rejecting a request on rate-limit grounds — the subscription's
    # usage limit was hit mid-iteration, not caught by the pre-iteration
    # check_claude_limits gate above (which only checks before an iteration
    # starts). Treated like TASK_BLOCKED (→ Todo, not Review), and (like the
    # NO_SIGNAL case below) persists RUN_SESSION_ID so the next pickup resumes
    # this exact Claude session (see ITER_RESUME_SESSION_ID/--resume above)
    # instead of restarting cold.
    RATE_LIMITED=false
    if [ "$TASK_BLOCKED" = false ] && [ "$TASK_NEED_HUMAN" = false ] && [ "$TASK_DONE_SIGNAL" = false ]; then
        if grep '^{' "$RAWFILE" 2>/dev/null | jq -e '
            select(.type == "rate_limit_event") | (.rate_limit_info.status // "") | test("reject"; "i")
        ' >/dev/null 2>&1; then
            RATE_LIMITED=true
        fi
    fi

    # True "no signal" fallback: neither promise fired, and not a rate-limit
    # cutoff either — the claude subprocess's stdout pipe closed (it actually
    # exited) without ever emitting TASK_DONE/TASK_BLOCKED. An earlier version
    # of this fix tried to tell "aborted with nothing to review" apart from
    # "aborted after work was already pushed" by re-fetching the description
    # and checking for a Branch: tag, routing to Todo only when one was
    # absent — but plenty of legitimate tasks never get a branch at all (see
    # step 1: a task needing no repository changes skips branch/PR entirely
    # and finishes via TASK_DONE alone), so "no branch" is not a reliable
    # stand-in for "nothing happened" (operator feedback on this very task,
    # #1556, live). Simpler and more robust: treat *every* true no-signal
    # outcome the same way RATE_LIMITED already is — move to Todo and, if a
    # session id was captured, persist it as Resume-Session so the next
    # pickup reconnects to the exact same Claude conversation (--resume)
    # instead of the loop trying to infer a finished/unfinished state from
    # artifacts. This is what actually addresses task #1533's failure mode:
    # the agent had backgrounded a test run and was mid-wait when the turn
    # ended — resuming that same session lets it pick back up, check the
    # real result, and finish properly (commit/push/create-pr/promise)
    # instead of losing that context and starting cold.
    NO_SIGNAL=false
    if [ "$TASK_BLOCKED" = false ] && [ "$TASK_NEED_HUMAN" = false ] && [ "$TASK_DONE_SIGNAL" = false ] && [ "$RATE_LIMITED" = false ]; then
        NO_SIGNAL=true
    fi

    # Blocked-signal gate check: a task moved back to Todo is skipped by
    # next-task only while a Blocked by:/Recheck-after: gate holds it. With
    # no gate (the agent forgot the marker, named a blocker that is already
    # resolved, or was really waiting on a human) it is re-picked by the very
    # next iteration, its session resumed just to say "still blocked" again —
    # jobscanner-new #3569 did that ~1300 times over 2026-12-09..12 at up to
    # ~400k context per resume, using most of a week's subscription limit.
    # So an ungated blocked signal goes to Review instead, where a human sees
    # it. A failed lookup keeps the signal's own Todo routing (a Plane outage
    # also stalls next-task, so it cannot turn into a loop by itself).
    BLOCK_UNGATED=false
    if [ "$TASK_BLOCKED" = true ] && [ -n "$TASK_ID" ]; then
        GATE_JSON=$("$RALPH_DIR/plane.sh" task-gate "$TASK_ID" 2>/dev/null) || GATE_JSON=""
        if [ "$(printf '%s' "$GATE_JSON" | jq -r '.gated // empty' 2>/dev/null)" = "false" ]; then
            BLOCK_UNGATED=true
            TASK_BLOCKED=false
            echo -e "\033[33m  ${BLOCK_REASON} signal but no Blocked by:/Recheck-after: gate holds task ${TASK_ID} — moving it to Review instead of Todo\033[0m"
        elif [ -z "$GATE_JSON" ]; then
            echo -e "\033[33m  task-gate lookup failed for ${TASK_ID} — trusting the ${BLOCK_REASON} signal (→ Todo)\033[0m"
        fi
    fi

    # Stuck-blocked circuit breaker: BLOCK_UNGATED above only catches a
    # signal that is *currently* ungated — it has no memory across
    # iterations, so a resumed session that keeps asserting the exact same
    # stale TASK_BLOCKED_* conclusion every time (without the task-gate
    # lookup ever reporting "ungated", whether because the gate state is
    # genuinely slow to reflect reality, the resumed session never
    # refreshes the marker it is relying on, or the lookup itself is wrong)
    # has no cap, unlike NO_SIGNAL_STREAK below. Also, regardless of what
    # task-gate says, _record_session a few lines down unconditionally
    # re-persists this run's session id even for a plain TASK_BLOCKED
    # outcome — nothing ever drops it on this path the way STUCK_RESUME
    # drops a dead no-signal session, so the same resumed session keeps
    # getting --resume'd (and keeps growing the next iteration's input
    # tokens/cost) for as long as it keeps emitting the same signal.
    # Confirmed live on jobscanner-new #3599 ("Still blocked on #3580",
    # ralph-loop task #3780): template v141 added the task-gate check
    # specifically for this task (named in its own CHANGELOG entry) and it
    # still looped roughly 330 more times after v141 was deployed and
    # self-updated into the running loop, well past the point its named
    # blocker (#3580) had already been cancelled. Track consecutive
    # TASK_BLOCKED_* outcomes from the same resumed session chain via a
    # "Blocked-Streak: <n>" marker (same pattern as No-Signal-Streak) and
    # force the task to Review once it reaches RALPH_BLOCKED_RESUME_LIMIT
    # (default 3, same threshold NO_SIGNAL_STREAK_LIMIT uses) regardless of
    # what task-gate just said — a session that cannot make progress on
    # being resumed is exactly the case NO_SIGNAL_STREAK already treats as
    # stuck; this just extends that same judgment to the TASK_BLOCKED_*
    # signals, which were otherwise exempt from it.
    BLOCKED_STREAK_LIMIT="${RALPH_BLOCKED_RESUME_LIMIT:-3}"
    BLOCKED_STREAK=0
    STUCK_BLOCKED=false
    if [ "$TASK_BLOCKED" = true ]; then
        BLOCKED_MARKER_STREAK=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
            | grep -ioP '(?<=blocked-streak:)[[:space:]]*\K[0-9]+' | tail -1 || echo "")
        [ -z "$BLOCKED_MARKER_STREAK" ] && BLOCKED_MARKER_STREAK=0
        if [ -n "$ITER_RESUME_SESSION_ID" ]; then
            BLOCKED_STREAK=$((BLOCKED_MARKER_STREAK + 1))
        else
            BLOCKED_STREAK=1
        fi
        if [ "$BLOCKED_STREAK" -ge "$BLOCKED_STREAK_LIMIT" ]; then
            STUCK_BLOCKED=true
            TASK_BLOCKED=false
            RUN_SESSION_ID=""
            [ -n "$TASK_ID" ] && _drop_session_field "$TASK_ID"
            echo -e "\033[31m  same ${BLOCK_REASON} signal resumed ${BLOCKED_STREAK} times in a row with no progress — moving task ${TASK_ID} to Review instead of Todo, regardless of task-gate\033[0m"
        fi
    fi

    # Stuck-resume circuit breaker: the NO_SIGNAL resume feature above exists
    # for a transient case (the agent was legitimately mid-wait on a
    # backgrounded command when its process died) and expects the resumed
    # session to pick back up and finish within a retry or two. It has no
    # built-in limit, though, so a session that is simply dead (crashed, or
    # stuck repeating the same unproductive step every time) gets resumed
    # forever — each retry resending the whole accumulated conversation as
    # input tokens for a growing cost, with nothing new produced. Confirmed
    # live on task #2509 (ats-php): a session that crashed right after
    # `set-pr` (the actual work was already done) got resumed ~150 times over
    # ~9 hours, cost climbing from ~$85 to ~$183, before a fresh session
    # finally verified the PR was complete and closed the task out — see
    # ralph-loop task #2619. Track consecutive no-signal outcomes that
    # happened *while resuming the same session chain* via a
    # "No-Signal-Streak: <n>" description marker (same pattern as
    # Resume-Session/Resume-Cwd below) and, once it reaches
    # RALPH_NO_SIGNAL_RESUME_LIMIT (default 3), stop resuming: drop the
    # session so the next pickup starts fresh instead of retrying a dead one
    # again. A no-signal outcome on a run that was NOT itself a resume starts
    # the streak at 1 rather than tripping the breaker immediately.
    NO_SIGNAL_STREAK_LIMIT="${RALPH_NO_SIGNAL_RESUME_LIMIT:-3}"
    NO_SIGNAL_STREAK=0
    STUCK_RESUME=false
    if [ "$NO_SIGNAL" = true ] && [ "$RESUME_FAILED" = false ]; then
        RESUME_MARKER_STREAK=$(echo "$TASK_JSON" | jq -r '.description_html // ""' \
            | grep -ioP '(?<=no-signal-streak:)[[:space:]]*\K[0-9]+' | tail -1 || echo "")
        [ -z "$RESUME_MARKER_STREAK" ] && RESUME_MARKER_STREAK=0
        if [ -n "$ITER_RESUME_SESSION_ID" ]; then
            NO_SIGNAL_STREAK=$((RESUME_MARKER_STREAK + 1))
        else
            NO_SIGNAL_STREAK=1
        fi
        if [ "$NO_SIGNAL_STREAK" -ge "$NO_SIGNAL_STREAK_LIMIT" ]; then
            STUCK_RESUME=true
            echo -e "\033[31m  resumed session ${ITER_RESUME_SESSION_ID:-$RUN_SESSION_ID} produced no signal ${NO_SIGNAL_STREAK} times in a row — dropping it, next pickup starts fresh\033[0m"
            RUN_SESSION_ID=""
            [ -n "$TASK_ID" ] && _drop_session_field "$TASK_ID"
        fi
    fi

    if [ -n "$TASK_ID" ]; then
        # Clear any Resume-Session/Resume-Cwd marker left by an earlier
        # iteration, whatever this run's own outcome (done, blocked, or
        # no-signal again) — not only when this run was itself resuming, since
        # a marker can survive a run that never resumed. _record_session right
        # after unconditionally re-records this run's own session (and
        # current project path) as the next pickup's resume candidate; a
        # further Resume-Session marker is appended below only for the
        # rate-limit/no-signal cases that also want the explicit stats-comment
        # messaging about it.
        _clear_resume_marker "$TASK_ID" || true
        _record_session "$TASK_ID" "$RUN_SESSION_ID"

        NEXT_STATE_LABEL="Review"
        if [ "$TASK_BLOCKED" = true ] || [ "$RATE_LIMITED" = true ] || [ "$NO_SIGNAL" = true ]; then
            NEXT_STATE_LABEL="Todo"
        fi
        printf "\033[90m[%s] Finishing task %s (→ %s)...\033[0m" "$(date +%H:%M:%S)" "$TASK_ID" "$NEXT_STATE_LABEL"
        # Upload this iteration's logs (ANSI-stripped) to a SECRET GitHub gist.
        LOG_TXT=$(mktemp)
        {
            echo "Ralph (Plane.so) — task #${TASK_SEQ}: ${TASK_NAME}"
            echo "task id: ${TASK_ID}"
            echo "iteration: ${ITERATION}   date: $(date '+%Y-%m-%d %H:%M:%S')"
            echo "stats: in=${ITER_IN_TOTAL} out=${ITER_OUT} turns=${ITER_TURNS} peak_ctx=${PEAK_CTX}/${ITER_CTX_WINDOW} (${PEAK_PCT}%) cost=\$${ITER_COST}"
            echo "============================================================"
            echo ""
            sed 's/\x1b\[[0-9;]*m//g' "$TMPFILE" 2>/dev/null || true
        } > "$LOG_TXT"
        GIST_NAME="ralph-task-${TASK_SEQ}-iter-${ITERATION}.log"
        GIST_URL=$(gh gist create --filename "$GIST_NAME" --desc "Ralph logs — task #${TASK_SEQ} iter ${ITERATION} (secret)" - < "$LOG_TXT" 2>/dev/null | tail -1 || echo "")
        rm -f "$LOG_TXT"

        # Post stats (+ secret log link if the gist was created) and move the task.
        ITER_COMMENT="<p><code>model=${ITER_MODEL}</code> <code>effort=${ITER_EFFORT}</code> <code>in=${ITER_IN_TOTAL}</code> <code>out=${ITER_OUT}</code> <code>turns=${ITER_TURNS}</code> <code>peak_ctx=${PEAK_CTX}/${ITER_CTX_WINDOW} (${PEAK_PCT}%)</code> <code>cost=\$${ITER_COST}</code> <code>elapsed=${ITER_ELAPSED_SECONDS}s</code> <code>session=${RUN_SESSION_ID:-none}</code></p>${ANALYSIS_HTML}"
        if [ -n "$GIST_URL" ]; then
            ITER_COMMENT="${ITER_COMMENT}<p>Ralph logs (secret gist): <a href=\"${GIST_URL}\">${GIST_URL}</a></p>"
        fi
        if [ "$RATE_LIMITED" = true ]; then
            if [ -n "$RUN_SESSION_ID" ]; then
                _persist_resume_session "$TASK_ID" "$RUN_SESSION_ID"
                ITER_COMMENT="${ITER_COMMENT}<p>⏱ Hit the Claude usage limit mid-iteration — moved back to Todo; the next pickup will resume this exact Claude session (<code>${RUN_SESSION_ID}</code>) instead of starting cold.</p>"
            else
                ITER_COMMENT="${ITER_COMMENT}<p>⏱ Hit the Claude usage limit mid-iteration — moved back to Todo. No session id was captured to resume from, so the next pickup starts a fresh session.</p>"
            fi
        fi
        if [ "$TASK_NEED_HUMAN" = true ]; then
            ITER_COMMENT="${ITER_COMMENT}<p>🙋 Agent needs a human (TASK_BLOCKED_NEED_HUMAN) — moved to Review. See its comment above for the question/decision; move the task back to Todo once answered.</p>"
        fi
        if [ "$BLOCK_UNGATED" = true ]; then
            ITER_COMMENT="${ITER_COMMENT}<p>⚠ Agent signaled ${BLOCK_REASON} but no unresolved <code>Blocked by: #&lt;seq&gt;</code> or future <code>Recheck-after:</code> is on this task, so Todo would re-pick it immediately — moved to Review instead. Add the missing gate (or answer what it is waiting for) and move it back to Todo.</p>"
        fi
        if [ "$STUCK_BLOCKED" = true ]; then
            ITER_COMMENT="${ITER_COMMENT}<p>⚠ Resumed the same Claude session and got the same ${BLOCK_REASON} signal ${BLOCKED_STREAK} times in a row with no progress — this looks like a stuck session repeating a stale conclusion, not a real, currently-held gate. Dropping the session and moving to Review instead of Todo; re-check whether this is actually still blocked before moving it back.</p>"
        fi
        if [ "$TASK_BLOCKED" = true ]; then
            printf '<p>Blocked-Streak: %s</p>' "$BLOCKED_STREAK" | "$RALPH_DIR/plane.sh" append-description "$TASK_ID" >/dev/null 2>&1 || true
        fi
        if [ "$NO_SIGNAL" = true ]; then
            if [ "$SESSION_OVER_COMPACTION_CAP" = true ]; then
                ITER_COMMENT="${ITER_COMMENT}<p>⚠ Claude session <code>${ITER_RESUME_SESSION_ID:-$RUN_SESSION_ID}</code> has grown past the API's 32MB transcript ceiling, so automatic compaction can no longer run and every resume of it fails immediately (<code>too many total text bytes</code>). It is permanently un-resumable — dropped it right away; the next pickup starts a fresh session. Moved back to Todo.</p>"
            elif [ "$RESUME_FAILED" = true ]; then
                ITER_COMMENT="${ITER_COMMENT}<p>⚠ Could not resume the previous Claude session (<code>${ITER_RESUME_SESSION_ID}</code>) — it was no longer available. Moved back to Todo; the next pickup starts a fresh session instead of retrying the same dead one.</p>"
            elif [ "$STUCK_RESUME" = true ]; then
                ITER_COMMENT="${ITER_COMMENT}<p>⚠ Resumed the same Claude session ${NO_SIGNAL_STREAK} times in a row with no TASK_DONE/TASK_BLOCKED_* signal each time — this looks like a permanently stuck/crashed session, not a transient mid-wait. Dropping it; the next pickup starts a fresh session instead of resuming it again. See the gist log above for what the agent was doing when it stopped.</p>"
            elif [ -n "$RUN_SESSION_ID" ]; then
                _persist_resume_session "$TASK_ID" "$RUN_SESSION_ID"
                printf '<p>No-Signal-Streak: %s</p>' "$NO_SIGNAL_STREAK" | "$RALPH_DIR/plane.sh" append-description "$TASK_ID" >/dev/null 2>&1 || true
                ITER_COMMENT="${ITER_COMMENT}<p>⚠ Iteration ended with no TASK_DONE/TASK_BLOCKED_* signal (${NO_SIGNAL_STREAK}/${NO_SIGNAL_STREAK_LIMIT} consecutive) — moved back to Todo; the next pickup will resume this exact Claude session (<code>${RUN_SESSION_ID}</code>) instead of starting cold, so it can pick back up (e.g. check on a backgrounded command it was mid-wait on) and finish properly. See the gist log above for what the agent was doing when it stopped.</p>"
            else
                ITER_COMMENT="${ITER_COMMENT}<p>⚠ Iteration ended with no TASK_DONE/TASK_BLOCKED_* signal and no session id was captured — moved back to Todo; the next pickup starts a fresh session. See the gist log above for what the agent was doing when it stopped.</p>"
            fi
        fi
        "$RALPH_DIR/plane.sh" add-comment "$TASK_ID" "$ITER_COMMENT" 2>/dev/null || true
        _record_last_comment_id "$TASK_ID"
        if [ "$TASK_BLOCKED" = true ] || [ "$RATE_LIMITED" = true ] || [ "$NO_SIGNAL" = true ]; then
            "$RALPH_DIR/plane.sh" set-todo "$TASK_ID" 2>/dev/null || true
        else
            "$RALPH_DIR/plane.sh" set-review "$TASK_ID" 2>/dev/null || true
        fi
        printf " \033[32mOK\033[0m\n"
    fi

    rm -f "$PROMPT_INPUT"

    cleanup_docker_containers

    # Count this iteration toward RALPH_MAX_ITERATIONS_PER_DAY regardless of
    # outcome (blocked/done/rate-limited/no-signal) — one claude call = one
    # iteration.
    _increment_daily_iteration_count

    if [ "$TASK_BLOCKED" = true ]; then
        rm -f "$TMPFILE"
        echo ""
        echo -e "\033[90m[$(date +%H:%M:%S)]\033[0m \033[1;33m── Task ${TASK_ID} blocked (${BLOCK_REASON}) — moved back to Todo. Starting fresh session (iteration $ITERATION) ──\033[0m"
        echo ""
        continue
    fi
    if [ "$TASK_NEED_HUMAN" = true ] || [ "$BLOCK_UNGATED" = true ] || [ "$STUCK_BLOCKED" = true ]; then
        rm -f "$TMPFILE"
        echo ""
        echo -e "\033[90m[$(date +%H:%M:%S)]\033[0m \033[1;33m── Task ${TASK_ID} needs a human (${BLOCK_REASON}$([ "$BLOCK_UNGATED" = true ] && echo ', no gate')$([ "$STUCK_BLOCKED" = true ] && echo ', stuck resume')) — moved to Review. Starting fresh session (iteration $ITERATION) ──\033[0m"
        echo ""
        continue
    fi
    if [ "$RATE_LIMITED" = true ]; then
        rm -f "$TMPFILE"
        echo ""
        echo -e "\033[90m[$(date +%H:%M:%S)]\033[0m \033[1;33m── Task ${TASK_ID} hit the usage limit — moved back to Todo${RUN_SESSION_ID:+, will resume session ${RUN_SESSION_ID}}. Starting fresh session (iteration $ITERATION) ──\033[0m"
        echo ""
        continue
    fi
    if [ "$TASK_DONE_SIGNAL" = true ]; then
        rm -f "$TMPFILE"
        echo ""
        echo -e "\033[90m[$(date +%H:%M:%S)]\033[0m \033[1;33m── Task ${TASK_ID} done. Starting fresh session (iteration $ITERATION) ──\033[0m"
        echo ""
        continue
    fi
    if [ "$NO_SIGNAL" = true ]; then
        rm -f "$TMPFILE"
        echo ""
        echo -e "\033[90m[$(date +%H:%M:%S)]\033[0m \033[1;31m── Task ${TASK_ID} ended with no signal — moved back to Todo${RUN_SESSION_ID:+, will resume session ${RUN_SESSION_ID}}. Starting fresh session (iteration $ITERATION) ──\033[0m"
        echo ""
        continue
    fi
    rm -f "$TMPFILE"
    echo ""
    echo -e "\033[90m[$(date +%H:%M:%S)]\033[0m \033[1;31m── Iteration $ITERATION finished — task ${TASK_ID} (no signal) ──\033[0m"
    echo ""
done

print_usage_summary
exit 0
