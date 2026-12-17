#!/usr/bin/env bash
set -euo pipefail
# Do not let inherited GitHub-token/config-parameter variables reach child processes.
unset GITHUB_TOKEN GH_TOKEN GH_ENTERPRISE_TOKEN GT TOKEN GIT_CONFIG_COUNT \
    GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS \
    CONFIG_TOKEN basic_auth AUTH_GIT_CONFIG AUTH_CURL_CONFIG TEMP_TOKEN_FILE TEMP_CONFIG_WRITE

# ----------------------------------------------------------------------------
# syncor.sh
#
# Fetch repos from entities or explicitly configured repo entries without
# ever crushing local data.
#
# Config  : optional ./syncor.json (in the current working directory)
# Token   : hidden JSON key `syncor_access_6d3f` or a silent interactive prompt
#
# Usage examples:
#   ./syncor.sh                      # normal run
#   ./syncor.sh --dry-run            # show the plan and refresh reports; repos stay untouched
#   ./syncor.sh --only my-org        # only one entity
#   ./syncor.sh --interactive        # configure this run without a config file
# ----------------------------------------------------------------------------

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"
CONF_FILE="${PWD}/syncor.json"
ORIGINAL_ARGS=("$@")

# Remember the projects-root override before reading the config.
ENV_PROJECTS_DIR="${PROJECTS_DIR:-}"
CLI_PROJECTS_DIR=""
INTERACTIVE=0
AUTO_CONFIRM=0
TEMP_TOKEN_FILE=""
TEMP_CONFIG_WRITE=""
AUTH_GIT_CONFIG=""
AUTH_CURL_CONFIG=""
REPORT_TMP=""
BASE_REPORT_TMP=""

cleanup_syncor_files() {
    local temp_path
    for temp_path in "$TEMP_TOKEN_FILE" "$TEMP_CONFIG_WRITE" "$AUTH_GIT_CONFIG" "$AUTH_CURL_CONFIG" "$REPORT_TMP" "$BASE_REPORT_TMP"; do
        [[ -z "$temp_path" ]] || rm -f -- "$temp_path" || true
    done
}
trap cleanup_syncor_files EXIT

DRY_RUN=0
ONLY_ENTITY=""
FORCE_NO_COLOR=0

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [options]

Options:
  -n, --dry-run        Show plan and refresh reports; leave repositories untouched
  -o, --only NAME      Only process entity NAME or repo owner/name
  -d, --projects-dir DIR  Where repos go (default: current directory)
  -i, --interactive   Ignore syncor.json and configure this run interactively
  -y, --yes           Accept syncor.json and start without confirmation prompts
      --no-color       Disable colors
  -h, --help           Show this help

Config file : optional ${CONF_FILE}; existing settings are shown before confirmation
Reports     : <entity destination>/syncor.report.txt (refreshed every run)
Base report : <projects root>/syncor.base-report.txt (run summary and incomplete repos)
Projects dir: --projects-dir > env PROJECTS_DIR > config > current directory
Token       : syncor.json key `syncor_access_6d3f` or a hidden prompt
No config   : interactive setup; settings are not saved unless you choose to save
Example     : ${SCRIPT_NAME} --interactive --dry-run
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
        -i|--interactive) INTERACTIVE=1; shift ;;
        -y|--yes)         AUTO_CONFIRM=1; shift ;;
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
# Config can be loaded from syncor.json or created temporarily in interactive mode.
# ----------------------------------------------------------------------------
ask_yes_no() {
    local prompt="$1" answer=""
    [[ -t 0 ]] || return 2
    read -r -p "${prompt} [y/N] " answer
    case "${answer,,}" in y|yes) return 0 ;; *) return 1 ;; esac
}

save_interactive_config() {
    local entities_json='[]' line entity_name entity_kind entity_folder
    for line in "${ENTITY_LINES[@]}"; do
        IFS=$'\t' read -r entity_name entity_kind entity_folder <<< "$line"
        entities_json="$(jq -cn --argjson current "$entities_json" \
            --arg name "$entity_name" --arg kind "$entity_kind" --arg folder "$entity_folder" \
            '$current + [{name:$name, kind:$kind, folder:$folder}]')"
    done
    TEMP_TOKEN_FILE="$(mktemp)"
    chmod 600 "$TEMP_TOKEN_FILE"
    printf '%s' "$TOKEN" > "$TEMP_TOKEN_FILE"
    TEMP_CONFIG_WRITE="$(mktemp "${CONF_FILE}.XXXXXX")"
    jq -n --arg projects_dir "$CONFIG_PROJECTS_DIR" --argjson entities "$entities_json" \
        --rawfile token "$TEMP_TOKEN_FILE" \
        '{projects_dir:$projects_dir, syncor_access_6d3f:$token, entities:$entities, repos:[]}' > "$TEMP_CONFIG_WRITE"
    chmod 600 "$TEMP_CONFIG_WRITE"
    mv -f -- "$TEMP_CONFIG_WRITE" "$CONF_FILE"
    TEMP_CONFIG_WRITE=""
    rm -f -- "$TEMP_TOKEN_FILE"
    TEMP_TOKEN_FILE=""
}

save_config_token() {
    TEMP_TOKEN_FILE="$(mktemp)"
    chmod 600 "$TEMP_TOKEN_FILE"
    printf '%s' "$TOKEN" > "$TEMP_TOKEN_FILE"
    TEMP_CONFIG_WRITE="$(mktemp "${CONF_FILE}.XXXXXX")"
    jq --rawfile token "$TEMP_TOKEN_FILE" '.syncor_access_6d3f = $token' \
        "$CONF_FILE" > "$TEMP_CONFIG_WRITE"
    chmod 600 "$TEMP_CONFIG_WRITE"
    mv -f -- "$TEMP_CONFIG_WRITE" "$CONF_FILE"
    TEMP_CONFIG_WRITE=""
    rm -f -- "$TEMP_TOKEN_FILE"
    TEMP_TOKEN_FILE=""
}

CONF_STATE="interactive; not saved"
USE_CONFIG=0
CONFIG_PROJECTS_DIR=""
CONFIG_TOKEN=""
TOKEN=""
export -n CONFIG_TOKEN TOKEN
TOKEN_SRC="none"
ENTITY_LINES=()
REPO_LINES=()

if [[ -f "$CONF_FILE" && "$INTERACTIVE" == 0 ]]; then
    if [[ ! -t 0 && "$AUTO_CONFIRM" == 0 ]]; then
        die "Found ${CONF_FILE}. Run in a terminal to review and confirm it, or pass --yes explicitly."
    fi
    USE_CONFIG=1
    if ! jq -e 'type == "object" and ((.entities // []) | type == "array") and ((.repos // []) | type == "array")' "$CONF_FILE" >/dev/null; then
        die "Invalid JSON config in ${CONF_FILE} (expected entities and repos arrays)"
    fi
    CONFIG_PROJECTS_DIR="$(jq -r '.projects_dir // empty' "$CONF_FILE")"
    CONFIG_TOKEN="$(jq -r '.syncor_access_6d3f // empty' "$CONF_FILE")"
    export -n CONFIG_TOKEN
    if [[ -n "$CONFIG_TOKEN" ]]; then
        config_perms="$(stat -c '%a' "$CONF_FILE" 2>/dev/null || printf unknown)"
        if [[ "$config_perms" != 600 && "$config_perms" != 400 ]]; then
            chmod 600 "$CONF_FILE"
            warn "Config contains a token and had mode ${config_perms}; changed it to 600."
        fi
    fi
    mapfile -t ENTITY_LINES < <(jq -r '.entities[]? | [.name // "", .kind // "", .folder // ""] | @tsv' "$CONF_FILE")
    mapfile -t REPO_LINES < <(jq -r '.repos[]? | [.owner // "", .name // "", (.folder // .name // ""), .branch // "", ((.depth // 0) | tostring), .filter // "", ((.private // false) | tostring)] | @tsv' "$CONF_FILE")
    CONF_STATE="syncor.json; awaiting confirmation"
elif [[ "$INTERACTIVE" == 0 && ! -t 0 ]]; then
    die "No ${CONF_FILE} found. Run with --interactive in a terminal or create the config first."
fi

if [[ "$USE_CONFIG" == 1 && ${#ENTITY_LINES[@]} -eq 0 && ${#REPO_LINES[@]} -eq 0 && -t 0 && "$AUTO_CONFIRM" == 0 ]]; then
    if ask_yes_no "No entities or repos are set in ${CONF_FILE}. Configure this run interactively instead?"; then
        USE_CONFIG=0
        CONFIG_PROJECTS_DIR=""
        CONFIG_TOKEN=""
        ENTITY_LINES=()
        REPO_LINES=()
        CONF_STATE="interactive; syncor.json ignored"
    fi
fi

if [[ "$USE_CONFIG" == 0 ]]; then
    [[ -t 0 ]] || die "Interactive setup needs a terminal."
    info "No config selected. I will use your answers for this run only unless you choose to save them."
    if [[ -n "$CLI_PROJECTS_DIR" || -n "$ENV_PROJECTS_DIR" ]]; then
        CONFIG_PROJECTS_DIR=""
    else
        read -r -p "Projects root (leave empty to use current directory ${PWD}): " CONFIG_PROJECTS_DIR
    fi
    CONFIG_TOKEN=""
    while :; do
        read -r -p "Entity name (GitHub user or organization; empty to finish): " entity_name
        [[ -n "$entity_name" ]] || break
        while :; do
            read -r -p "Kind for ${entity_name} [user/org] (default user): " entity_kind
            [[ -n "$entity_kind" ]] || entity_kind="user"
            [[ "$entity_kind" == user || "$entity_kind" == org ]] && break
            warn "Kind must be 'user' or 'org'."
        done
        read -r -p "Destination folder for ${entity_name} (default ${entity_name}): " entity_folder
        [[ -n "$entity_folder" ]] || entity_folder="$entity_name"
        ENTITY_LINES+=("${entity_name}"$'\t'"${entity_kind}"$'\t'"${entity_folder}")
    done
    if [[ ${#ENTITY_LINES[@]} -eq 0 ]]; then
        warn "No entities entered. No sync or reports were produced."
        exit 0
    fi
    read -r -s -p "GitHub token for private repositories (leave empty for public only): " TOKEN
    printf '\n'
    if [[ -n "$TOKEN" ]]; then TOKEN_SRC="interactive prompt"; fi

    if ask_yes_no "Save these settings to ${CONF_FILE}?"; then
        if [[ ! -e "$CONF_FILE" ]] || ask_yes_no "Replace existing ${CONF_FILE}?"; then
            save_interactive_config
            CONF_STATE="interactive; saved to syncor.json"
        fi
    fi
fi

if [[ "$USE_CONFIG" == 1 ]]; then
    TOKEN="$CONFIG_TOKEN"
    if [[ -n "$TOKEN" ]]; then TOKEN_SRC="syncor.json"; fi
fi
if [[ "$USE_CONFIG" == 1 && -z "$TOKEN" && -t 0 && "$AUTO_CONFIRM" == 0 ]]; then
    if ask_yes_no "Add a token for this run only?"; then
        read -r -s -p "GitHub token: " TOKEN
        printf '\n'
        if [[ -n "$TOKEN" ]]; then TOKEN_SRC="interactive prompt"; fi
        if [[ -n "$TOKEN" ]] && ask_yes_no "Save this token in ${CONF_FILE} for later?"; then
            save_config_token
            TOKEN_SRC="syncor.json"
        fi
    fi
fi

# Environment and CLI overrides take precedence over the selected config.
PROJECTS_DIR="$CONFIG_PROJECTS_DIR"
if [[ -n "$ENV_PROJECTS_DIR" ]]; then
    PROJECTS_DIR="$ENV_PROJECTS_DIR"
fi
if [[ -n "$CLI_PROJECTS_DIR" ]]; then
    PROJECTS_DIR="$CLI_PROJECTS_DIR"
fi
[[ -n "$PROJECTS_DIR" ]] || PROJECTS_DIR="$PWD"

# ----------------------------------------------------------------------------
# Parse entities
# ----------------------------------------------------------------------------
E_NAME=(); E_KIND=(); E_DIR=(); E_LIST=(); E_OK=()

for line in "${ENTITY_LINES[@]}"; do
    IFS=$'\t' read -r e_name e_kind e_dir <<< "$line"
    [[ -n "${e_name:-}" && -n "${e_kind:-}" && -n "${e_dir:-}" ]] \
        || die "Bad entity entry in ${CONF_STATE} (expected name, kind, and folder)"
    [[ "$e_kind" == "org" || "$e_kind" == "user" ]] \
        || die "Bad kind '${e_kind}' for '${e_name}' in ${CONF_STATE} (use org or user)"
    if [[ -n "$ONLY_ENTITY" && "$e_name" != "$ONLY_ENTITY" ]]; then
        continue
    fi
    E_NAME+=("$e_name"); E_KIND+=("$e_kind"); E_DIR+=("$e_dir")
    E_LIST+=(""); E_OK+=(1)
done

P_OWNER=(); P_NAME=(); P_DIR=(); P_BRANCH=(); P_DEPTH=(); P_FILTER=(); P_PRIVATE=()
for line in "${REPO_LINES[@]}"; do
    IFS=$'\t' read -r p_owner p_name p_dir p_branch p_depth p_filter p_private <<< "$line"
    [[ -n "${p_owner:-}" && -n "${p_name:-}" ]] \
        || die "Bad repo entry in ${CONF_STATE} (expected owner and name)"
    [[ -n "${p_dir:-}" ]] || p_dir="$p_name"
    [[ -n "${p_depth:-}" ]] || p_depth=0
    [[ "$p_depth" =~ ^[0-9]+$ ]] || die "Bad depth '${p_depth}' for ${p_owner}/${p_name} (use a non-negative integer)"
    [[ -n "${p_private:-}" ]] || p_private=false
    [[ "$p_private" == true || "$p_private" == false ]] \
        || die "Bad private value for ${p_owner}/${p_name} (use true or false)"
    if [[ -n "$p_branch" ]] && ! git check-ref-format --branch "$p_branch" >/dev/null 2>&1; then
        die "Invalid branch '${p_branch}' for ${p_owner}/${p_name}"
    fi
    if [[ -n "$ONLY_ENTITY" && "$ONLY_ENTITY" != "${p_owner}/${p_name}" && "$ONLY_ENTITY" != "$p_dir" ]]; then
        continue
    fi
    P_OWNER+=("$p_owner"); P_NAME+=("$p_name"); P_DIR+=("$p_dir")
    P_BRANCH+=("$p_branch"); P_DEPTH+=("$p_depth"); P_FILTER+=("$p_filter"); P_PRIVATE+=("$p_private")
done

if [[ ${#E_NAME[@]} -eq 0 && ${#P_NAME[@]} -eq 0 ]]; then
    if [[ -n "$ONLY_ENTITY" ]]; then
        die "Entity or repo '${ONLY_ENTITY}' not found in selected setup (${CONF_STATE})"
    fi
    warn "No entities or specific repos in the selected setup (${CONF_STATE}). No sync or reports were produced.
Use --interactive to configure this run without syncor.json."
    exit 0
fi

step "Confirm setup"
say "Configuration : ${CONF_STATE}"
say "Projects root : ${PROJECTS_DIR}"
say "Token         : $([[ -n "$TOKEN" ]] && printf configured || printf none) (value is never shown)"
say "Entities      : ${#E_NAME[@]}"
for i in "${!E_NAME[@]}"; do
    say "  - ${E_NAME[$i]} (${E_KIND[$i]}) -> ${PROJECTS_DIR}/${E_DIR[$i]}"
done
say "Specific repos: ${#P_NAME[@]}"
for i in "${!P_NAME[@]}"; do
    say "  - ${P_OWNER[$i]}/${P_NAME[$i]} branch=${P_BRANCH[$i]:-default} depth=${P_DEPTH[$i]} filter=${P_FILTER[$i]:-none} -> ${PROJECTS_DIR}/${P_DIR[$i]}"
done
if [[ "$AUTO_CONFIRM" == 0 ]]; then
    if ! ask_yes_no "Start Syncor with this setup?"; then
        info "Cancelled. No repositories were changed."
        exit 0
    fi
    if [[ "$USE_CONFIG" == 1 ]]; then
        CONF_STATE="syncor.json; confirmed"
    fi
elif [[ "$USE_CONFIG" == 1 ]]; then
    CONF_STATE="syncor.json; accepted with --yes"
fi

# ----------------------------------------------------------------------------
# Auth + git behaviour
# ----------------------------------------------------------------------------
git_with_auth() {
    if [[ -n "$AUTH_GIT_CONFIG" ]]; then
        GIT_CONFIG_GLOBAL="$AUTH_GIT_CONFIG" git "$@"
    else
        git "$@"
    fi
}

if [[ -n "$TOKEN" ]]; then
    local_git_config="${HOME}/.gitconfig"
    xdg_git_config="${XDG_CONFIG_HOME:-${HOME}/.config}/git/config"
    basic_auth="$(printf 'x-access-token:%s' "$TOKEN" | base64 -w 0)"
    export -n basic_auth
    AUTH_GIT_CONFIG="$(mktemp)"
    AUTH_CURL_CONFIG="$(mktemp)"
    chmod 600 "$AUTH_GIT_CONFIG" "$AUTH_CURL_CONFIG"
    for user_git_config in "$local_git_config" "$xdg_git_config"; do
        if [[ -f "$user_git_config" ]]; then
            git config --file "$AUTH_GIT_CONFIG" --add include.path "$user_git_config"
        fi
    done
    printf '[http "https://github.com/"]\n    extraHeader = Authorization: Basic %s\n' \
        "$basic_auth" >> "$AUTH_GIT_CONFIG"
    printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" > "$AUTH_CURL_CONFIG"
fi

# Never hang on a password prompt, abort stalled transfers (< 1KB/s for 60s)
export GIT_TERMINAL_PROMPT=0
export GIT_HTTP_LOW_SPEED_LIMIT=1000
export GIT_HTTP_LOW_SPEED_TIME=60

# ----------------------------------------------------------------------------
# Counters, interrupt handling, summary
# ----------------------------------------------------------------------------
C_CLONED=0; C_UPDATED=0; C_UPTODATE=0; C_SKIPPED=0; C_FAILED=0
SKIP_PATHS=(); SKIP_REASONS=(); SKIP_DETAILS=(); FAILURE_DETAILS=()
TOTAL=0; PLAN_NEW=0; PLAN_HERE=0; PLAN_PRIV=0
CURRENT_PARTIAL=""
START_TS=$SECONDS

record_skip() {
    SKIP_PATHS+=("$1")
    SKIP_REASONS+=("$2")
    SKIP_DETAILS+=("${3:-}")
}

record_failure() {
    FAILURE_DETAILS+=("$1 — $2")
}

print_summary() {
    local elapsed=$((SECONDS - START_TS)) i failure detail_line
    step "Summary"
    say "  Cloned (new)        : ${C_CLONED}"
    say "  Fast-forwarded      : ${C_UPDATED}"
    say "  Already up to date  : ${C_UPTODATE}"
    say "  Skipped (protected) : ${C_SKIPPED}"
    say "  Failed              : ${C_FAILED}"
    say "  Time                : ${elapsed}s"
    if [[ ${#SKIP_PATHS[@]} -gt 0 ]]; then
        say "  Incomplete repos (not synced):"
        for i in "${!SKIP_PATHS[@]}"; do
            say "    - ${SKIP_PATHS[$i]} — ${SKIP_REASONS[$i]}"
            if [[ -n "${SKIP_DETAILS[$i]}" ]]; then
                while IFS= read -r detail_line; do say "        ${detail_line}"; done <<< "${SKIP_DETAILS[$i]}"
            fi
        done
    fi
    if [[ ${#FAILURE_DETAILS[@]} -gt 0 ]]; then
        say "  Failed items:"
        for failure in "${FAILURE_DETAILS[@]}"; do say "    - ${failure}"; done
    fi
}

on_interrupt() {
    trap '' INT TERM
    printf '\n'
    warn "Interrupted (Ctrl-C). No worries, nothing local was overwritten."
    cleanup_syncor_files
    if [[ -n "$CURRENT_PARTIAL" && -d "$CURRENT_PARTIAL" ]]; then
        rm -rf -- "$CURRENT_PARTIAL"
        warn "Removed the half-downloaded clone: ${CURRENT_PARTIAL}"
        warn "Just run me again, I will redo that one from scratch."
    fi
    if declare -F refresh_reports >/dev/null; then
        refresh_reports "interrupted"
    fi
    if declare -F refresh_base_report >/dev/null; then
        refresh_base_report "interrupted"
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
    local -a curl_auth_args=()
    if [[ -n "$AUTH_CURL_CONFIG" ]]; then
        curl_auth_args=(--config "$AUTH_CURL_CONFIG")
    fi
    if ! resp="$(curl -sSL --max-time 40 -w $'\n%{http_code}' \
            -H "Accept: application/vnd.github+json" \
            "${curl_auth_args[@]}" "$1" 2>&1)"; then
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
    local requested_branch="${7:-}" clone_depth="${8:-0}" blob_filter="${9:-}" display_name="${10:-$name}"
    local target="${dest_dir}/${name}"
    local tag="[${idx}/${total}]"
    local -a clone_opts=()
    if [[ "$priv" == "true" ]]; then tag="${tag} (private)"; fi
    if [[ -n "$requested_branch" ]]; then clone_opts+=(-b "$requested_branch" --single-branch); fi
    if [[ "$clone_depth" =~ ^[0-9]+$ && "$clone_depth" -gt 0 ]]; then clone_opts+=(--depth "$clone_depth"); fi
    if [[ -n "$blob_filter" ]]; then clone_opts+=("--filter=$blob_filter"); fi

    mkdir -p "$dest_dir"

    # --- Missing locally: clone into a temp dir, then move into place ---
    if [[ ! -e "$target" ]]; then
        local tmp
        local progress="--quiet"
        if [[ -t 2 ]]; then progress="--progress"; fi

        tmp="$(mktemp -d "${dest_dir}/.${name}.partial.XXXXXX")"
        CURRENT_PARTIAL="$tmp"
        info "${tag} ${display_name}: not here yet, cloning (big repos take a while, Ctrl-C is safe)"
        if git_with_auth clone "${clone_opts[@]}" "$progress" "$url" "$tmp" </dev/null; then
            mv -- "$tmp" "$target"
            CURRENT_PARTIAL=""
            ok "${tag} ${display_name}: cloned into ${target}"
            C_CLONED=$((C_CLONED + 1))
        else
            rm -rf -- "$tmp"
            CURRENT_PARTIAL=""
            warn "${tag} ${display_name}: clone failed (network? permissions?), moving on"
            record_failure "$target" "clone failed (network or permissions)"
            C_FAILED=$((C_FAILED + 1))
        fi
        return 0
    fi

    # --- Something with that name exists but is not a git repo ---
    if ! git -C "$target" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        warn "${tag} ${display_name}: ${target} exists and is NOT a git repo, leaving it alone"
        record_skip "$target" "path exists but is not a Git working tree"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    # --- Local edits or untracked files: do not touch ---
    local dirty dirty_status ignored_status dirty_count ignored_count
    dirty_status="$(git -C "$target" status --short --untracked-files=all </dev/null)"
    ignored_status="$(git -C "$target" clean -ndX </dev/null | sed 's/^Would remove /!! /')"
    dirty_count="$(printf '%s\n' "$dirty_status" | awk 'NF { count++ } END { print count+0 }')"
    ignored_count="$(printf '%s\n' "$ignored_status" | awk 'NF { count++ } END { print count+0 }')"
    if [[ -n "$ignored_status" ]]; then
        dirty_status+=$'\n'"Ignored local files:"$'\n'"$ignored_status"
    fi
    dirty=$((dirty_count + ignored_count))
    if [[ "$dirty" -gt 0 ]]; then
        warn "${tag} ${display_name}: ${dirty} local or ignored file(s), skipped (no overwrite)"
        record_skip "$target" "protected because it has ${dirty} local or ignored file(s)" "$dirty_status"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    local branch
    branch="$(git -C "$target" symbolic-ref --short HEAD 2>/dev/null || true)"
    if [[ -z "$branch" ]]; then
        warn "${tag} ${display_name}: detached HEAD, not touching it"
        record_skip "$target" "detached HEAD"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi
    if [[ -n "$requested_branch" && "$branch" != "$requested_branch" ]]; then
        warn "${tag} ${display_name}: current branch is '${branch}', expected '${requested_branch}', leaving it alone"
        record_skip "$target" "current branch '${branch}' does not match configured '${requested_branch}'"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    info "${tag} ${display_name}: already here, checking for news"
    if [[ -n "$requested_branch" ]]; then
        if ! git_with_auth -C "$target" fetch --prune --quiet origin \
                "refs/heads/${requested_branch}:refs/remotes/origin/${requested_branch}" </dev/null; then
            warn "${tag} ${display_name}: fetch failed, moving on"
            record_failure "$target" "fetch failed for branch ${requested_branch}"
            C_FAILED=$((C_FAILED + 1))
            return 0
        fi
    elif ! git_with_auth -C "$target" fetch --all --prune --quiet </dev/null; then
        warn "${tag} ${display_name}: fetch failed, moving on"
        record_failure "$target" "fetch failed"
        C_FAILED=$((C_FAILED + 1))
        return 0
    fi

    if ! git -C "$target" rev-parse --verify --quiet "origin/${branch}" >/dev/null 2>&1; then
        warn "${tag} ${display_name}: branch '${branch}' has no origin counterpart, skipped"
        record_skip "$target" "branch '${branch}' has no origin counterpart"
        C_SKIPPED=$((C_SKIPPED + 1))
        return 0
    fi

    local behind ahead
    read -r behind ahead < <(git -C "$target" rev-list --left-right --count "origin/${branch}...HEAD" </dev/null)

    if [[ "$behind" -eq 0 && "$ahead" -eq 0 ]]; then
        ok "${tag} ${display_name}: up to date (${branch})"
        C_UPTODATE=$((C_UPTODATE + 1))
    elif [[ "$behind" -gt 0 && "$ahead" -eq 0 ]]; then
        if git -C "$target" merge --ff-only --quiet "origin/${branch}" </dev/null; then
            ok "${tag} ${display_name}: fast-forwarded ${behind} commit(s) (${branch})"
            C_UPDATED=$((C_UPDATED + 1))
        else
            warn "${tag} ${display_name}: fast-forward failed, manual action needed"
            record_failure "$target" "fast-forward failed"
            C_FAILED=$((C_FAILED + 1))
        fi
    elif [[ "$behind" -eq 0 ]]; then
        ok "${tag} ${display_name}: up to date, you are ${ahead} commit(s) ahead (${branch}), unpushed work kept"
        C_UPTODATE=$((C_UPTODATE + 1))
    else
        warn "${tag} ${display_name}: diverged (${ahead} ahead, ${behind} behind on ${branch}), manual action needed"
        record_skip "$target" "diverged (${ahead} ahead, ${behind} behind on ${branch})"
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
    local run_state="$1" i entity kind dest_dir report_file
    local repo_name repo_url repo_private repo_owner repo_path tool tool_path repo_count
    local -A seen_repos=()
    for i in "${!E_NAME[@]}"; do
        entity="${E_NAME[$i]}"
        kind="${E_KIND[$i]}"
        dest_dir="${PROJECTS_DIR}/${E_DIR[$i]}"
        mkdir -p "$dest_dir"
        report_file="${dest_dir}/syncor.report.txt"
        REPORT_TMP="$(mktemp "${dest_dir}/.syncor-report.XXXXXX")"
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
        } > "$REPORT_TMP"
        chmod 600 "$REPORT_TMP"
        mv -f -- "$REPORT_TMP" "$report_file"
        REPORT_TMP=""
        info "Refreshed context report: ${report_file}"
    done
}

refresh_base_report() {
    local run_state="$1" report_file i detail_line
    mkdir -p "$PROJECTS_DIR"
    report_file="${PROJECTS_DIR}/syncor.base-report.txt"
    BASE_REPORT_TMP="$(mktemp "${PROJECTS_DIR}/.syncor-base-report.XXXXXX")"
    {
        printf 'SYNCOR BASE REPORT\n==================\n'
        printf 'Generated: %s\nRun state: %s\n' "$(date -Is)" "$run_state"
        printf 'Syncor script: %s\nInvocation: %s' "$SCRIPT_PATH" "$0"
        printf ' %q' "${ORIGINAL_ARGS[@]}"
        printf '\nWorking directory: %s\nConfig: %s (%s)\n' "$PWD" "$CONF_FILE" "$CONF_STATE"
        printf 'Projects root: %s\nOnly-entity filter: %s\nDry-run: %s\n' \
            "$PROJECTS_DIR" "${ONLY_ENTITY:-none}" "$DRY_RUN"
        printf 'Token configured: %s (source: %s; value omitted)\n\n' \
            "$([[ -n "$TOKEN" ]] && printf yes || printf no)" "$TOKEN_SRC"

        printf 'ENTITIES\n--------\n'
        for i in "${!E_NAME[@]}"; do
            printf -- '- %s (%s) -> %s/%s\n  Entity report: %s/%s/syncor.report.txt\n' \
                "${E_NAME[$i]}" "${E_KIND[$i]}" "$PROJECTS_DIR" "${E_DIR[$i]}" \
                "$PROJECTS_DIR" "${E_DIR[$i]}"
        done
        printf '\nSPECIFIC REPOSITORIES\n---------------------\n'
        for i in "${!P_NAME[@]}"; do
            printf -- '- %s/%s -> %s/%s\n  Branch: %s\n  Depth: %s\n  Filter: %s\n' \
                "${P_OWNER[$i]}" "${P_NAME[$i]}" "$PROJECTS_DIR" "${P_DIR[$i]}" \
                "${P_BRANCH[$i]:-remote default}" "${P_DEPTH[$i]}" "${P_FILTER[$i]:-none}"
        done

        printf '\nRUN SUMMARY\n-----------\n'
        printf 'GitHub repositories found: %s\nPlanned clones: %s\nPlanned checks/updates: %s\nPrivate repositories listed: %s\n' \
            "$TOTAL" "$PLAN_NEW" "$PLAN_HERE" "$PLAN_PRIV"
        printf 'Cloned: %s\nUpdated: %s\nAlready up to date: %s\nSkipped: %s\nFailed: %s\n' \
            "$C_CLONED" "$C_UPDATED" "$C_UPTODATE" "$C_SKIPPED" "$C_FAILED"

        printf '\nREPOSITORIES NOT FULLY SYNCED\n----------------------------\n'
        if [[ ${#SKIP_PATHS[@]} -eq 0 ]]; then
            printf 'None recorded.\n'
        else
            for i in "${!SKIP_PATHS[@]}"; do
                printf '\n- %s\n  Reason: %s\n' "${SKIP_PATHS[$i]}" "${SKIP_REASONS[$i]}"
                if [[ -n "${SKIP_DETAILS[$i]}" ]]; then
                    printf '  Local Git status:\n'
                    while IFS= read -r detail_line; do printf '    %s\n' "$detail_line"; done <<< "${SKIP_DETAILS[$i]}"
                fi
            done
        fi

        printf '\nFAILED ITEMS\n------------\n'
        if [[ ${#FAILURE_DETAILS[@]} -eq 0 ]]; then
            printf 'None recorded.\n'
        else
            for detail_line in "${FAILURE_DETAILS[@]}"; do printf -- '- %s\n' "$detail_line"; done
        fi
    } > "$BASE_REPORT_TMP"
    chmod 600 "$BASE_REPORT_TMP"
    mv -f -- "$BASE_REPORT_TMP" "$report_file"
    BASE_REPORT_TMP=""
    info "Refreshed base report: ${report_file}"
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
info "Token        : $([[ -n "$TOKEN" ]] && printf configured || printf none) from ${TOKEN_SRC} (value hidden)"
info "Entities     : ${#E_NAME[@]} to process; specific repos: ${#P_NAME[@]}"
if [[ "$DRY_RUN" == 1 ]]; then
    info "Mode         : DRY RUN (repositories stay untouched; context reports are refreshed)"
fi

if [[ -z "$TOKEN" ]]; then
    warn "No token found: private repos will be invisible and GitHub limits you to 60 requests/hour."
    warn "Use --interactive to enter one privately, or set syncor_access_6d3f in ${CONF_FILE}."
fi

# Ask GitHub who the token belongs to and what it can see (private repos need it)
check_token() {
    [[ -n "$TOKEN" ]] || return 0
    local hdr body code login scopes
    hdr="$(mktemp)"
    if ! body="$(curl -sS --max-time 20 -D "$hdr" \
            -H "Accept: application/vnd.github+json" \
            --config "$AUTH_CURL_CONFIG" https://api.github.com/user 2>&1)"; then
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
        record_failure "$entity" "could not list GitHub repositories"
        warn "${entity}: could not list repos, this entity will be skipped"
    fi
done

for i in "${!P_NAME[@]}"; do
    specific_target="${PROJECTS_DIR}/${P_DIR[$i]}"
    TOTAL=$((TOTAL + 1))
    if [[ "${P_PRIVATE[$i]}" == true ]]; then
        PLAN_PRIV=$((PLAN_PRIV + 1))
    fi
    if [[ -e "$specific_target" ]]; then
        PLAN_HERE=$((PLAN_HERE + 1))
        ok "${P_OWNER[$i]}/${P_NAME[$i]}: already local at ${specific_target}"
    else
        PLAN_NEW=$((PLAN_NEW + 1))
        info "${P_OWNER[$i]}/${P_NAME[$i]}: will clone branch ${P_BRANCH[$i]:-default} into ${specific_target}"
    fi
done

step "The plan"
say "  Repos found on GitHub : ${TOTAL} (${PLAN_PRIV} private)"
say "  To clone (new)        : ${PLAN_NEW}"
say "  To check / update     : ${PLAN_HERE}"
say "  Rules                 : never overwrite, never force, only fast-forward clean repos"

if [[ "$DRY_RUN" == 1 ]]; then
    refresh_reports "dry run; repository contents unchanged"
    refresh_base_report "dry run; repository contents unchanged"
    printf '\n'
    ok "Dry run finished. Repository contents are unchanged; reports were refreshed."
    exit 0
fi

if [[ "$TOTAL" -eq 0 ]]; then
    refresh_reports "completed; no repositories found in GitHub listing"
    refresh_base_report "completed; no repositories found in GitHub listing"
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

for i in "${!P_NAME[@]}"; do
    idx=$((idx + 1))
    specific_url="https://github.com/${P_OWNER[$i]}/${P_NAME[$i]}.git"
    sync_repo "$idx" "$TOTAL" "${P_DIR[$i]}" "$specific_url" "$PROJECTS_DIR" \
        "${P_PRIVATE[$i]}" "${P_BRANCH[$i]}" "${P_DEPTH[$i]}" "${P_FILTER[$i]}" \
        "${P_OWNER[$i]}/${P_NAME[$i]}"
done

refresh_reports "completed"
refresh_base_report "completed"
print_summary

printf '\n'
if [[ "$C_FAILED" -eq 0 ]]; then
    ok "All done. Your repos are where they belong. Go build something great."
else
    warn "Done, but ${C_FAILED} item(s) failed. Re-run me, I am idempotent and polite."
fi
