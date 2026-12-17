#!/usr/bin/env bash
set -euo pipefail

# fcount: quick directory overview (files, size, file types, largest files, Git repos)
# Single disk pass, live spinner with progress, optional report (Markdown / JSON / text).

if [[ -t 1 && -z "${NO_COLOR:-}" && "${CLICOLOR:-1}" != 0 && "${FORCE_NO_COLOR:-0}" == 0 ]]; then
    RESET=$'\033[0m'; BOLD=$'\033[1m'; DIM=$'\033[2m'
    RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'
    BLUE=$'\033[34m'; CYAN=$'\033[36m'; MAGENTA=$'\033[35m'
else
    RESET=''; BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''
    BLUE=''; CYAN=''; MAGENTA=''
fi

usage() {
    cat <<'USAGE'
Usage: fcount.sh [options] [DIRECTORY]

Summarize a directory: files, folders, size, file types, largest files
and Git repositories. Offers to save a report when run interactively.

Options:
  -n, --top N           Rows shown per section (default: 10)
  -r, --report FILE     Write a report to FILE (.md, .json or .txt), no prompt
      --no-report       Never offer to save a report
      --no-extensions   Hide the file type breakdown
      --no-git          Skip Git repository analysis
  -h, --help            Show this help
USAGE
}

# ───────────────────────── Helpers ─────────────────────────

fmt_num() {
    local n=$1 out=''
    while ((${#n} > 3)); do out=",${n: -3}$out"; n=${n:0:${#n}-3}; done
    printf '%s%s' "$n" "$out"
}

hsize() {
    awk -v b="$1" 'BEGIN {
        split("B KB MB GB TB", u, " "); i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i]
    }'
}

bar() {  # bar VALUE MAX [WIDTH]: filled proportionally to MAX, 1/8-block precision
    local v=$1 max=$2 w=${3:-16} e full rem i s=''
    local -a part=('' '▏' '▎' '▍' '▌' '▋' '▊' '▉')
    if ((max <= 0)); then e=0; else e=$((v * w * 8 / max)); fi
    if ((v > 0 && e == 0)); then e=1; fi
    if ((e > w * 8)); then e=$((w * 8)); fi
    full=$((e / 8)); rem=$((e % 8))
    for ((i = 0; i < full; i++)); do s+='█'; done
    if ((rem > 0)); then s+="${part[rem]}"; full=$((full + 1)); fi
    for ((i = full; i < w; i++)); do s+='░'; done
    printf '%s' "$s"
}

trunc_right() {  # keep the start, add ellipsis
    local s=$1 m=$2
    if ((${#s} > m)); then printf '%s…' "${s:0:m-1}"; else printf '%s' "$s"; fi
}

trunc_left() {   # keep the end (file names), add ellipsis
    local s=$1 m=$2
    if ((${#s} > m)); then printf '…%s' "${s: -$((m-1))}"; else printf '%s' "$s"; fi
}

hline() { local i s=''; for ((i = 0; i < $1; i++)); do s+='─'; done; printf '%s%s%s\n' "$DIM" "$s" "$RESET"; }

term_cols() {
    local c=${COLUMNS:-}
    [[ -n "$c" ]] || c=$(tput cols 2>/dev/null || true)
    [[ "$c" =~ ^[0-9]+$ ]] || c=80
    if ((c < 60)); then c=60; fi
    if ((c > 120)); then c=120; fi
    printf '%d' "$c"
}

json_str() {
    printf '%s' "$1" | awk 'BEGIN { ORS = "" } {
        gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, "\\t"); gsub(/\r/, ""); print
    }'
}

md_cell() { printf '%s' "${1//|/\\|}"; }

unique_path() {
    local p=$1 base ext n=1
    [[ -e "$p" ]] || { printf '%s' "$p"; return; }
    base=${p%.*}; ext=${p##*.}
    while [[ -e "${base}-${n}.${ext}" ]]; do n=$((n + 1)); done
    printf '%s' "${base}-${n}.${ext}"
}

# ───────────────────────── Spinner ─────────────────────────

FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
status_file=''; spin_pid=''; tmpdir=''; started=$SECONDS

start_spinner() {
    status_file="$tmpdir/status"
    printf '%s' "$1" > "$status_file"
    [[ -t 2 ]] || return 0
    local width
    width=$(term_cols)
    printf '\033[?25l' >&2
    (
        t0=$SECONDS; i=0; msg=''
        while :; do
            new=$(<"$status_file") || new=''
            if [[ -n "$new" ]]; then msg=$new; fi
            printf '\r\033[K%s%s%s %s %s(%ds)%s' \
                "$CYAN" "${FRAMES[i % 10]}" "$RESET" "$(trunc_right "$msg" $((width - 12)))" \
                "$DIM" $((SECONDS - t0)) "$RESET" >&2
            i=$((i + 1))
            sleep 0.08
        done
    ) &
    spin_pid=$!
}

set_status() { if [[ -n "$status_file" ]]; then printf '%s' "$1" > "$status_file"; fi; }

stop_spinner() {
    if [[ -n "$spin_pid" ]]; then
        kill "$spin_pid" 2>/dev/null || true
        wait "$spin_pid" 2>/dev/null || true
        spin_pid=''
        printf '\r\033[K\033[?25h' >&2
    fi
}

cleanup() { stop_spinner; if [[ -n "$tmpdir" ]]; then rm -rf "$tmpdir"; fi; return 0; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# ───────────────────────── Arguments ─────────────────────────

show_ext=yes; show_git=yes; top=10; target=''; report_mode=ask; report_file=''
while (($#)); do
    case "$1" in
        -n|--top)
            shift
            [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || { printf 'Invalid value for --top\n' >&2; exit 2; }
            top=$1 ;;
        -r|--report)
            shift
            [[ -n "${1:-}" ]] || { printf '--report needs a file name\n' >&2; exit 2; }
            report_file=$1; report_mode=file ;;
        --no-report) report_mode=no ;;
        --no-extensions) show_ext=no ;;
        --no-git) show_git=no ;;
        -h|--help) usage; exit 0 ;;
        --) shift; (($# <= 1)) || { usage >&2; exit 2; }; target=${1:-}; break ;;
        -*) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        *) [[ -z "$target" ]] || { printf 'Only one directory may be specified.\n' >&2; exit 2; }; target=$1 ;;
    esac
    shift
done

target="${target:-.}"
abs_dir="$(cd "$target" 2>/dev/null && pwd -P)" || { printf 'Cannot access directory: %s\n' "$target" >&2; exit 1; }
tmpdir=$(mktemp -d)

# ───────────────────────── Scan (single pass) ─────────────────────────

start_spinner 'Starting scan…'

{ find "$abs_dir" -printf '%y\t%s\t%b\t%p\0' 2>/dev/null || true; } |
awk -v RS='\0' -v dir="$tmpdir" -v status="$tmpdir/status" '
function base(p,   n) { n = p; sub(/.*\//, "", n); return n }
{
    t = substr($0, 1, 1)
    r = substr($0, index($0, "\t") + 1); j = index(r, "\t")
    sz = substr(r, 1, j - 1) + 0; r = substr(r, j + 1)
    j = index(r, "\t"); blk = substr(r, 1, j - 1) + 0; p = substr(r, j + 1)
    n++; blocks += blk
    name = base(p)

    if (n % 3000 == 0) {
        printf "Scanning… %d entries (%d files, %d folders)", n, files, dirs > status
        close(status)
    }

    if (name == ".git" && (t == "d" || t == "f")) print p > (dir "/git")
    if (t == "d") { dirs++; next }
    if (t == "l") { links++; next }
    if (t != "f") next

    files++; bytes += sz
    if (sz == 0) empty++

    # Classify: hidden file / no extension / real extension (looks like a file type)
    if (name ~ /^\.[^.]+$/) ext = "(hidden file)"
    else if (name !~ /\./)  ext = "(no extension)"
    else {
        e = name; sub(/^.*\./, "", e); e = tolower(e)
        if (e ~ /^[a-z0-9_+]+$/ && e ~ /[a-z]/ && length(e) <= 10) ext = "." e
        else ext = "(no extension)"
    }

    cnt[ext]++; sum[ext] += sz
    if (ext ~ /^\(/ && ns[ext] < 4 && !((ext SUBSEP name) in seen)) {
        seen[ext SUBSEP name] = 1; ns[ext]++
        smp[ext] = smp[ext] (smp[ext] == "" ? "" : ", ") name
    }

    if (sz > bigsz[5]) {
        k = 5; bigsz[5] = sz; bigp[5] = p
        while (k > 1 && bigsz[k] > bigsz[k-1]) {
            ts = bigsz[k]; bigsz[k] = bigsz[k-1]; bigsz[k-1] = ts
            tp = bigp[k];  bigp[k]  = bigp[k-1];  bigp[k-1]  = tp
            k--
        }
    }
}
END {
    printf "%d\t%d\t%d\t%d\t%d\t%d\n", files, dirs - 1, links, empty, bytes, blocks * 512 > (dir "/sum")
    for (e in cnt) printf "%s\t%d\t%d\t%s\n", e, cnt[e], sum[e], smp[e] > (dir "/ext")
    for (k = 1; k <= 5; k++) if (bigsz[k] > 0) printf "%d\t%s\n", bigsz[k], bigp[k] > (dir "/big")
}'

touch "$tmpdir/sum" "$tmpdir/ext" "$tmpdir/big" "$tmpdir/git" "$tmpdir/owners"
files=0; dirs=0; links=0; empty=0; bytes=0; disk=0
IFS=$'\t' read -r files dirs links empty bytes disk < "$tmpdir/sum" || true
if ((dirs < 0)); then dirs=0; fi

# ───────────────────────── Git (with progress) ─────────────────────────

repo_count=0
if [[ "$show_git" == yes && -s "$tmpdir/git" ]]; then
    mapfile -t git_markers < "$tmpdir/git"
    repo_count=${#git_markers[@]}
    i=0
    for marker in "${git_markers[@]}"; do
        i=$((i + 1))
        repo=${marker%/.git}
        set_status "Reading Git remotes… ${i}/${repo_count}  ${repo#"$abs_dir"/}"
        remote=$(git -C "$repo" config --get remote.origin.url 2>/dev/null || true)
        owner='(no origin remote)'
        if [[ -n "$remote" ]]; then
            normalized=${remote%.git}
            normalized=${normalized#https://}; normalized=${normalized#http://}
            normalized=${normalized#ssh://};   normalized=${normalized#git@}
            normalized=${normalized/:/\/}
            host=''; own=''
            IFS=/ read -r host own _ <<< "$normalized" || true
            owner="${host:-?}/${own:-(unknown owner)}"
        fi
        printf '%s\n' "$owner" >> "$tmpdir/owners"
    done
    set_status 'Preparing results…'
fi

# Sorted data for display and reports
sort -t$'\t' -k2,2nr -k1,1 "$tmpdir/ext" > "$tmpdir/ext_sorted"
if [[ -s "$tmpdir/owners" ]]; then
    sort "$tmpdir/owners" | uniq -c | sort -rn -k1,1 | awk '{ c=$1; $1=""; sub(/^ /, ""); printf "%d\t%s\n", c, $0 }' > "$tmpdir/owners_sorted"
else
    : > "$tmpdir/owners_sorted"
fi

stop_spinner
elapsed=$((SECONDS - started))

# ───────────────────────── Rendering ─────────────────────────

render() {
    local cols=$1 i vw=0 lw=20 pad

    printf '\n%s fcount %s· Directory overview%s\n' "$BOLD$CYAN" "$RESET$DIM" "$RESET"
    printf '%s%s%s\n' "$DIM" "$(trunc_left "$abs_dir" $((cols - 2)))" "$RESET"
    hline $((cols > 72 ? 72 : cols))

    local v_files v_dirs v_links v_data v_disk v_git
    v_files=$(fmt_num "$files"); v_dirs=$(fmt_num "$dirs"); v_links=$(fmt_num "$links")
    v_data=$(hsize "$bytes"); v_disk=$(hsize "$disk"); v_git=$(fmt_num "$repo_count")
    for v in "$v_files" "$v_dirs" "$v_links" "$v_data" "$v_disk" "$v_git"; do
        if ((${#v} > vw)); then vw=${#v}; fi
    done
    kv() { printf '  %s%-*s%s %s%*s%s  %s%s%s\n' "$DIM" "$lw" "$1" "$RESET" "$BOLD" "$vw" "$2" "$RESET" "$DIM" "${3:-}" "$RESET"; }
    kv 'Files'        "$v_files" "($(fmt_num "$empty") empty)"
    kv 'Folders'      "$v_dirs"
    if ((links > 0)); then kv 'Symlinks' "$v_links"; fi
    kv 'Data size'    "$v_data"  'sum of file sizes'
    kv 'Disk usage'   "$v_disk"  'allocated blocks on disk'
    if [[ "$show_git" == yes ]]; then kv 'Git repositories' "$v_git"; fi

    # ── File types
    if [[ "$show_ext" == yes && "$files" -gt 0 ]]; then
        local -a t_name=() t_cnt=() t_raw=() t_pcs=() t_size=() t_smp=()
        local ext cnt sz smp pct nw=4 cw=5 sw=4 special=0 ps
        while IFS=$'\t' read -r ext cnt sz smp; do
            pct=$((cnt * 100 / files))
            if ((pct == 0)); then ps='<1%'; else ps="${pct}%"; fi
            t_name+=("$ext"); t_cnt+=("$(fmt_num "$cnt")"); t_raw+=("$cnt"); t_pcs+=("$ps")
            t_size+=("$(hsize "$sz")"); t_smp+=("$smp")
            if [[ "$ext" == \(* ]]; then special=1; fi
            if ((${#ext} > nw)); then nw=${#ext}; fi
            if ((${#t_cnt[-1]} > cw)); then cw=${#t_cnt[-1]}; fi
            if ((${#t_size[-1]} > sw)); then sw=${#t_size[-1]}; fi
        done < <(head -n "$top" "$tmpdir/ext_sorted")

        printf '\n%sFile types%s\n' "$BOLD$CYAN" "$RESET"
        printf '  %s%-*s  %*s  %-16s  %4s  %*s%s\n' "$DIM" "$nw" 'Type' "$cw" 'Count' '' 'Share' "$sw" 'Size' "$RESET"
        for i in "${!t_name[@]}"; do
            local color=$GREEN
            if [[ "${t_name[i]}" == \(* ]]; then color=$YELLOW; fi
            printf '  %s%-*s%s  %*s  %s%s%s  %4s  %*s\n' \
                "$color" "$nw" "${t_name[i]}" "$RESET" "$cw" "${t_cnt[i]}" \
                "$BLUE" "$(bar "${t_raw[i]}" "${t_raw[0]}" 16)" "$RESET" "${t_pcs[i]}" "$sw" "${t_size[i]}"
            if [[ -n "${t_smp[i]}" ]]; then
                printf '  %s%*s  ↳ e.g. %s%s\n' "$DIM" "$nw" '' "$(trunc_right "${t_smp[i]}" $((cols - nw - 14)))" "$RESET"
            fi
        done
        local total_types
        total_types=$(wc -l < "$tmpdir/ext_sorted" | tr -d ' ')
        if ((total_types > top)); then
            printf '  %s… and %d more types (use --top N to show more)%s\n' "$DIM" $((total_types - top)) "$RESET"
        fi
        if ((special)); then
            printf '\n  %sLegend%s\n' "$BOLD" "$RESET"
            printf '  %s(no extension)%s  no dot in the name, or a suffix that is a version/date/hash\n' "$YELLOW" "$RESET"
            printf '  %s(hidden file)%s   starts with a dot: .gitignore, .env, .bashrc\n' "$YELLOW" "$RESET"
        fi
    fi

    # ── Largest files
    if [[ -s "$tmpdir/big" ]]; then
        local -a b_size=() b_path=()
        local bsz bp
        sw=4
        while IFS=$'\t' read -r bsz bp; do
            b_size+=("$(hsize "$bsz")"); b_path+=("${bp#"$abs_dir"/}")
            if ((${#b_size[-1]} > sw)); then sw=${#b_size[-1]}; fi
            if ((${#b_size[@]} >= top)); then break; fi
        done < "$tmpdir/big"
        printf '\n%sLargest files%s\n' "$BOLD$CYAN" "$RESET"
        for i in "${!b_size[@]}"; do
            printf '  %s%*s%s  %s\n' "$YELLOW" "$sw" "${b_size[i]}" "$RESET" "$(trunc_left "${b_path[i]}" $((cols - sw - 4)))"
        done
    fi

    # ── Git owners
    if [[ -s "$tmpdir/owners_sorted" ]]; then
        local -a g_cnt=() g_own=()
        local gc go gw=5
        while IFS=$'\t' read -r gc go; do
            g_cnt+=("$gc"); g_own+=("$go")
            if ((${#gc} > gw)); then gw=${#gc}; fi
            if ((${#g_cnt[@]} >= top)); then break; fi
        done < "$tmpdir/owners_sorted"
        printf '\n%sGit repositories by origin owner%s\n' "$BOLD$CYAN" "$RESET"
        printf '  %s%*s  %-12s  %s%s\n' "$DIM" "$gw" 'Repos' '' 'Owner' "$RESET"
        for i in "${!g_cnt[@]}"; do
            printf '  %s%*s%s  %s%s%s  %s\n' "$MAGENTA$BOLD" "$gw" "${g_cnt[i]}" "$RESET" \
                "$BLUE" "$(bar "${g_cnt[i]}" "${g_cnt[0]}" 12)" "$RESET" "$(trunc_right "${g_own[i]}" $((cols - gw - 18)))"
        done
    fi
}

render "$(term_cols)"
printf '\n%sDone in %ds%s\n\n' "$DIM" "$elapsed" "$RESET"

# ───────────────────────── Reports ─────────────────────────

write_md() {
    local out=$1 ext cnt sz smp bsz bp gc go n
    {
        printf '# fcount report\n\n'
        printf -- '- **Directory:** `%s`\n- **Generated:** %s\n- **Scan time:** %ds\n\n' "$abs_dir" "$(date '+%Y-%m-%d %H:%M:%S')" "$elapsed"
        printf '## Summary\n\n| Metric | Value |\n|---|---:|\n'
        printf '| Files | %s |\n| Empty files | %s |\n| Folders | %s |\n| Symlinks | %s |\n' \
            "$(fmt_num "$files")" "$(fmt_num "$empty")" "$(fmt_num "$dirs")" "$(fmt_num "$links")"
        printf '| Data size | %s |\n| Disk usage | %s |\n' "$(hsize "$bytes")" "$(hsize "$disk")"
        if [[ "$show_git" == yes ]]; then printf '| Git repositories | %s |\n' "$(fmt_num "$repo_count")"; fi
        if [[ "$show_ext" == yes && "$files" -gt 0 ]]; then
            printf '\n## File types\n\n| Type | Count | Share | Size | Examples |\n|---|---:|---:|---:|---|\n'
            n=0
            while IFS=$'\t' read -r ext cnt sz smp; do
                n=$((n + 1)); if ((n > top)); then break; fi
                printf '| `%s` | %s | %d%% | %s | %s |\n' "$ext" "$(fmt_num "$cnt")" $((cnt * 100 / files)) "$(hsize "$sz")" "$(md_cell "$smp")"
            done < "$tmpdir/ext_sorted"
        fi
        if [[ -s "$tmpdir/big" ]]; then
            printf '\n## Largest files\n\n| Size | Path |\n|---:|---|\n'
            n=0
            while IFS=$'\t' read -r bsz bp; do
                n=$((n + 1)); if ((n > top)); then break; fi
                printf '| %s | `%s` |\n' "$(hsize "$bsz")" "$(md_cell "${bp#"$abs_dir"/}")"
            done < "$tmpdir/big"
        fi
        if [[ -s "$tmpdir/owners_sorted" ]]; then
            printf '\n## Git repositories by origin owner\n\n| Repos | Owner |\n|---:|---|\n'
            n=0
            while IFS=$'\t' read -r gc go; do
                n=$((n + 1)); if ((n > top)); then break; fi
                printf '| %s | %s |\n' "$gc" "$(md_cell "$go")"
            done < "$tmpdir/owners_sorted"
        fi
    } > "$out"
}

write_json() {
    local out=$1 ext cnt sz smp bsz bp gc go first
    {
        printf '{\n  "directory": "%s",\n  "generated": "%s",\n  "scan_seconds": %d,\n' "$(json_str "$abs_dir")" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$elapsed"
        printf '  "summary": {"files": %d, "empty_files": %d, "folders": %d, "symlinks": %d, "data_bytes": %d, "disk_bytes": %d, "git_repositories": %d},\n' \
            "$files" "$empty" "$dirs" "$links" "$bytes" "$disk" "$repo_count"
        printf '  "types": ['
        first=1
        while IFS=$'\t' read -r ext cnt sz smp; do
            if ((first)); then first=0; else printf ','; fi
            printf '\n    {"type": "%s", "count": %d, "bytes": %d, "examples": "%s"}' "$(json_str "$ext")" "$cnt" "$sz" "$(json_str "$smp")"
        done < "$tmpdir/ext_sorted"
        printf '\n  ],\n  "largest_files": ['
        first=1
        while IFS=$'\t' read -r bsz bp; do
            if ((first)); then first=0; else printf ','; fi
            printf '\n    {"bytes": %d, "path": "%s"}' "$bsz" "$(json_str "${bp#"$abs_dir"/}")"
        done < "$tmpdir/big"
        printf '\n  ],\n  "git_owners": ['
        first=1
        while IFS=$'\t' read -r gc go; do
            if ((first)); then first=0; else printf ','; fi
            printf '\n    {"owner": "%s", "repositories": %d}' "$(json_str "$go")" "$gc"
        done < "$tmpdir/owners_sorted"
        printf '\n  ]\n}\n'
    } > "$out"
}

write_txt() {
    local out=$1
    (
        RESET=''; BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; MAGENTA=''
        render 100
        printf '\nGenerated: %s (scan: %ds)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$elapsed"
    ) > "$out"
}

make_report() {  # make_report PATH
    local path=$1 fmt=md
    case "${path##*.}" in json) fmt=json ;; txt) fmt=txt ;; esac
    path=$(unique_path "$path")
    case "$fmt" in md) write_md "$path" ;; json) write_json "$path" ;; txt) write_txt "$path" ;; esac
    printf '%sReport saved:%s %s\n\n' "$GREEN" "$RESET" "$path"
}

default_report_name() {
    local base
    base=$(basename "$abs_dir"); [[ "$base" != / ]] || base=root
    printf 'fcount-report-%s-%s' "${base//[^A-Za-z0-9._-]/_}" "$(date '+%Y%m%d-%H%M%S')"
}

if [[ "$report_mode" == file ]]; then
    make_report "$report_file"
elif [[ "$report_mode" == ask && -t 0 && -t 1 ]]; then
    printf 'Save a report? [y/N] '
    IFS= read -r answer || answer=''
    case "$answer" in
        y|Y|yes|YES)
            printf 'Format: [1] Markdown  [2] JSON  [3] Plain text (default 1): '
            IFS= read -r choice || choice=''
            case "$choice" in 2) rext=json ;; 3) rext=txt ;; *) rext=md ;; esac
            dflt="$(default_report_name).${rext}"
            printf 'File name [%s]: ' "$dflt"
            IFS= read -r fname || fname=''
            printf '\n'
            make_report "${fname:-$dflt}" ;;
    esac
fi
