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

Duplicate detection (separate analysis, separate report):
  -d, --duplicates      Run the duplicate analysis (otherwise it is offered at the end)
      --duplicates-only Skip the overview, run only the duplicate analysis
      --no-duplicates   Never offer the duplicate analysis
      --dup-mode MODE   files | deps | all           (default: all)
      --dup-min-size S  Ignore files smaller than S  (e.g. 1, 10KB, 1MB; default: 1 byte)
      --dup-ext LIST    Only these extensions        (e.g. svg,png)
      --dup-skip-deps   Skip node_modules, vendor, venv, site-packages in the file scan
      --dup-report FILE Write the duplicate report (.md, .json, .txt or .tsv)
      --dup-plan FILE   Write a review script (every command is commented out)

Nothing is ever deleted: the plan script only lists candidate commands.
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

parse_size() {  # "10KB", "1.5m", "2048" -> bytes
    local s=${1,,} num unit
    s=${s// /}
    [[ "$s" =~ ^([0-9]+(\.[0-9]+)?)(b|k|kb|kib|m|mb|mib|g|gb|gib)?$ ]] || return 1
    num=${BASH_REMATCH[1]}; unit=${BASH_REMATCH[3]:-b}
    awk -v n="$num" -v u="$unit" 'BEGIN { m = 1; if (u ~ /^k/) m = 1024; else if (u ~ /^m/) m = 1048576; else if (u ~ /^g/) m = 1073741824; printf "%d", n * m }'
}

norm_ext_list() {  # "SVG, .png" -> "svg,png"
    local s=${1,,}
    s=${s//./}; s=${s// /}
    [[ -z "$s" || "$s" =~ ^[a-z0-9_+,]+$ ]] || return 1
    printf '%s' "$s"
}

prompt() {  # prompt MESSAGE DEFAULT -> prints the answer (prompt goes to stderr)
    local ans=''
    printf '%s' "$1" >&2
    IFS= read -r ans || ans=''
    printf '%s' "${ans:-$2}"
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
dup_run=ask; dup_only=no; dup_what=''; dup_min=''; dup_ext=''; dup_ext_set=0; dup_skip=''; dup_report_file=''; dup_plan_file=''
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
        -d|--duplicates) dup_run=yes ;;
        --duplicates-only) dup_run=yes; dup_only=yes ;;
        --no-duplicates) dup_run=no ;;
        --dup-mode)
            shift
            case "${1:-}" in files|deps|all) dup_what=$1 ;; *) printf '%s\n' '--dup-mode must be files, deps or all' >&2; exit 2 ;; esac ;;
        --dup-min-size)
            shift
            dup_min=$(parse_size "${1:-}") || { printf 'Invalid size for --dup-min-size\n' >&2; exit 2; } ;;
        --dup-ext)
            shift
            dup_ext=$(norm_ext_list "${1:-}") || { printf 'Invalid --dup-ext list\n' >&2; exit 2; }
            dup_ext_set=1 ;;
        --dup-skip-deps) dup_skip=yes ;;
        --dup-report)
            shift
            [[ -n "${1:-}" ]] || { printf '--dup-report needs a file name\n' >&2; exit 2; }
            dup_report_file=$1 ;;
        --dup-plan)
            shift
            [[ -n "${1:-}" ]] || { printf '--dup-plan needs a file name\n' >&2; exit 2; }
            dup_plan_file=$1 ;;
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
    kv() { printf '  %s%-*s%s %s%*s%s%s%s%s\n' "$DIM" "$lw" "$1" "$RESET" "$BOLD" "$vw" "$2" "$RESET" "$DIM" "${3:+  $3}" "$RESET"; }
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

if [[ "$dup_only" != yes ]]; then
    render "$(term_cols)"
    printf '\n%sDone in %ds%s\n\n' "$DIM" "$elapsed" "$RESET"
fi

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

if [[ "$dup_only" == yes ]]; then
    :
elif [[ "$report_mode" == file ]]; then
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

# ═════════════════════════════════════════════════════════════
# Duplicate analysis (separate from the overview, separate report)
# ═════════════════════════════════════════════════════════════

dup_jobs() { nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || printf '4'; }

# table SPEC HEADER COLS : rows on stdin, TAB-separated, no empty cells.
# SPEC (comma separated, one per column): l = left, r = right,
#   bN = bar of width N (cell = numeric value, scaled to the column max),
#   p = path (last column, truncated on the left), t = text (last column, truncated on the right)
table() {
    local spec=$1 hdr=$2 cols=$3
    local -a sp=() h=() f=() w=() k=() mx=() rows=()
    local line c n val cell out flex=-1 fixed=0 avail
    IFS=, read -ra sp <<< "$spec"
    IFS=$'\t' read -ra h <<< "$hdr"
    n=${#sp[@]}
    while IFS= read -r line; do if [[ -n "$line" ]]; then rows+=("$line"); fi; done
    if ((${#rows[@]} == 0)); then return 0; fi
    for ((c = 0; c < n; c++)); do
        k[c]=${sp[c]:0:1}; mx[c]=0
        case "${k[c]}" in
            b) w[c]=${sp[c]:1} ;;
            p|t) w[c]=${#h[c]}; flex=$c ;;
            *) w[c]=${#h[c]} ;;
        esac
    done
    for line in "${rows[@]}"; do
        IFS=$'\t' read -ra f <<< "$line"
        for ((c = 0; c < n; c++)); do
            val=${f[c]:-0}
            if [[ "${k[c]}" == b ]]; then
                if ((val > mx[c])); then mx[c]=$val; fi
            elif ((${#val} > w[c])); then
                w[c]=${#val}
            fi
        done
    done
    if ((flex >= 0)); then
        for ((c = 0; c < n; c++)); do if ((c != flex)); then fixed=$((fixed + w[c])); fi; done
        avail=$((cols - 2 - fixed - 2 * (n - 1)))
        if ((avail < 12)); then avail=12; fi
        if ((w[flex] > avail)); then w[flex]=$avail; fi
    fi
    out='  '
    for ((c = 0; c < n; c++)); do
        cell=${h[c]:-}
        case "${k[c]}" in
            r) printf -v cell '%*s' "${w[c]}" "$cell" ;;
            p|t) ;;
            *) printf -v cell '%-*s' "${w[c]}" "$cell" ;;
        esac
        if ((c > 0)); then out+='  '; fi
        out+=$cell
    done
    printf '%s%s%s\n' "$DIM" "$out" "$RESET"
    for line in "${rows[@]}"; do
        IFS=$'\t' read -ra f <<< "$line"
        out='  '
        for ((c = 0; c < n; c++)); do
            val=${f[c]:-}
            case "${k[c]}" in
                b) cell="$BLUE$(bar "${val:-0}" "${mx[c]}" "${w[c]}")$RESET" ;;
                r) printf -v cell '%*s' "${w[c]}" "$val" ;;
                p) cell=$(trunc_left "$val" "${w[c]}") ;;
                t) cell=$(trunc_right "$val" "${w[c]}") ;;
                *) printf -v cell '%-*s' "${w[c]}" "$val" ;;
            esac
            if ((c > 0)); then out+='  '; fi
            out+=$cell
        done
        printf '%s\n' "$out"
    done
}

# ── Settings (interactive questions, flags win over questions)

dup_settings() {
    local interactive=$1 ans hint
    if ((interactive)); then
        printf '\n%sDuplicate analysis%s\n' "$BOLD$CYAN" "$RESET"
        if [[ -z "$dup_what" ]]; then
            ans=$(prompt '  What to analyze? [1] Files + dependencies  [2] Files only  [3] Dependencies only (default 1): ' 1)
            case "$ans" in 2) dup_what=files ;; 3) dup_what=deps ;; *) dup_what=all ;; esac
        fi
        if [[ "$dup_what" != deps ]]; then
            if [[ -z "$dup_min" ]]; then
                while :; do
                    ans=$(prompt '  Minimum file size to consider (e.g. 1, 10KB, 1MB) [1 byte]: ' 1)
                    if dup_min=$(parse_size "$ans"); then break; fi
                    printf '  Invalid size.\n'
                done
            fi
            if ((dup_ext_set == 0)); then
                hint=$(awk -F'\t' '$1 ~ /^\./ { printf "%s%s", (n++ ? ", " : ""), $1; if (n == 3) exit }' "$tmpdir/ext_sorted" 2>/dev/null || true)
                while :; do
                    ans=$(prompt "  Only these extensions? (e.g. svg,png; most common here: ${hint:-n/a}) [all]: " '')
                    if dup_ext=$(norm_ext_list "$ans"); then break; fi
                    printf '  Invalid list.\n'
                done
            fi
            if [[ -z "$dup_skip" ]]; then
                ans=$(prompt '  Skip dependency folders (node_modules, vendor, venv…) in the file scan? [y/N]: ' n)
                case "$ans" in y|Y|yes|YES) dup_skip=yes ;; *) dup_skip=no ;; esac
            fi
        fi
    fi
    dup_what=${dup_what:-all}; dup_min=${dup_min:-1}; dup_skip=${dup_skip:-no}
}

# ── Exact duplicate files

dup_files() {
    local jobs big=4194304 first=1 e total
    local -a fargs=() prune=(.git) parts=()
    jobs=$(dup_jobs)
    if [[ "$dup_skip" == yes ]]; then prune+=(node_modules vendor .venv venv site-packages bower_components); fi
    fargs=("$abs_dir" '(')
    for e in "${prune[@]}"; do
        if ((first)); then first=0; else fargs+=(-o); fi
        fargs+=(-name "$e")
    done
    fargs+=(')' -type d -prune -o -type f)
    if ((dup_min > 0)); then fargs+=(-size "+$((dup_min - 1))c"); fi
    if [[ -n "$dup_ext" ]]; then
        IFS=, read -ra parts <<< "$dup_ext"
        first=1; fargs+=('(')
        for e in "${parts[@]}"; do
            if ((first)); then first=0; else fargs+=(-o); fi
            fargs+=(-iname "*.$e")
        done
        fargs+=(')')
    fi
    fargs+=(-printf '%s\t%D:%i\t%p\0')

    set_status 'Listing files…'
    { find "${fargs[@]}" 2>/dev/null || true; } |
    awk -F'\t' -v RS='\0' -v status="$tmpdir/status" -v hl="$tmpdir/dup_hl" '
        index($0, "\n") { next }
        { n++
          if (seen[$2]++) { links++; next }
          print $1 "\t" substr($0, length($1) + length($2) + 3)
          if (n % 5000 == 0) { printf "Listing files… %d found", n > status; close(status) } }
        END { printf "%d\t%d\n", n, links > hl }' > "$tmpdir/dup_all"
    dup_scanned=0; dup_hl=0
    IFS=$'\t' read -r dup_scanned dup_hl < "$tmpdir/dup_hl" || true

    set_status 'Comparing file sizes…'
    awk -F'\t' 'NR == FNR { c[$1]++; next } c[$1] > 1' "$tmpdir/dup_all" "$tmpdir/dup_all" > "$tmpdir/dup_cand"
    dup_cand=$(wc -l < "$tmpdir/dup_cand" | tr -d ' ')
    if ((dup_cand == 0)); then return 0; fi

    awk -F'\t' -v T="$big" -v small="$tmpdir/dup_small" -v large="$tmpdir/dup_large" '
        { if ($1 + 0 > T) print > large; else print substr($0, length($1) + 2) > small }' "$tmpdir/dup_cand"
    touch "$tmpdir/dup_small" "$tmpdir/dup_large"

    # Large files: cheap pre-filter on the first 64 KB
    : > "$tmpdir/dup_hash_in"
    cat "$tmpdir/dup_small" >> "$tmpdir/dup_hash_in"
    if [[ -s "$tmpdir/dup_large" ]]; then
        total=$(wc -l < "$tmpdir/dup_large" | tr -d ' ')
        cut -f2- "$tmpdir/dup_large" | tr '\n' '\0' |
            { xargs -0 -P "$jobs" -n 1 sh -c 'printf "%s\t%s\n" "$1" "$(head -c 65536 -- "$1" 2>/dev/null | sha256sum | cut -d" " -f1)"' sh || true; } |
            awk -v total="$total" -v status="$tmpdir/status" '{ i++; if (i % 5 == 0) { printf "Pre-checking large files… %d/%d", i, total > status; close(status) } print }' > "$tmpdir/dup_part"
        awk -F'\t' 'FILENAME == ARGV[1] { size[substr($0, index($0, "\t") + 1)] = $1; next }
            { h = substr($0, length($0) - 63); p = substr($0, 1, length($0) - 65); k = size[p] SUBSEP h; c[k]++; key[NR] = k; path[NR] = p }
            END { for (i in key) if (c[key[i]] > 1) print path[i] }' "$tmpdir/dup_large" "$tmpdir/dup_part" >> "$tmpdir/dup_hash_in"
    fi

    total=$(wc -l < "$tmpdir/dup_hash_in" | tr -d ' ')
    if ((total == 0)); then return 0; fi
    set_status "Hashing files… 0/$total"
    tr '\n' '\0' < "$tmpdir/dup_hash_in" |
        { xargs -0 -P "$jobs" -n 64 sha256sum -z -- 2>/dev/null || true; } |
        awk -v RS='\0' -v total="$total" -v status="$tmpdir/status" '
            { h = substr($0, 1, index($0, " ") - 1); p = substr($0, length(h) + 3); i++
              if (i % 200 == 0) { printf "Hashing files… %d/%d (%d%%)", i, total, i * 100 / total > status; close(status) }
              print h "\t" p }' > "$tmpdir/dup_hashes"

    set_status 'Grouping identical files…'
    awk -F'\t' -v base="$abs_dir" -v out="$tmpdir/dup_" '
        function toplevel(p,   r, i) { r = substr(p, length(base) + 2); i = index(r, "/"); return i ? substr(r, 1, i - 1) : "(root files)" }
        function ext_of(p,   n) { n = p; sub(/.*\//, "", n); if (n ~ /^\.[^.]*$/ || n !~ /\./) return "(none)"; sub(/^.*\./, "", n); n = tolower(n); return (n ~ /^[a-z0-9_+]+$/ && length(n) <= 10) ? "." n : "(none)" }
        function isdep(p) { return p ~ /\/(node_modules|vendor|\.venv|venv|site-packages|bower_components)\// }
        FILENAME == ARGV[1] { size[substr($0, index($0, "\t") + 1)] = $1 + 0; next }
        { h = $1; p = substr($0, index($0, "\t") + 1); c[h]++; mem[h] = mem[h] (c[h] > 1 ? "\n" : "") p }
        END {
            for (h in c) {
                if (c[h] < 2) continue
                m = split(mem[h], a, "\n"); sz = size[a[1]]; w = (c[h] - 1) * sz
                alld = 1; nt = 0; delete tl; delete tseen
                for (j = 1; j <= m; j++) {
                    if (!isdep(a[j])) alld = 0
                    t = toplevel(a[j]); if (!(t in tseen)) { tseen[t] = 1; tl[++nt] = t }
                    print h "\t" length(a[j]) "\t" a[j] > (out "members_raw")
                }
                e = ext_of(a[1])
                print w "\t" sz "\t" c[h] "\t" h "\t" e "\t" alld "\t" a[1] > (out "groups_raw")
                groups++; extra += c[h] - 1; wasted += w; if (alld) { depw += w; depg++ }
                eg[e]++; ef[e] += c[h] - 1; ew[e] += w
                if (nt >= 2 && nt <= 12) for (i = 1; i <= nt; i++) for (j = i + 1; j <= nt; j++) {
                    x = tl[i]; y = tl[j]; if (x > y) { z = x; x = y; y = z }
                    pk = x "\t" y; pc[pk]++; pb[pk] += sz
                }
            }
            for (e in eg) print e "\t" eg[e] "\t" ef[e] "\t" ew[e] > (out "ext")
            for (pk in pc) print pk "\t" pc[pk] "\t" pb[pk] > (out "pairs")
            printf "%d\t%d\t%d\t%d\t%d\n", groups, extra, wasted, depw, depg > (out "summary")
        }' "$tmpdir/dup_cand" "$tmpdir/dup_hashes"

    touch "$tmpdir/dup_groups_raw" "$tmpdir/dup_members_raw" "$tmpdir/dup_ext" "$tmpdir/dup_pairs" "$tmpdir/dup_summary"
    IFS=$'\t' read -r dup_groups dup_extra dup_wasted dup_depw dup_depg < "$tmpdir/dup_summary" || true
    LC_ALL=C sort -t$'\t' -k1,1nr "$tmpdir/dup_groups_raw" | awk -F'\t' '{ print NR "\t" $0 }' > "$tmpdir/dup_ranked"
    LC_ALL=C sort -t$'\t' -k1,1 -k2,2n -k3,3 "$tmpdir/dup_members_raw" | cut -f1,3 > "$tmpdir/dup_members"
    LC_ALL=C sort -t$'\t' -k4,4nr "$tmpdir/dup_ext" > "$tmpdir/dup_ext_sorted"
    LC_ALL=C sort -t$'\t' -k4,4nr "$tmpdir/dup_pairs" > "$tmpdir/dup_pairs_sorted"
}

# ── Duplicated dependencies (npm, pip, composer)

dup_deps() {
    local inst="$tmpdir/dep_inst"
    : > "$inst"

    set_status 'Dependencies: scanning npm packages…'
    { find "$abs_dir" -type f -name package.json -path '*/node_modules/*' -print0 2>/dev/null || true; } |
        awk -v RS='\0' '!index($0, "\n") && $0 ~ /\/node_modules\/(@[^\/]+\/[^\/]+|[^@\/][^\/]*)\/package\.json$/ { print }' |
        tr '\n' '\0' |
        { xargs -0 -r -n 64 grep -m1 -H -o -E '"version"[[:space:]]*:[[:space:]]*"[^"]+"' -- 2>/dev/null || true; } |
        awk '{
            i = index($0, ":\"version\""); if (!i) next
            f = substr($0, 1, i - 1); r = substr($0, i); match(r, /"[^"]+"$/); v = substr(r, RSTART + 1, RLENGTH - 2)
            dir = f; sub(/\/package\.json$/, "", dir)
            name = dir; sub(/.*\/node_modules\//, "", name)
            proj = f; j = index(proj, "/node_modules/"); proj = substr(proj, 1, j - 1)
            printf "npm\t%s\t%s\t%s\t%s\n", name, v, proj, dir }' >> "$inst"

    set_status 'Dependencies: scanning Python packages…'
    { find "$abs_dir" -type d -name '*.dist-info' -prune -print0 2>/dev/null || true; } |
        awk -v RS='\0' '!index($0, "\n") {
            d = $0; b = d; sub(/.*\//, "", b); sub(/\.dist-info$/, "", b)
            i = match(b, /-[^-]*$/); if (!i) next
            name = tolower(substr(b, 1, i - 1)); gsub(/_/, "-", name); v = substr(b, i + 1)
            proj = d; sub(/\/[^\/]*$/, "", proj); if (match(proj, /\/(lib|Lib|lib64)\//)) proj = substr(proj, 1, RSTART - 1)
            printf "pip\t%s\t%s\t%s\t%s\n", name, v, proj, d }' >> "$inst"

    set_status 'Dependencies: scanning Composer packages…'
    { find "$abs_dir" -type f -path '*/vendor/composer/installed.json' -print0 2>/dev/null || true; } |
        { xargs -0 -r awk '
            FNR == 1 { ind = 12; if ($0 ~ /^\[/) ind = 8; pre = sprintf("%" ind "s", ""); name = ""
                       vend = FILENAME; sub(/\/composer\/installed\.json$/, "", vend); proj = vend; sub(/\/vendor$/, "", proj) }
            index($0, pre "\"name\": \"") == 1 { name = $0; sub(/^ *"name": "/, "", name); sub(/".*$/, "", name) }
            index($0, pre "\"version\": \"") == 1 && name != "" { v = $0; sub(/^ *"version": "/, "", v); sub(/".*$/, "", v)
                printf "composer\t%s\t%s\t%s\t%s/%s\n", name, v, proj, vend, name; name = "" }' 2>/dev/null || true; } >> "$inst"

    dep_inst=$(wc -l < "$inst" | tr -d ' ')
    dep_uniq=0; dep_dups=0; dep_extra=0; dep_wasted_kb=0
    if ((dep_inst == 0)); then return 0; fi

    set_status 'Dependencies: grouping packages…'
    awk -F'\t' -v base="$abs_dir" -v out="$tmpdir/dep_" '
        function rel(p) { if (p == base) return "."; if (index(p, base "/") == 1) return substr(p, length(base) + 2); return p }
        { total++
          k = $1 "\t" $2 "\t" $3
          if (!((k SUBSEP $5) in seen)) { seen[k SUBSEP $5] = 1; n[k]++; if (first[k] == "") first[k] = $5 }
          pr = rel($4)
          if (!((k SUBSEP pr) in ps)) { ps[k SUBSEP pr] = 1; np[k]++; pl[k] = pl[k] (pl[k] == "" ? "" : SUBSEP) pr }
          en = $1 "\t" $2
          if (!((en SUBSEP $3) in vs)) { vs[en SUBSEP $3] = 1; nv[en]++; if (nv[en] <= 4) vl[en] = vl[en] (vl[en] == "" ? "" : ", ") $3 }
          ni[en]++ }
        END {
            for (k in n) { uniq++; if (n[k] >= 2) print k "\t" n[k] "\t" np[k] "\t" first[k] "\t" pl[k] > (out "groups") }
            for (e in nv) if (nv[e] >= 2) print e "\t" nv[e] "\t" ni[e] "\t" vl[e] > (out "spread")
            printf "%d\t%d\n", total, uniq > (out "counts")
        }' "$inst"
    touch "$tmpdir/dep_groups" "$tmpdir/dep_spread"
    IFS=$'\t' read -r dep_inst dep_uniq < "$tmpdir/dep_counts" || true
    LC_ALL=C sort -t$'\t' -k4,4nr "$tmpdir/dep_spread" > "$tmpdir/dep_spread_sorted"
    if [[ ! -s "$tmpdir/dep_groups" ]]; then return 0; fi

    set_status 'Dependencies: measuring package sizes…'
    : > "$tmpdir/dep_sizes"
    awk -F'\t' '$1 != "pip" { print $6 }' "$tmpdir/dep_groups" | tr '\n' '\0' |
        { xargs -0 -r du -sk --exclude=node_modules -- 2>/dev/null || true; } >> "$tmpdir/dep_sizes"
    awk -F'\t' '$1 == "pip" { print $6 "/RECORD" }' "$tmpdir/dep_groups" | tr '\n' '\0' |
        { xargs -0 -r awk -F, '{ s[FILENAME] += $NF } END { for (f in s) printf "%d\t%s\n", s[f] / 1024, substr(f, 1, length(f) - 7) }' 2>/dev/null || true; } >> "$tmpdir/dep_sizes"

    set_status 'Dependencies: computing reclaimable space…'
    awk -F'\t' -v out="$tmpdir/dep_" '
        FILENAME == ARGV[1] { kb[substr($0, index($0, "\t") + 1)] = $1 + 0; next }
        { n = $4; s = ($6 in kb) ? kb[$6] : 0; w = (n - 1) * s
          print w "\t" $1 "\t" $2 "\t" $3 "\t" n "\t" $5 "\t" s > (out "table")
          dups++; extra += n - 1; wasted += w
          m = split($7, pr, SUBSEP)
          if (m >= 2 && m <= 12) for (i = 1; i <= m; i++) for (j = i + 1; j <= m; j++) {
              a = pr[i]; b = pr[j]; if (a > b) { t = a; a = b; b = t }
              pk = a "\t" b; pc[pk]++; pb[pk] += s } }
        END { for (pk in pc) print pk "\t" pc[pk] "\t" pb[pk] > (out "pairs")
              printf "%d\t%d\t%d\n", dups, extra, wasted > (out "dupstats") }' "$tmpdir/dep_sizes" "$tmpdir/dep_groups"
    touch "$tmpdir/dep_table" "$tmpdir/dep_pairs" "$tmpdir/dep_dupstats"
    IFS=$'\t' read -r dep_dups dep_extra dep_wasted_kb < "$tmpdir/dep_dupstats" || true
    LC_ALL=C sort -t$'\t' -k1,1nr "$tmpdir/dep_table" > "$tmpdir/dep_table_sorted"
    LC_ALL=C sort -t$'\t' -k4,4nr "$tmpdir/dep_pairs" > "$tmpdir/dep_pairs_sorted"
}

# ── Display

dup_groups_table() {  # dup_groups_table RANKED_LINES_FILE COLS
    local rank wasted size count hash ext dep first
    while IFS=$'\t' read -r rank wasted size count hash ext dep first; do
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$rank" "$(fmt_num "$count")" "$(hsize "$size")" "$wasted" "$(hsize "$wasted")" "$first"
    done < "$1" | table 'r,r,r,b10,r,p' $'#\tCopies\tEach\tRelative\tReclaimable\tExample path' "$2"
}

dup_render() {
    local cols=$1 vw=0 v
    local v_scan v_cand v_groups v_extra v_wasted v_dep
    printf '\n%s fcount %s· Duplicate analysis%s\n' "$BOLD$CYAN" "$RESET$DIM" "$RESET"
    printf '%s%s%s\n' "$DIM" "$(trunc_left "$abs_dir" $((cols - 2)))" "$RESET"
    hline $((cols > 72 ? 72 : cols))

    if [[ "$dup_what" != deps ]]; then
        v_scan=$(fmt_num "${dup_scanned:-0}"); v_cand=$(fmt_num "${dup_cand:-0}")
        v_groups=$(fmt_num "${dup_groups:-0}"); v_extra=$(fmt_num "${dup_extra:-0}")
        v_wasted=$(hsize "${dup_wasted:-0}"); v_dep=$(hsize "${dup_depw:-0}")
        for v in "$v_scan" "$v_cand" "$v_groups" "$v_extra" "$v_wasted" "$v_dep"; do
            if ((${#v} > vw)); then vw=${#v}; fi
        done
        printf '\n%sIdentical files%s\n' "$BOLD$CYAN" "$RESET"
        kvd() { printf '  %s%-26s%s %s%*s%s%s%s%s\n' "$DIM" "$1" "$RESET" "$BOLD" "$vw" "$2" "$RESET" "$DIM" "${3:+  $3}" "$RESET"; }
        kvd 'Files examined'        "$v_scan" "(min size $(hsize "$dup_min")${dup_ext:+, only .${dup_ext//,/, .}}$([[ "$dup_skip" == yes ]] && printf ', dependency folders skipped'))"
        kvd 'Same-size candidates'  "$v_cand" 'files sharing a size with another file'
        kvd 'Duplicate groups'      "$v_groups" 'sets of byte-identical files'
        kvd 'Redundant copies'      "$v_extra" 'files beyond the first of each group'
        kvd 'Reclaimable space'     "$v_wasted" 'if only one copy of each group is kept'
        kvd '  inside dependencies' "$v_dep" "($(fmt_num "${dup_depg:-0}") groups entirely in node_modules/vendor/venv…)"
        if ((${dup_hl:-0} > 0)); then kvd 'Hard links ignored' "$(fmt_num "$dup_hl")" 'same inode, no space is wasted'; fi

        if ((${dup_groups:-0} == 0)); then
            printf '\n  %sNo duplicate files found with these settings.%s\n' "$GREEN" "$RESET"
        else
            printf '\n%sReclaimable space by extension%s\n' "$BOLD$CYAN" "$RESET"
            head -n "$top" "$tmpdir/dup_ext_sorted" | while IFS=$'\t' read -r e g f w; do
                printf '%s\t%s\t%s\t%s\t%s\n' "$e" "$(fmt_num "$g")" "$(fmt_num "$f")" "$w" "$(hsize "$w")"
            done | table 'l,r,r,b16,r' $'Type\tGroups\tCopies\tRelative\tReclaimable' "$cols"

            printf '\n%sLargest duplicate groups%s  %s(type a # at the prompt to list every copy)%s\n' "$BOLD$CYAN" "$RESET" "$DIM" "$RESET"
            head -n "$top" "$tmpdir/dup_ranked" > "$tmpdir/dup_view"
            dup_groups_table "$tmpdir/dup_view" "$cols"

            if [[ -s "$tmpdir/dup_pairs_sorted" ]]; then
                printf '\n%sTop-level folders sharing the most identical files%s\n' "$BOLD$CYAN" "$RESET"
                head -n "$top" "$tmpdir/dup_pairs_sorted" | while IFS=$'\t' read -r a b g bytes; do
                    printf '%s\t%s\t%s\t%s ↔ %s\n' "$(fmt_num "$g")" "$bytes" "$(hsize "$bytes")" "$a" "$b"
                done | table 'r,b10,r,t' $'Shared\tRelative\tSize\tFolders' "$cols"
            fi
        fi
    fi

    if [[ "$dup_what" != files ]]; then
        printf '\n%sDependencies%s\n' "$BOLD$CYAN" "$RESET"
        if ((${dep_inst:-0} == 0)); then
            printf '  %sNo npm / pip / Composer packages found.%s\n' "$DIM" "$RESET"
        else
            vw=0
            for v in "$(fmt_num "$dep_inst")" "$(fmt_num "$dep_uniq")" "$(fmt_num "$dep_dups")" "$(fmt_num "$dep_extra")" "$(hsize $((dep_wasted_kb * 1024)))"; do
                if ((${#v} > vw)); then vw=${#v}; fi
            done
            kvd() { printf '  %s%-26s%s %s%*s%s%s%s%s\n' "$DIM" "$1" "$RESET" "$BOLD" "$vw" "$2" "$RESET" "$DIM" "${3:+  $3}" "$RESET"; }
            kvd 'Package installs found'  "$(fmt_num "$dep_inst")" 'npm + Python + Composer'
            kvd 'Distinct package@version' "$(fmt_num "$dep_uniq")"
            kvd 'Installed more than once' "$(fmt_num "$dep_dups")" 'same package and version'
            kvd 'Redundant installs'      "$(fmt_num "$dep_extra")"
            kvd 'Reclaimable space (est.)' "$(hsize $((dep_wasted_kb * 1024)))" 'size of one copy × extra copies'

            if [[ -s "$tmpdir/dep_table_sorted" ]]; then
                printf '\n%sMost duplicated packages%s\n' "$BOLD$CYAN" "$RESET"
                head -n "$top" "$tmpdir/dep_table_sorted" | while IFS=$'\t' read -r w eco name ver n np s; do
                    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s@%s\n' "$eco" "$(fmt_num "$n")" "$(fmt_num "$np")" "$(hsize $((s * 1024)))" "$((w * 1024))" "$(hsize $((w * 1024)))" "" "$name" "$ver" | cut -f1-6,8
                done | table 'l,r,r,r,b10,r,t' $'Type\tCopies\tProjects\tEach\tRelative\tReclaimable\tPackage' "$cols"
            fi
            if [[ -s "$tmpdir/dep_pairs_sorted" ]]; then
                printf '\n%sProjects sharing the most identical packages%s\n' "$BOLD$CYAN" "$RESET"
                head -n "$top" "$tmpdir/dep_pairs_sorted" | while IFS=$'\t' read -r a b c kb; do
                    printf '%s\t%s\t%s\t%s ↔ %s\n' "$(fmt_num "$c")" "$((kb * 1024))" "$(hsize $((kb * 1024)))" "$a" "$b"
                done | table 'r,b10,r,t' $'Shared\tRelative\tSize\tProjects' "$cols"
            fi
            if [[ -s "$tmpdir/dep_spread_sorted" ]]; then
                printf '\n%sSame package, several versions%s\n' "$BOLD$CYAN" "$RESET"
                head -n "$top" "$tmpdir/dep_spread_sorted" | while IFS=$'\t' read -r eco name nv ni vl; do
                    printf '%s\t%s\t%s\t%s (%s)\n' "$eco" "$(fmt_num "$nv")" "$(fmt_num "$ni")" "$name" "$vl"
                done | table 'l,r,r,t' $'Type\tVersions\tInstalls\tPackage (versions)' "$cols"
            fi
        fi
    fi
}

# ── Drill-down

dup_show_group() {
    local n=$1 line rank wasted size count hash ext dep first i=0 shown=0
    line=$(awk -F'\t' -v n="$n" '$1 == n { print; exit }' "$tmpdir/dup_ranked" 2>/dev/null || true)
    if [[ -z "$line" ]]; then printf '  %sNo group #%s.%s\n' "$YELLOW" "$n" "$RESET"; return 0; fi
    IFS=$'\t' read -r rank wasted size count hash ext dep first <<< "$line"
    printf '\n%sGroup #%s%s  %s%s copies × %s · reclaimable %s%s\n' "$BOLD$CYAN" "$rank" "$RESET" "$DIM" "$(fmt_num "$count")" "$(hsize "$size")" "$(hsize "$wasted")" "$RESET"
    awk -F'\t' -v h="$hash" '$1 == h { print substr($0, index($0, "\t") + 1) }' "$tmpdir/dup_members" |
        awk -v lim=40 -v tot="$count" 'NR <= lim { printf "%s\t%s\n", (NR == 1 ? "keep?" : "dup"), $0 } END { if (tot > lim) printf "…\t(+%d more copies)\n", tot - lim }' |
        table 'l,p' $'Suggest\tPath' "$(term_cols)"
    printf '  %sSuggested keep = shortest path. Nothing is deleted by fcount.%s\n' "$DIM" "$RESET"
}

dup_show_ext() {
    local e=${1#.} line
    e=".${e,,}"
    line=$(awk -F'\t' -v e="$e" '$1 == e { print; exit }' "$tmpdir/dup_ext_sorted" 2>/dev/null || true)
    if [[ -z "$line" ]]; then printf '  %sNo duplicates with extension %s.%s\n' "$YELLOW" "$e" "$RESET"; return 0; fi
    local x g f w
    IFS=$'\t' read -r x g f w <<< "$line"
    printf '\n%s%s%s  %s%s groups · %s redundant copies · reclaimable %s%s\n' "$BOLD$CYAN" "$e" "$RESET" "$DIM" "$(fmt_num "$g")" "$(fmt_num "$f")" "$(hsize "$w")" "$RESET"
    awk -F'\t' -v e="$e" '$6 == e' "$tmpdir/dup_ranked" | head -n "$top" > "$tmpdir/dup_view"
    dup_groups_table "$tmpdir/dup_view" "$(term_cols)"
}

# ── Reports

dup_json_rows() {  # dup_json_rows FILE "key:type,..."  (type s = string, n = number)
    [[ -s "$1" ]] || return 0
    awk -F'\t' -v spec="$2" '
        function js(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, "\\t", s); return s }
        BEGIN { nk = split(spec, kv, ",") }
        { printf "%s\n    {", (NR > 1 ? "," : "")
          for (i = 1; i <= nk; i++) { split(kv[i], t, ":"); printf "%s\"%s\": ", (i > 1 ? ", " : ""), t[1]
              if (t[2] == "n") printf "%d", $i + 0; else printf "\"%s\"", js($i) }
          printf "}" }' "$1"
}

write_dup_md() {
    local out=$1
    {
        printf '# fcount duplicate report\n\n'
        printf -- '- **Directory:** `%s`\n- **Generated:** %s\n- **Mode:** %s\n' "$abs_dir" "$(date '+%Y-%m-%d %H:%M:%S')" "$dup_what"
        if [[ "$dup_what" != deps ]]; then
            printf -- '- **File filters:** min size %s, extensions: %s, dependency folders skipped: %s\n' "$(hsize "$dup_min")" "${dup_ext:-all}" "$dup_skip"
            printf '\n## Identical files\n\n| Metric | Value |\n|---|---:|\n'
            printf '| Files examined | %s |\n| Duplicate groups | %s |\n| Redundant copies | %s |\n| Reclaimable space | %s |\n| of which inside dependency folders | %s |\n| Hard links ignored | %s |\n' \
                "$(fmt_num "${dup_scanned:-0}")" "$(fmt_num "${dup_groups:-0}")" "$(fmt_num "${dup_extra:-0}")" "$(hsize "${dup_wasted:-0}")" "$(hsize "${dup_depw:-0}")" "$(fmt_num "${dup_hl:-0}")"
            if [[ -s "$tmpdir/dup_ext_sorted" ]]; then
                printf '\n### Reclaimable space by extension\n\n| Type | Groups | Copies | Reclaimable |\n|---|---:|---:|---:|\n'
                head -n 50 "$tmpdir/dup_ext_sorted" | while IFS=$'\t' read -r e g f w; do
                    printf '| `%s` | %s | %s | %s |\n' "$e" "$(fmt_num "$g")" "$(fmt_num "$f")" "$(hsize "$w")"
                done
            fi
            if [[ -s "$tmpdir/dup_pairs_sorted" ]]; then
                printf '\n### Top-level folders sharing identical files\n\n| Folders | Shared groups | Shared size |\n|---|---:|---:|\n'
                head -n 50 "$tmpdir/dup_pairs_sorted" | while IFS=$'\t' read -r a b g bytes; do
                    printf '| %s ↔ %s | %s | %s |\n' "$(md_cell "$a")" "$(md_cell "$b")" "$(fmt_num "$g")" "$(hsize "$bytes")"
                done
            fi
            if [[ -s "$tmpdir/dup_ranked" ]]; then
                printf '\n### Largest duplicate groups (top 100, up to 25 copies listed)\n\n'
                awk -F'\t' -v lim=100 -v maxc=25 '
                    function hs(b,   i, u) { split("B KB MB GB TB", u, " "); i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ } return (i == 1) ? sprintf("%d %s", b, u[i]) : sprintf("%.1f %s", b, u[i]) }
                    FILENAME == ARGV[1] { if ($1 <= lim) { rank[$5] = $1; info[$1] = $4 "\t" $3 "\t" $2 }; next }
                    ($1 in rank) { r = rank[$1]; cnt[r]++; if (cnt[r] <= maxc) lst[r] = lst[r] "  - `" substr($0, index($0, "\t") + 1) "`\n" }
                    END { for (r = 1; r <= lim; r++) if (r in info) { split(info[r], f, "\t")
                            printf "- **#%d** — %d copies × %s, reclaimable %s\n%s", r, f[1], hs(f[2]), hs(f[3]), lst[r]
                            if (cnt[r] > maxc) printf "  - … and %d more\n", cnt[r] - maxc } }' "$tmpdir/dup_ranked" "$tmpdir/dup_members"
            fi
        fi
        if [[ "$dup_what" != files && "${dep_inst:-0}" -gt 0 ]]; then
            printf '\n## Dependencies\n\n| Metric | Value |\n|---|---:|\n'
            printf '| Package installs found | %s |\n| Distinct package@version | %s |\n| Installed more than once | %s |\n| Redundant installs | %s |\n| Reclaimable space (est.) | %s |\n' \
                "$(fmt_num "$dep_inst")" "$(fmt_num "$dep_uniq")" "$(fmt_num "$dep_dups")" "$(fmt_num "$dep_extra")" "$(hsize $((dep_wasted_kb * 1024)))"
            if [[ -s "$tmpdir/dep_table_sorted" ]]; then
                printf '\n### Duplicated packages (top 100)\n\n| Type | Package | Copies | Projects | Each | Reclaimable |\n|---|---|---:|---:|---:|---:|\n'
                head -n 100 "$tmpdir/dep_table_sorted" | while IFS=$'\t' read -r w eco name ver n np s; do
                    printf '| %s | `%s@%s` | %s | %s | %s | %s |\n' "$eco" "$(md_cell "$name")" "$ver" "$n" "$np" "$(hsize $((s * 1024)))" "$(hsize $((w * 1024)))"
                done
            fi
            if [[ -s "$tmpdir/dep_pairs_sorted" ]]; then
                printf '\n### Projects sharing identical packages (top 50)\n\n| Projects | Shared packages | Shared size |\n|---|---:|---:|\n'
                head -n 50 "$tmpdir/dep_pairs_sorted" | while IFS=$'\t' read -r a b c kb; do
                    printf '| %s ↔ %s | %s | %s |\n' "$(md_cell "$a")" "$(md_cell "$b")" "$c" "$(hsize $((kb * 1024)))"
                done
            fi
            if [[ -s "$tmpdir/dep_spread_sorted" ]]; then
                printf '\n### Same package, several versions (top 100)\n\n| Type | Package | Versions | Installs | Versions seen |\n|---|---|---:|---:|---|\n'
                head -n 100 "$tmpdir/dep_spread_sorted" | while IFS=$'\t' read -r eco name nv ni vl; do
                    printf '| %s | `%s` | %s | %s | %s |\n' "$eco" "$(md_cell "$name")" "$nv" "$ni" "$(md_cell "$vl")"
                done
            fi
        fi
    } > "$out"
}

write_dup_json() {
    local out=$1
    {
        printf '{\n  "directory": "%s",\n  "generated": "%s",\n  "mode": "%s",\n' "$(json_str "$abs_dir")" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$dup_what"
        printf '  "filters": {"min_size_bytes": %d, "extensions": "%s", "dependency_folders_skipped": "%s"},\n' "$dup_min" "$dup_ext" "$dup_skip"
        printf '  "files_summary": {"examined": %d, "groups": %d, "redundant_copies": %d, "reclaimable_bytes": %d, "reclaimable_in_dependencies_bytes": %d, "hard_links_ignored": %d},\n' \
            "${dup_scanned:-0}" "${dup_groups:-0}" "${dup_extra:-0}" "${dup_wasted:-0}" "${dup_depw:-0}" "${dup_hl:-0}"
        printf '  "extensions": ['; dup_json_rows "$tmpdir/dup_ext_sorted" 'extension:s,groups:n,redundant_copies:n,reclaimable_bytes:n'; printf '\n  ],\n'
        printf '  "folder_pairs": ['; dup_json_rows "$tmpdir/dup_pairs_sorted" 'folder_a:s,folder_b:s,shared_groups:n,shared_bytes:n'; printf '\n  ],\n'
        printf '  "groups": ['
        if [[ -s "$tmpdir/dup_ranked" ]]; then
            awk -F'\t' '
                function js(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, "\\t", s); return s }
                FILENAME == ARGV[1] { rank[$5] = $1; hs[$1] = $5; w[$1] = $2; sz[$1] = $3; cn[$1] = $4; ex[$1] = $6; n++; next }
                { l[$1] = l[$1] (l[$1] == "" ? "" : ", ") "\"" js(substr($0, index($0, "\t") + 1)) "\"" }
                END { for (r = 1; r <= n; r++) { h = hs[r]
                        printf "%s\n    {\"rank\": %d, \"hash\": \"%s\", \"size_bytes\": %d, \"copies\": %d, \"reclaimable_bytes\": %d, \"extension\": \"%s\", \"paths\": [%s]}", (r > 1 ? "," : ""), r, h, sz[r], cn[r], w[r], js(ex[r]), l[h] } }' "$tmpdir/dup_ranked" "$tmpdir/dup_members"
        fi
        printf '\n  ],\n'
        printf '  "dependencies_summary": {"installs": %d, "distinct": %d, "duplicated": %d, "redundant_installs": %d, "reclaimable_kb_estimate": %d},\n' \
            "${dep_inst:-0}" "${dep_uniq:-0}" "${dep_dups:-0}" "${dep_extra:-0}" "${dep_wasted_kb:-0}"
        printf '  "duplicated_packages": ['; dup_json_rows "$tmpdir/dep_table_sorted" 'reclaimable_kb:n,ecosystem:s,name:s,version:s,copies:n,projects:n,size_kb:n'; printf '\n  ],\n'
        printf '  "project_pairs": ['; dup_json_rows "$tmpdir/dep_pairs_sorted" 'project_a:s,project_b:s,shared_packages:n,shared_kb:n'; printf '\n  ],\n'
        printf '  "multi_version_packages": ['; dup_json_rows "$tmpdir/dep_spread_sorted" 'ecosystem:s,name:s,versions:n,installs:n,versions_seen:s'; printf '\n  ]\n}\n'
    } > "$out"
}

write_dup_txt() {
    local out=$1
    (
        RESET=''; BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; MAGENTA=''
        top=50
        dup_render 110
        printf '\nGenerated: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    ) > "$out"
}

write_dup_tsv() {
    local out=$1
    {
        printf 'hash\tsize_bytes\tpath\n'
        if [[ -s "$tmpdir/dup_ranked" ]]; then
            awk -F'\t' 'FILENAME == ARGV[1] { size[$5] = $3; next } { print $1 "\t" size[$1] "\t" substr($0, index($0, "\t") + 1) }' "$tmpdir/dup_ranked" "$tmpdir/dup_members"
        fi
    } > "$out"
}

write_dup_plan() {  # every command is commented out on purpose
    local out=$1
    {
        printf '#!/usr/bin/env bash\n# fcount duplicate review script for: %s\n# Generated: %s\n#\n' "$abs_dir" "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '# NOTHING IS ACTIVE. Every command is commented out.\n# Review each group, then uncomment only what you really want to run.\n# "keep" is the shortest path of the group; change it if you prefer another copy.\n\nset -euo pipefail\n'
        if [[ -s "$tmpdir/dup_ranked" ]]; then
            awk -F'\t' '
                function hs(b,   i, u) { split("B KB MB GB TB", u, " "); i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ } return (i == 1) ? sprintf("%d %s", b, u[i]) : sprintf("%.1f %s", b, u[i]) }
                function q(s) { gsub(/\047/, "\047\\\047\047", s); return "\047" s "\047" }
                FILENAME == ARGV[1] { hs_[$1] = $5; rank[$5] = $1; w[$5] = $2; sz[$5] = $3; cn[$5] = $4; n++; next }
                { h = $1; p = substr($0, index($0, "\t") + 1)
                  if (!(h in keep)) keep[h] = p; else lst[h] = lst[h] sprintf("# rm -- %s\n", q(p)) }
                END { for (r = 1; r <= n; r++) { h = hs_[r]
                        printf "\n# Group #%d: %d copies x %s, reclaimable %s\n# keep: %s\n%s", r, cn[h], hs(sz[h]), hs(w[h]), keep[h], lst[h] } }' "$tmpdir/dup_ranked" "$tmpdir/dup_members"
        fi
    } > "$out"
    chmod 644 "$out" 2>/dev/null || true
}

dup_write_report() {  # dup_write_report PATH
    local path=$1 fmt=md
    case "${path##*.}" in json) fmt=json ;; txt) fmt=txt ;; tsv) fmt=tsv ;; esac
    path=$(unique_path "$path")
    case "$fmt" in md) write_dup_md "$path" ;; json) write_dup_json "$path" ;; txt) write_dup_txt "$path" ;; tsv) write_dup_tsv "$path" ;; esac
    printf '%sDuplicate report saved:%s %s\n' "$GREEN" "$RESET" "$path"
    dup_saved=1
}

dup_write_plan_file() {
    local path
    path=$(unique_path "$1")
    write_dup_plan "$path"
    printf '%sReview script saved (all commented out):%s %s\n' "$GREEN" "$RESET" "$path"
    dup_saved=1
}

dup_default_name() {
    local base
    base=$(basename "$abs_dir"); [[ "$base" != / ]] || base=root
    printf 'fcount-dups-%s-%s' "${base//[^A-Za-z0-9._-]/_}" "$(date '+%Y%m%d-%H%M%S')"
}

dup_report_prompt() {
    local ans choice rext dflt fname
    ans=$(prompt 'Save a duplicate report? [y/N] ' n)
    case "$ans" in y|Y|yes|YES) ;; *) return 0 ;; esac
    choice=$(prompt 'Format: [1] Markdown  [2] JSON  [3] Plain text  [4] TSV (every duplicate file) (default 1): ' 1)
    case "$choice" in 2) rext=json ;; 3) rext=txt ;; 4) rext=tsv ;; *) rext=md ;; esac
    dflt="$(dup_default_name).${rext}"
    fname=$(prompt "File name [$dflt]: " "$dflt")
    dup_write_report "$fname"
    if [[ "$dup_what" != deps && -s "$tmpdir/dup_ranked" ]]; then
        ans=$(prompt 'Also write a review script? (every command stays commented out) [y/N] ' n)
        case "$ans" in y|Y|yes|YES) dup_write_plan_file "$(dup_default_name)-review.sh" ;; esac
    fi
}

# ── Main

dup_main() {
    local interactive=0 cmd t0
    if [[ -t 0 && -t 1 ]]; then interactive=1; fi
    command -v sha256sum >/dev/null 2>&1 || { printf 'sha256sum is required for duplicate detection.\n' >&2; return 1; }
    dup_settings "$interactive"
    dup_scanned=0; dup_hl=0; dup_cand=0; dup_groups=0; dup_extra=0; dup_wasted=0; dup_depw=0; dup_depg=0
    dep_inst=0; dep_uniq=0; dep_dups=0; dep_extra=0; dep_wasted_kb=0; dup_saved=0
    t0=$SECONDS
    printf '\n'
    start_spinner 'Starting duplicate analysis…'
    if [[ "$dup_what" != deps ]]; then dup_files; fi
    if [[ "$dup_what" != files ]]; then dup_deps; fi
    stop_spinner

    dup_render "$(term_cols)"
    printf '\n%sDuplicate analysis done in %ds%s\n\n' "$DIM" $((SECONDS - t0)) "$RESET"

    if [[ -n "$dup_report_file" ]]; then dup_write_report "$dup_report_file"; fi
    if [[ -n "$dup_plan_file" ]]; then dup_write_plan_file "$dup_plan_file"; fi

    if ((interactive)) && [[ "$dup_what" != deps ]] && ((${dup_groups:-0} > 0)); then
        while :; do
            printf '%sExplore:%s group number (e.g. 3), extension (e.g. svg), r = save report, Enter = finish > ' "$BOLD" "$RESET"
            IFS= read -r cmd || break
            cmd=${cmd//[[:space:]]/}
            if [[ -z "$cmd" ]]; then break
            elif [[ "$cmd" =~ ^[0-9]+$ ]]; then dup_show_group "$cmd"
            elif [[ "$cmd" == r || "$cmd" == R ]]; then dup_report_prompt
            elif [[ "$cmd" =~ ^\.?[A-Za-z0-9_+]+$ ]]; then dup_show_ext "$cmd"
            else printf '  %sUnrecognised input.%s\n' "$YELLOW" "$RESET"
            fi
            printf '\n'
        done
    fi
    if ((interactive)) && ((dup_saved == 0)) && [[ -z "$dup_report_file$dup_plan_file" ]]; then
        dup_report_prompt
    fi
    printf '\n'
}

if [[ "$dup_run" == ask && -t 0 && -t 1 ]]; then
    answer=$(prompt 'Look for duplicates (identical files, shared dependencies)? [y/N] ' n)
    case "$answer" in y|Y|yes|YES) dup_run=yes ;; *) dup_run=no ;; esac
fi
if [[ "$dup_run" == yes ]]; then dup_main; fi
