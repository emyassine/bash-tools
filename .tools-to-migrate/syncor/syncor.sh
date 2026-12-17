#!/usr/bin/env bash
set -euo pipefail

# ----------------------------------------------------------------------------
# syncor.sh
#
# Fetch the repos belonging to your entities (your user + your orgs) and put
# them in their own folders WITHOUT ever crushing local data.
#
# Config  : ./syncor.json (in the current working directory)
# Token   : env GITHUB_TOKEN > env GT > GITHUB_TOKEN in the config file
#
# Usage examples:
#   ./syncor.sh                      # normal run
#   ./syncor.sh --dry-run            # show the plan and refresh reports; repos stay untouched
#   ./syncor.sh --only my-org        # only one entity
#   GT="ghp_xxx" ./syncor.sh         # inject the token for this run only
#   GITHUB_TOKEN="ghp_xxx" ./syncor.sh
# ----------------------------------------------------------------------------

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"
CONF_FILE="${PWD}/syncor.json"
ORIGINAL_ARGS=("$@")

# Remember what was injected from the environment BEFORE the config is read,
# so that the environment always wins over the config file.
ENV_TOKEN="${GITHUB_TOKEN:-${GT:-}}"
ENV_PROJECTS_DIR="${PROJECTS_DIR:-}"
CLI_PROJECTS_DIR=""

DRY_RUN=0
ONLY_ENTITY=""
FORCE_NO_COLOR=0

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [options]

Options:
  -n, --dry-run        Show plan and refresh reports; leave repositories untouched
  -o, --only NAME      Only process the entity NAME (ex: my-org)
  -d, --projects-dir DIR  Where repos go (default: current directory)
      --no-color       Disable colors
  -h, --help           Show this help

Config file : ${CONF_FILE}
Reports     : <entity destination>/syncor.report.txt (refreshed every run)
Projects dir: --projects-dir > env PROJECTS_DIR > config > current directory
Token order : env GITHUB_TOKEN, then env GT, then the config file
Example     : GT="ghp_xxx" ${SCRIPT_NAME} --dry-run
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)    usage; exit 0 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -o|--only)
            [[ $# -ge 2 ]] || { printf '[ERROR] %s\n' '--only needs a value' >&2; exit 2; }
            ONLY_ENTITY="$2"; shift 2 ;;
        -d|--projects-dir)
            [[ $# -ge 2 ]] || { printf '[ERROR] %s\n' '--projects-dir needs a value' >&2; exit 2; }
            CLI_PROJECTS_DIR="$2"; shift 2 ;;
        --no-color)   FORCE_NO_COLOR=1; shift ;;
        *) printf '[ERROR] Unknown option %q (try --help)\n' "$1" >&2; exit 2 ;;
    esac
done

# Enable ANSI colors only when stdout is a TTY and color output is not disabled
if [[ -t 1 && -z "${NO_COLOR:-}" && "${CLICOLOR:-1}" != 0 && "$FORCE_NO_COLOR" == 0 ]]; then
    RESET=$'\033[0m'; BOLD=$'\033[1m'; DIM=$'\033[2m'
    RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'
    BLUE=$'\033[34m'; CYAN=$'\033[36m'; MAGENTA=$'\033[35m'
else
    RESET=''; BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''
    BLUE=''; CYAN=''; MAGENTA=''
fi

log_lines() {
    local color="$1" label="$2" message="$3" first=1 line
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$first" == 1 ]]; then
            printf '%s%s%s %s\n' "$color" "$label" "$RESET" "$line"
            first=0
        else
            # Reserve the width of the longest severity label, [WARNING], plus a space.
            printf '          %s\n' "$line"
        fi
    done <<< "$message"
}
error() { log_lines "${RED}${BOLD}" '[ERROR]' "$*" >&2; }
info()  { log_lines "$BLUE" '[INFO]' "$*"; }
ok()    { log_lines "$GREEN" '[OK]' "$*"; }
warn()  { log_lines "$YELLOW" '[WARNING]' "$*"; }
step()  { printf '\n%s%s== %s ==%s\n' "$BOLD" "$CYAN" "$*" "$RESET"; }
say()   { printf '%s\n' "$*"; }
die()   { error "$*"; exit 1; }

# ----------------------------------------------------------------------------
# Banner
# ----------------------------------------------------------------------------
print_banner() {
    printf '%s' "$MAGENTA"
    cat <<'EOF'
  ____
 / ___| _   _ _ __   ___ ___  _ __
 \___ \| | | | '_ \ / __/ _ \| '__|
  ___) | |_| | | | | (_| (_) | |
 |____/ \__, |_| |_|\___\___/|_|
        |___/
EOF
    printf '%s' "$RESET"
    say "  ${DIM}Your repos, everywhere, and nothing gets crushed. Promise.${RESET}"
}

# ----------------------------------------------------------------------------
# Required tools
# ----------------------------------------------------------------------------
need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

need_cmd git
need_cmd curl
need_cmd base64
need_cmd jq

# ----------------------------------------------------------------------------
# JSON config: generate it when missing, then read it with jq
# ----------------------------------------------------------------------------
generate_config() {
    jq -n '{projects_dir:"", github_token:"", entities:[]}' > "$CONF_FILE"
    chmod 600 "$CONF_FILE"
}

CONF_STATE="found"
if [[ ! -f "$CONF_FILE" ]]; then
    generate_config
    CONF_STATE="just created"
fi

# Read and validate JSON config. Environment values still override config.
if ! jq -e 'type == "object" and ((.entities // []) | type == "array")' "$CONF_FILE" >/dev/null; then
    die "Invalid JSON config in ${CONF_FILE} (expected an object with an entities array)"
fi
CONFIG_PROJECTS_DIR="$(jq -r '.projects_dir // empty' "$CONF_FILE")"
CONFIG_TOKEN="$(jq -r '.github_token // empty' "$CONF_FILE")"
mapfile -t ENTITY_LINES < <(jq -r '.entities[]? | [.name // "", .kind // "", .folder // ""] | @tsv' "$CONF_FILE")

# Environment wins over the config file
PROJECTS_DIR="$CONFIG_PROJECTS_DIR"
if [[ -n "$ENV_PROJECTS_DIR" ]]; then
    PROJECTS_DIR="$ENV_PROJECTS_DIR"
fi
if [[ -n "$CLI_PROJECTS_DIR" ]]; then
    PROJECTS_DIR="$CLI_PROJECTS_DIR"
fi
[[ -n "$PROJECTS_DIR" ]] || PROJECTS_DIR="$PWD"

TOKEN=""
TOKEN_SRC="none"
if [[ -n "$ENV_TOKEN" ]]; then
    TOKEN="$ENV_TOKEN"; TOKEN_SRC="environment (GITHUB_TOKEN or GT)"
elif [[ -n "$CONFIG_TOKEN" ]]; then
    TOKEN="$CONFIG_TOKEN"; TOKEN_SRC="config file"
fi

mask_token() {
    local t="$1"
    if [[ -z "$t" ]]; then printf '(none)'; return; fi
    printf '%s...(%d chars)' "${t:0:4}" "${#t}"
}

# ----------------------------------------------------------------------------
# Parse entities
# ----------------------------------------------------------------------------
E_NAME=(); E_KIND=(); E_DIR=(); E_LIST=(); E_OK=()

for line in "${ENTITY_LINES[@]}"; do
    IFS=$'\t' read -r e_name e_kind e_dir <<< "$line"
    [[ -n "${e_name:-}" && -n "${e_kind:-}" && -n "${e_dir:-}" ]] \
        || die "Bad entity entry in ${CONF_FILE} (expected name, kind, and folder)"
    [[ "$e_kind" == "org" || "$e_kind" == "user" ]] \
        || die "Bad kind '${e_kind}' for '${e_name}' in ${CONF_FILE} (use org or user)"
    if [[ -n "$ONLY_ENTITY" && "$e_name" != "$ONLY_ENTITY" ]]; then
        continue
    fi
    E_NAME+=("$e_name"); E_KIND+=("$e_kind"); E_DIR+=("$e_dir")
    E_LIST+=(""); E_OK+=(1)
done

if [[ ${#E_NAME[@]} -eq 0 ]]; then
    if [[ -n "$ONLY_ENTITY" ]]; then
        die "Entity '${ONLY_ENTITY}' not found in ${CONF_FILE}"
    fi
    if [[ "$CONF_STATE" == "just created" ]]; then
        info "Hi! First run, so I created a fresh config for you:
${CONF_FILE}
Keep this file private if you add a GitHub token (permissions are set to 600).
It has no entities yet. Add objects to the entities array, then run me again.
Reports will be written inside each configured entity destination."
        exit 0
    fi
    warn "No entities configured in ${CONF_FILE}.
Add objects to the entities array before syncing. No sync or entity reports were produced."
    exit 0
fi

# ----------------------------------------------------------------------------
# Auth + git behaviour
# ----------------------------------------------------------------------------
auth_args=()
if [[ -n "$TOKEN" ]]; then
    auth_args=(-H "Authorization: Bearer ${TOKEN}")
    basic_auth="$(printf 'x-access-token:%s' "$TOKEN" | base64 -w 0)"
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="http.https://github.com/.extraheader"
    export GIT_CONFIG_VALUE_0="Authorization: Basic ${basic_auth}"
fi

# Never hang on a password prompt, abort stalled transfers (< 1KB/s for 60s)
export GIT_TERMINAL_PROMPT=0
export GIT_HTTP_LOW_SPEED_LIMIT=1000
export GIT_HTTP_LOW_SPEED_TIME=60

# ----------------------------------------------------------------------------
# Counters, interrupt handling, summary
# ----------------------------------------------------------------------------
C_CLONED=0; C_UPDATED=0; C_UPTODATE=0; C_SKIPPED=0; C_FAILED=0
CURRENT_PARTIAL=""
START_TS=$SECONDS

print_summary() {
    local elapsed=$((SECONDS - START_TS))
    step "Summary"
    say "  Cloned (new)        : ${C_CLONED}"
    say "  Fast-forwarded      : ${C_UPDATED}"
    say "  Already up to date  : ${C_UPTODATE}"
    say "  Skipped (protected) : ${C_SKIPPED}"
    say "  Failed              : ${C_FAILED}"
    say "  Time                : ${elapsed}s"
}

on_interrupt() {
    printf '\n'
    warn "Interrupted (Ctrl-C). No worries, nothing local was overwritten."
    if [[ -n "$CURRENT_PARTIAL" && -d "$CURRENT_PARTIAL" ]]; then
        rm -rf -- "$CURRENT_PARTIAL"
        warn "Removed the half-downloaded clone: ${CURRENT_PARTIAL}"
        warn "Just run me again, I will redo that one from scratch."
    fi
    if declare -F refresh_reports >/dev/null; then
        refresh_reports "interrupted"
    fi
    print_summary
    exit 130
}
# ----------------------------------------------------------------------------
# GitHub API
# ----------------------------------------------------------------------------
API_BODY=""
API_CODE=""

# GET an API url, set API_BODY and API_CODE, return 0 only on HTTP 2xx
api_get() {
    local resp
    if ! resp="$(curl -sSL --max-time 40 -w $'\n%{http_code}' \
            -H "Accept: application/vnd.github+json" \
            ${auth_args[@]+"${auth_args[@]}"} "$1" 2>&1)"; then
        API_CODE="000"; API_BODY="$resp"
        return 1
    fi
    API_CODE="${resp##*$'\n'}"
    API_BODY="${resp%$'\n'*}"
    [[ "$API_CODE" == 2* ]]
}

# Number of items in the JSON array on stdin (raw page size, for pagination)
json_len() {
    jq 'length'
}

# Read a JSON array on stdin, print "name<TAB>clone_url<TAB>private<TAB>owner" per repo.
# Optional $1: keep only repos whose owner login equals it (case-insensitive).
parse_repos() {
    local owner="${1:-}"
    jq -r --arg owner "$owner" '.[]
        | select($owner == "" or ((.owner.login // "") | ascii_downcase) == ($owner | ascii_downcase))
        | [(.name // ""), (.clone_url // ""), ((.private // false) | tostring), (.owner.login // "")]
        | select(.[0] != "" and .[1] != "") | @tsv'
}

explain_api_error() {
    local entity="$1"
    case "$API_CODE" in
        000) warn "Network problem while asking GitHub about '${entity}' (is the connection up?)" >&2 ;;
        401) warn "GitHub says the token is invalid or expired (HTTP 401). Check it in ${CONF_FILE}" >&2 ;;
        403) warn "GitHub refused (HTTP 403): rate limit hit or token lacks permission. A token raises the limit a lot." >&2 ;;
        404) warn "Entity '${entity}' not found (HTTP 404). Typo, or private and the token has no access?" >&2 ;;
        *)   warn "GitHub answered HTTP ${API_CODE} for '${entity}'" >&2 ;;
    esac
}

# Walk every page of an API list url. $1 base url, $2 owner filter (or ""),
# $3 entity name (for error messages). Prints name, URL, privacy, owner columns.
fetch_paged() {
    local base="$1" owner="$2" entity="$3" page=1 raw chunk out=""
    while :; do
        if ! api_get "${base}&page=${page}"; then
            explain_api_error "$entity"
            return 1
        fi
        raw="$(printf '%s' "$API_BODY" | json_len)"
        chunk="$(printf '%s' "$API_BODY" | parse_repos "$owner")"
        if [[ -n "$chunk" ]]; then
            out+="${chunk}"$'\n'
        fi
        if [[ "$raw" -lt 100 ]]; then
            break
        fi
        page=$((page + 1))
    done
    printf '%s' "$out"
}

# Print the repos of an entity, private ones included when the token allows it
fetch_entity_repos() {
    local entity="$1" kind="$2" owned="" public="" contributed=""
    if [[ "$kind" == "org" ]]; then
        fetch_paged "https://api.github.com/orgs/${entity}/repos?per_page=100&type=all" "" "$entity"
    elif [[ -n "$TOKEN" ]]; then
        # Include private repos owned by this user, then add public repos from
        # their profile (which can also include repositories they contribute to).
        if ! owned="$(fetch_paged "https://api.github.com/user/repos?per_page=100&affiliation=owner" "$entity" "$entity")"; then
            return 1
        fi
        if ! public="$(fetch_paged "https://api.github.com/users/${entity}/repos?per_page=100&type=all" "" "$entity")"; then
            return 1
        fi
        if [[ "${TOKEN_LOGIN,,}" == "${entity,,}" ]]; then
            if ! contributed="$(fetch_paged "https://api.github.com/user/repos?per_page=100&affiliation=collaborator" "" "$entity")"; then
                warn "Could not list private collaborator repos for '${entity}'; public profile repos are still available." >&2
                contributed=""
            fi
        fi
        printf '%s\n%s\n%s' "$owned" "$contributed" "$public" | awk -F '\t' 'NF >= 4 && !seen[$1]++'
    else
        fetch_paged "https://api.github.com/users/${entity}/repos?per_page=100&type=all" "" "$entity"
    fi
}

# Ask before including repos owned by someone else but visible on a user's profile.
# A non-interactive run and an empty response both default to owned repos only.
confirm_contributed_repos() {
    local entity="$1" kind="$2" list="$3" answer="" contributed="" owned="" name url priv repo_owner
    [[ "$kind" == "user" ]] || { printf '%s' "$list"; return; }

    while IFS=$'\t' read -r name url priv repo_owner; do
        [[ -n "$name" ]] || continue
        if [[ "${repo_owner,,}" == "${entity,,}" ]]; then
            owned+="${name}"$'\t'"${url}"$'\t'"${priv}"$'\t'"${repo_owner}"$'\n'
        else
            contributed+="${name}"$'\t'"${url}"$'\t'"${priv}"$'\t'"${repo_owner}"$'\n'
        fi
    done <<< "$list"

    [[ -n "$contributed" ]] || { printf '%s' "$owned"; return; }
    if [[ -t 0 ]]; then
        info "Repositories on '${entity}' owned by other accounts:" >&2
        while IFS=$'\t' read -r name url priv repo_owner; do
            [[ -n "$name" ]] && say "  - ${repo_owner}/${name}" >&2
        done <<< "$contributed"
        read -r -p "Include these contributed repositories? [y/N] " answer
    else
        warn "Skipping contributed repositories for '${entity}' (no interactive confirmation; default is no)." >&2
    fi

    case "${answer,,}" in
        y|yes) printf '%s\n%s' "$owned" "$contributed" | awk -F '\t' 'NF >= 4 && !seen[$1]++' ;;
        *)     printf '%s' "$owned" ;;
    esac
}

# ----------------------------------------------------------------------------
# Sync one repo: clone if missing, otherwise safe fast-forward only
# ----------------------------------------------------------------------------
sync_repo() {
    local idx="$1" total="$2" name="$3" url="$4" dest_dir="$5" priv="${6:-false}"
    local target="${dest_dir}/${name}"
    local tag="[${idx}/${total}]"
    if [[ "$priv" == "true" ]]; then tag="${tag} (private)"; fi

    mkdir -p "$dest_dir"

    # --- Missing locally: clone into a temp dir, then move into place ---
    if [[ ! -e "$target" ]]; then
        local tmp="${dest_dir}/.${name}.partial"
        local progress="--quiet"
        if [[ -t 2 ]]; then progress="--progress"; fi

        rm -rf -- "$tmp"
        CURRENT_PARTIAL="$tmp"
        info "${tag} ${name}: not here yet, cloning (big repos take a while, Ctrl-C is safe)"
        if git clone "$progress" "$url" "$tmp" </dev/null; then
            mv -- "$tmp" "$target"
            CURRENT_PARTIAL=""
            ok "${tag} ${name}: cloned into ${target}"
            C_CLONED=$((C_CLONED + 1))
        else
            rm -rf -- "$tmp"
            CURRENT_PARTIAL=""
            warn "${tag} ${name}: clone failed (network? permissions?), moving on"
            C_FAILED=$((C_FAILED + 1))
        fi
        return 0
    fi

    # --- Something with that name exists but is not a git repo ---
    if [[ ! -d "${target}/.git" ]]; then
        warn "${tag} ${name}: ${target} exists and is NOT a git repo, leaving it alone"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    # --- Local edits or untracked files: do not touch ---
    local dirty
    dirty="$(git -C "$target" status --porcelain </dev/null | wc -l)"
    if [[ "$dirty" -gt 0 ]]; then
        warn "${tag} ${name}: ${dirty} local change(s) or untracked file(s), skipped (no overwrite)"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    info "${tag} ${name}: already here, checking for news"
    if ! git -C "$target" fetch --all --prune --quiet </dev/null; then
        warn "${tag} ${name}: fetch failed, moving on"
        C_FAILED=$((C_FAILED + 1))
        return 0
    fi

    local branch
    branch="$(git -C "$target" symbolic-ref --short HEAD 2>/dev/null || true)"
    if [[ -z "$branch" ]]; then
        warn "${tag} ${name}: detached HEAD, not touching it"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    if ! git -C "$target" rev-parse --verify --quiet "origin/${branch}" >/dev/null 2>&1; then
        warn "${tag} ${name}: branch '${branch}' has no origin counterpart, skipped"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    local behind ahead
    read -r behind ahead < <(git -C "$target" rev-list --left-right --count "origin/${branch}...HEAD" </dev/null)

    if [[ "$behind" -eq 0 && "$ahead" -eq 0 ]]; then
        ok "${tag} ${name}: up to date (${branch})"
        C_UPTODATE=$((C_UPTODATE + 1))
    elif [[ "$behind" -gt 0 && "$ahead" -eq 0 ]]; then
        if git -C "$target" merge --ff-only --quiet "origin/${branch}" </dev/null; then
            ok "${tag} ${name}: fast-forwarded ${behind} commit(s) (${branch})"
            C_UPDATED=$((C_UPDATED + 1))
        else
            warn "${tag} ${name}: fast-forward failed, manual action needed"
            C_FAILED=$((C_FAILED + 1))
        fi
    elif [[ "$behind" -eq 0 ]]; then
        ok "${tag} ${name}: up to date, you are ${ahead} commit(s) ahead (${branch}), unpushed work kept"
        C_UPTODATE=$((C_UPTODATE + 1))
    else
        warn "${tag} ${name}: diverged (${ahead} ahead, ${behind} behind on ${branch}), manual action needed"
        C_SKIPPED=$((C_SKIPPED + 1))
    fi
}

# Refresh a report for every entity destination, including on dry runs.
report_repo() {
    local label="$1" path="$2" visibility="$3" github_url="${4:-}"
    local origin_url branch head changes short_status last_commit entry
    printf '\n- %s\n  Local path: %s\n  Visibility: %s\n' "$label" "$path" "$visibility"
    if [[ -n "$github_url" ]]; then
        printf '  GitHub clone URL: %s\n' "$github_url"
    fi
    if [[ ! -e "$path" ]]; then
        printf '  Local state: not cloned\n'
        return
    fi
    if ! git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        printf '  Local state: path exists but is not a Git working tree\n'
        return
    fi
    branch="$(git -C "$path" symbolic-ref --short HEAD 2>/dev/null || printf 'detached HEAD')"
    head="$(git -C "$path" rev-parse --short HEAD 2>/dev/null || printf unknown)"
    short_status="$(git -C "$path" status --short --untracked-files=normal 2>/dev/null || true)"
    changes="$(printf '%s\n' "$short_status" | awk 'NF { count++ } END { print count+0 }')"
    last_commit="$(git -C "$path" log -1 --format='%cI — %s' 2>/dev/null || printf unavailable)"
    origin_url="$(git -C "$path" remote get-url origin 2>/dev/null || printf 'not configured')"
    origin_url="$(printf '%s' "$origin_url" | sed -E 's#(://)[^/@]+@#\1[redacted]@#')"
    printf '  Local state: Git working tree; %s local change(s)\n' "$changes"
    printf '  Branch: %s\n  HEAD: %s\n  Git directory: %s\n  Origin: %s\n  Latest commit: %s\n' \
        "$branch" "$head" "$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null || printf unknown)" "$origin_url" "$last_commit"
    printf '  Git status (short):\n'
    if [[ -n "$short_status" ]]; then
        while IFS= read -r entry; do printf '    %s\n' "$entry"; done <<< "$short_status"
    else
        printf '    (clean)\n'
    fi
    printf '  File inventory (tracked and unignored untracked):\n'
    while IFS= read -r -d '' entry; do printf '    %s\n' "$entry"; done \
        < <(git -C "$path" ls-files --cached --others --exclude-standard -z)
    printf '  Top-level entries:\n'
    while IFS= read -r entry; do printf '    %s\n' "$entry"; done \
        < <(find "$path" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
}

refresh_reports() {
    local run_state="$1" i entity kind dest_dir report_file report_tmp
    local repo_name repo_url repo_private repo_owner repo_path tool tool_path repo_count
    local -A seen_repos=()
    for i in "${!E_NAME[@]}"; do
        entity="${E_NAME[$i]}"
        kind="${E_KIND[$i]}"
        dest_dir="${PROJECTS_DIR}/${E_DIR[$i]}"
        mkdir -p "$dest_dir"
        report_file="${dest_dir}/syncor.report.txt"
        report_tmp="$(mktemp "${dest_dir}/.syncor-report.XXXXXX")"
        {
            printf 'SYNCOR CONTEXT REPORT\n=====================\n'
            printf 'Purpose: orientation index for agents working with these repositories.\n'
            printf 'Generated file: refreshed by Syncor; repository files and Git metadata remain authoritative.\n\n'
            printf 'Generated: %s\nRun state: %s\n' "$(date -Is)" "$run_state"
            printf 'Syncor script: %s\nScript permissions: %s\nInvocation: %s' \
                "$SCRIPT_PATH" "$(stat -c '%A' "$SCRIPT_PATH" 2>/dev/null || printf unknown)" "$0"
            printf ' %q' "${ORIGINAL_ARGS[@]}"
            printf '\nWorking directory: %s\nShell: %s (%s)\n' "$PWD" "$(command -v bash)" "$BASH_VERSION"
            for tool in git curl jq base64 date mktemp find sed sort awk wc tr stat; do
                tool_path="$(command -v "$tool" 2>/dev/null || printf 'not found in PATH')"
                printf 'Tool %-8s: %s\n' "$tool" "$tool_path"
            done
            printf 'PATH: %s\n\n' "$PATH"
            printf 'CONFIGURATION\n-------------\nConfig file: %s\nConfig state: %s\n' "$CONF_FILE" "$CONF_STATE"
            printf 'Token configured: %s (source: %s; value omitted)\n' "$([[ -n "$TOKEN" ]] && printf yes || printf no)" "$TOKEN_SRC"
            printf 'Repositories root: %s\nEntity destination: %s\n' "$PROJECTS_DIR" "$dest_dir"
            printf 'Only-entity filter: %s\nDry-run: %s\n\n' "${ONLY_ENTITY:-none}" "$DRY_RUN"
            printf 'Sync policy: never overwrite local data; update clean repositories by fast-forward only.\n\n'
            printf 'ENTITY\n------\nName: %s\nKind: %s\n' "$entity" "$kind"
            if [[ "${E_OK[$i]}" == 1 ]]; then
                printf 'GitHub listing: succeeded\n'
            else
                printf 'GitHub listing: failed or skipped; local repositories are still reported\n'
            fi
            printf '\nREPOSITORIES\n------------\n'
            repo_count=0
            seen_repos=()
            while IFS=$'\t' read -r repo_name repo_url repo_private repo_owner; do
                [[ -n "$repo_name" ]] || continue
                repo_count=$((repo_count + 1))
                seen_repos["$repo_name"]=1
                repo_path="${dest_dir}/${repo_name}"
                report_repo "${repo_owner:-$entity}/${repo_name}" "$repo_path" "$([[ "$repo_private" == true ]] && printf private || printf public)" "$repo_url"
            done <<< "${E_LIST[$i]}"
            printf '\nGitHub repositories listed for this entity: %s\n' "$repo_count"
            while IFS= read -r -d '' repo_path; do
                repo_name="$(basename "$repo_path")"
                [[ -n "${seen_repos[$repo_name]+x}" ]] && continue
                git -C "$repo_path" rev-parse --is-inside-work-tree >/dev/null 2>&1 || continue
                seen_repos["$repo_name"]=1
                report_repo "Local repository: ${repo_name}" "$repo_path" 'not in current GitHub listing'
            done < <(find "$dest_dir" -mindepth 1 -maxdepth 1 -type d -print0)
            printf '\nSYNCOR RUN SUMMARY (all entities)\n---------------------------------\n'
            printf 'GitHub repositories found: %s\nPlanned clones: %s\nPlanned checks/updates: %s\nPrivate repositories listed: %s\n' \
                "$TOTAL" "$PLAN_NEW" "$PLAN_HERE" "$PLAN_PRIV"
            printf 'Cloned: %s\nUpdated: %s\nUp to date: %s\nSkipped: %s\nFailed: %s\n' \
                "$C_CLONED" "$C_UPDATED" "$C_UPTODATE" "$C_SKIPPED" "$C_FAILED"
        } > "$report_tmp"
        chmod 600 "$report_tmp"
        mv -f -- "$report_tmp" "$report_file"
        info "Refreshed context report: ${report_file}"
    done
}
trap on_interrupt INT TERM

# ============================================================================
# MAIN
# ============================================================================
print_banner

step "Setup"
info "Script       : ${SCRIPT_PATH}"
info "Config file  : ${CONF_FILE} (${CONF_STATE})"
info "Projects dir : ${PROJECTS_DIR}"
info "Token        : $(mask_token "$TOKEN") from ${TOKEN_SRC}"
info "Entities     : ${#E_NAME[@]} to process"
if [[ "$DRY_RUN" == 1 ]]; then
    info "Mode         : DRY RUN (repositories stay untouched; context reports are refreshed)"
fi

if [[ -z "$TOKEN" ]]; then
    warn "No token found: private repos will be invisible and GitHub limits you to 60 requests/hour."
    warn "Fix: GT=\"ghp_xxx\" ${SCRIPT_NAME}   or set github_token in ${CONF_FILE}"
elif [[ "$TOKEN_SRC" == config* ]]; then
    perms="$(stat -c '%a' "$CONF_FILE" 2>/dev/null || echo "")"
    if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
        warn "Your config holds a token but its permissions are ${perms}. Run: chmod 600 ${CONF_FILE}"
    fi
fi

# Ask GitHub who the token belongs to and what it can see (private repos need it)
check_token() {
    [[ -n "$TOKEN" ]] || return 0
    local hdr body code login scopes
    hdr="$(mktemp)"
    if ! body="$(curl -sS --max-time 20 -D "$hdr" \
            -H "Accept: application/vnd.github+json" \
            -H "Authorization: Bearer ${TOKEN}" https://api.github.com/user 2>&1)"; then
        warn "Could not reach GitHub to verify the token (network?)"
        rm -f "$hdr"
        return 0
    fi
    code="$(head -n 1 "$hdr" | awk '{print $2}')"
    scopes="$(grep -i '^x-oauth-scopes:' "$hdr" | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r' || true)"
    rm -f "$hdr"
    if [[ "$code" != "200" ]]; then
        warn "GitHub rejected the token (HTTP ${code}). Private repos will NOT be visible. Regenerate it."
        return 0
    fi
    if command -v jq >/dev/null 2>&1; then
        login="$(printf '%s' "$body" | jq -r '.login // "?"')"
    else
        login="$(printf '%s' "$body" | python3 -c 'import json, sys; print(json.load(sys.stdin).get("login", "?"))')"
    fi
    TOKEN_LOGIN="$login"
    ok "Token is valid, authenticated as '${login}'"
    if [[ -n "$scopes" ]]; then
        info "Token scopes: ${scopes}"
        if [[ ",${scopes// /}," != *",repo,"* ]]; then
            warn "Classic token WITHOUT the 'repo' scope: private repos are INVISIBLE. Re-create it with 'repo' ticked."
        fi
    else
        info "Fine-grained token: it needs each org/account selected + 'Contents: Read' and 'Metadata: Read'."
    fi
}
TOKEN_LOGIN=""
check_token

# --- Phase 1: ask GitHub what exists, so we can announce the plan ---
step "Phase 1/2 - Asking GitHub what exists"
TOTAL=0
PLAN_NEW=0
PLAN_HERE=0
PLAN_PRIV=0

for i in "${!E_NAME[@]}"; do
    entity="${E_NAME[$i]}"; kind="${E_KIND[$i]}"
    dest_dir="${PROJECTS_DIR}/${E_DIR[$i]}"
    info "Listing repos of ${kind} '${entity}' ..."
    if list="$(fetch_entity_repos "$entity" "$kind")"; then
        list="$(confirm_contributed_repos "$entity" "$kind" "$list")"
        E_LIST[$i]="$list"
        n_total=0; n_new=0; n_priv=0
        while IFS=$'\t' read -r name url priv repo_owner; do
            [[ -n "$name" ]] || continue
            n_total=$((n_total + 1))
            if [[ "$priv" == "true" ]]; then n_priv=$((n_priv + 1)); fi
            if [[ ! -e "${dest_dir}/${name}" ]]; then n_new=$((n_new + 1)); fi
        done <<< "$list"
        TOTAL=$((TOTAL + n_total))
        PLAN_NEW=$((PLAN_NEW + n_new))
        PLAN_HERE=$((PLAN_HERE + n_total - n_new))
        PLAN_PRIV=$((PLAN_PRIV + n_priv))
        ok "${entity}: ${n_total} repo(s) (${n_priv} private), ${n_new} new, $((n_total - n_new)) already local"
        if [[ -n "$TOKEN" && "$n_priv" -eq 0 && "$n_total" -gt 0 ]]; then
            warn "${entity}: 0 private repos visible. Fine if it has none, otherwise the token lacks 'repo' scope,
or is not authorized for this org (SAML SSO: GitHub > Settings > Tokens > Configure SSO)."
        fi
    else
        E_OK[$i]=0
        C_FAILED=$((C_FAILED + 1))
        warn "${entity}: could not list repos, this entity will be skipped"
    fi
done

step "The plan"
say "  Repos found on GitHub : ${TOTAL} (${PLAN_PRIV} private)"
say "  To clone (new)        : ${PLAN_NEW}"
say "  To check / update     : ${PLAN_HERE}"
say "  Rules                 : never overwrite, never force, only fast-forward clean repos"

if [[ "$DRY_RUN" == 1 ]]; then
    refresh_reports "dry run; repository contents unchanged"
    printf '\n'
    ok "Dry run finished. Repository contents are unchanged; reports were refreshed."
    exit 0
fi

if [[ "$TOTAL" -eq 0 ]]; then
    refresh_reports "completed; no repositories found in GitHub listing"
    warn "Nothing to do."
    print_summary
    exit 0
fi

# --- Phase 2: do the work ---
step "Phase 2/2 - Syncing"
idx=0
for i in "${!E_NAME[@]}"; do
    [[ "${E_OK[$i]}" == 1 ]] || continue
    entity="${E_NAME[$i]}"; kind="${E_KIND[$i]}"
    dest_dir="${PROJECTS_DIR}/${E_DIR[$i]}"

    printf '\n'
    info "${BOLD}${kind} '${entity}'${RESET} -> ${dest_dir}"
    while IFS=$'\t' read -r name url priv repo_owner; do
        [[ -n "$name" ]] || continue
        idx=$((idx + 1))
        sync_repo "$idx" "$TOTAL" "$name" "$url" "$dest_dir" "$priv"
    done <<< "${E_LIST[$i]}"
done

refresh_reports "completed"
print_summary

printf '\n'
if [[ "$C_FAILED" -eq 0 ]]; then
    ok "All done. Your repos are where they belong. Go build something great."
else
    warn "Done, but ${C_FAILED} item(s) failed. Re-run me, I am idempotent and polite."
fi
