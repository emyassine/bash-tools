#!/usr/bin/env bash
# Shared colors, metadata readers, help renderer, and command dispatcher.

BT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -t 1 && -z "${NO_COLOR:-}" && "${CLICOLOR:-1}" != 0 ]]; then
    BT_RESET=$'\033[0m'; BT_BOLD=$'\033[1m'; BT_DIM=$'\033[2m'
    BT_RED=$'\033[31m'; BT_GREEN=$'\033[32m'; BT_YELLOW=$'\033[33m'
    BT_BLUE=$'\033[34m'; BT_CYAN=$'\033[36m'; BT_MAGENTA=$'\033[35m'
else
    BT_RESET=''; BT_BOLD=''; BT_DIM=''; BT_RED=''; BT_GREEN=''; BT_YELLOW=''
    BT_BLUE=''; BT_CYAN=''; BT_MAGENTA=''
fi

bt_error() { printf '%s%sError:%s %s\n' "$BT_RED" "$BT_BOLD" "$BT_RESET" "$*" >&2; }
bt_comment_meta() { # FILE KEY; parse #@key: value or #@key=value comments, never evaluate them.
    local file=$1 key=$2
    [[ -f $file ]] || return 0
    awk -v want="$key" '
        /^#@/ {
            line = $0
            sub(/^#@/, "", line)
            eq = index(line, "=")
            colon = index(line, ":")
            if (!eq) sep = colon
            else if (!colon || eq < colon) sep = eq
            else sep = colon
            if (!sep || substr(line, 1, sep - 1) != want) next
            value = substr(line, sep + 1)
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            print value
        }
    ' "$file"
}
bt_tool_file() { printf '%s/%s.exec.sh' "$1" "${1##*/}"; }
bt_tool_name() {
    local name
    name=$(bt_comment_meta "$(bt_tool_file "$1")" name)
    printf '%s' "${name:-${1##*/}}"
}
bt_tool_description() { bt_comment_meta "$(bt_tool_file "$1")" description; }
bt_tool_metadata() { bt_comment_meta "$(bt_tool_file "$1")" meta; }
bt_command_description() { bt_comment_meta "$1/commands/$2.sh" description; }

bt_list_tools() {
    local dir id name description
    printf '\n%s%sTOOLS%s\n' "$BT_BOLD" "$BT_MAGENTA" "$BT_RESET"
    for dir in "$BT_ROOT"/*/; do
        [[ -f "$(bt_tool_file "${dir%/}")" && -f "$dir/commands/main.sh" ]] || continue
        id=${dir%/}; id=${id##*/}
        name=$(bt_tool_name "$dir")
        description=$(bt_tool_description "$dir")
        printf '  %s%-20s%s %s%s%s\n' "$BT_CYAN" "$id" "$BT_RESET" "$BT_DIM" "${name:-$description}" "$BT_RESET"
        [[ -z $name || -z $description || $name == "$description" ]] ||
            printf '  %-20s %s\n' '' "$description"
    done
}

bt_general_help() {
    printf '%s%sBASH TOOLS%s  %sPersonal command registry%s\n' "$BT_BOLD" "$BT_BLUE" "$BT_RESET" "$BT_DIM" "$BT_RESET"
    printf '\n%sUSAGE%s\n' "$BT_BOLD" "$BT_RESET"
    printf '  %s/bash-tools.sh <tool> [command] [arguments...]%s\n' "$BT_ROOT" "$BT_RESET"
    printf '\n%sEXAMPLES%s\n' "$BT_BOLD" "$BT_RESET"
    printf '  %sbash-tools.sh killport 8000%s       Run a tool directly\n' "$BT_GREEN" "$BT_RESET"
    printf '  %sbash-tools.sh mariadb dbs%s         Run a named command\n' "$BT_GREEN" "$BT_RESET"
    printf '  %sbash-tools.sh webdeploy relay%s     Run the web deployment relay\n' "$BT_GREEN" "$BT_RESET"
    printf '  %sbash-tools.sh <tool> --help%s       Show tool and command help\n' "$BT_GREEN" "$BT_RESET"
    bt_list_tools
    printf '\n%sTip:%s use %sNO_COLOR=1%s to disable colors.\n' "$BT_YELLOW" "$BT_RESET" "$BT_CYAN" "$BT_RESET"
}

bt_tool_help() {
    local dir=$1 id=${1##*/} name description metadata file command desc
    name=$(bt_tool_name "$dir")
    description=$(bt_tool_description "$dir")
    metadata=$(bt_tool_metadata "$dir")
    printf '%s%s%s%s  %s%s\n' "$BT_BOLD" "$BT_BLUE" "$name" "$BT_RESET" "$id" "$BT_RESET"
    printf '\n%s\n' "$description"
    if [[ -n $metadata ]]; then
        printf '\n%sMETADATA%s\n' "$BT_BOLD" "$BT_RESET"
        while IFS= read -r desc; do
            [[ -n $desc ]] && printf '  %s%s%s\n' "$BT_DIM" "$desc" "$BT_RESET"
        done <<< "$metadata"
    fi
    printf '\n%sUSAGE%s\n  %sbash-tools.sh %s [command] [arguments...]%s\n' "$BT_BOLD" "$BT_RESET" "$BT_GREEN" "$id" "$BT_RESET"
    printf '\n%sCOMMANDS%s\n' "$BT_BOLD" "$BT_RESET"
    printf '  %s%-22s%s %s\n' "$BT_CYAN" '(default)' "$BT_RESET" "$(bt_command_description "$dir" main)"
    for file in "$dir"/commands/*.sh; do
        [[ -f $file ]] || continue
        command=${file##*/}; command=${command%.sh}
        [[ $command == main ]] && continue
        desc=$(bt_command_description "$dir" "$command")
        printf '  %s%-22s%s %s\n' "$BT_CYAN" "$command" "$BT_RESET" "${desc:-Run the $command command.}"
    done
    printf '\n%sDirect launcher:%s %s/%s.exec.sh\n' "$BT_DIM" "$BT_RESET" "$dir" "$id"
}

bt_dispatch() {
    local tool=${1:-} dir command=main command_file
    if [[ -z $tool || $tool == -h || $tool == --help || $tool == help ]]; then
        bt_general_help
        return 0
    fi
    shift
    dir="$BT_ROOT/$tool"
    if [[ ! -d $dir || ! -f "$(bt_tool_file "$dir")" || ! -f $dir/commands/main.sh ]]; then
        bt_error "Unknown tool '$tool'."
        bt_list_tools >&2
        return 2
    fi
    if (($#)) && [[ $1 == -h || $1 == --help || $1 == help ]]; then
        bt_tool_help "$dir"
        return 0
    fi
    if (($#)) && [[ -f "$dir/commands/$1.sh" ]]; then
        command=$1
        shift
        if (($#)) && [[ $1 == -h || $1 == --help ]]; then
            bt_tool_help "$dir"
            return 0
        fi
    fi
    command_file="$dir/commands/$command.sh"
    exec bash "$command_file" "$@"
}
