#!/usr/bin/env bash
# dirpack: GNU/Linux directory -> standalone Bash self-extracting archive.
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: dirpack.sh [OPTIONS] SOURCE -o OUTPUT

  -o, --output FILE          Output self-extracting Bash script (required)
  --path-mode relative       Restore ./SOURCE_BASENAME (default)
  --path-mode absolute       Restore original canonical absolute path
  --relative, --absolute    Shortcuts for --path-mode
  --preserve-permissions     Preserve Unix mode bits (default)
  --no-permissions           Normalize regular files to 0644, dirs to 0755
  --ignore PATTERN           Gitignore-style pattern; repeatable
  --ignore-from FILE         Read gitignore-style patterns; repeatable
  --gitignore                Also read source's root and nested .gitignore files
  -h, --help                 Show this help
  --                         End options; allows source starting with '-'

Output must not exist or be inside SOURCE. Restore refuses existing targets.
Git is required only when using ignore options. Requires GNU Linux utilities.
HELP
}
die() { printf 'dirpack: %s\n' "$*" >&2; exit 1; }
need_arg() { [[ $# -ge 2 && -n $2 ]] || die "$1 requires a value"; }

src= out= mode=relative preserve=1 use_gitignore=0
rules=()
while (( $# )); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        -o|--output) need_arg "$@"; out=$2; shift 2 ;;
        --path-mode) need_arg "$@"; mode=$2; shift 2 ;;
        --relative) mode=relative; shift ;;
        --absolute) mode=absolute; shift ;;
        --preserve-permissions) preserve=1; shift ;;
        --no-permissions) preserve=0; shift ;;
        --ignore) need_arg "$@"; rules+=(pattern "$2"); shift 2 ;;
        --ignore-from) need_arg "$@"; rules+=(file "$2"); shift 2 ;;
        --gitignore) use_gitignore=1; shift ;;
        --) shift; while (( $# )); do
                [[ -z $src ]] || die 'Only one SOURCE is supported'
                src=$1; shift
            done ;;
        -*) die "Unknown option: $1" ;;
        *) [[ -z $src ]] || die 'Only one SOURCE is supported'; src=$1; shift ;;
    esac
done
[[ -n $src && -n $out ]] || { usage >&2; exit 2; }
[[ $mode == relative || $mode == absolute ]] || die 'Invalid --path-mode'
for cmd in realpath find tar base64 sha256sum mktemp ln chmod; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd"
done
[[ -d $src ]] || die "Not a directory: $src"
[[ ! -e $out && ! -L $out ]] || die "Output already exists: $out"
IFS= read -r -d '' src_abs < <(realpath -ez -- "$src") || die 'Cannot resolve source'
IFS= read -r -d '' out_abs < <(realpath -mz -- "$out") || die 'Cannot resolve output'
[[ $src_abs != / ]] || die 'Packing filesystem root is not supported'
[[ $out_abs != "$src_abs" && $out_abs != "$src_abs/"* ]] || die 'Output must be outside source'
out_parent=${out_abs%/*}; out_parent=${out_parent:-/}
[[ -d $out_parent ]] || die "Output parent does not exist: $out_parent"
[[ ! -e $out_abs && ! -L $out_abs ]] || die "Output already exists: $out_abs"

# Keep temporary files outside the source (even when TMPDIR points inside it).
# /tmp can itself be a source directory: use /var/tmp in that case.
tmpbase=/tmp
if [[ $tmpbase == "$src_abs" || $tmpbase == "$src_abs/"* ]]; then tmpbase=/var/tmp; fi
IFS= read -r -d '' tmpbase < <(realpath -ez -- "$tmpbase") || die 'Cannot resolve temporary directory'
[[ $tmpbase != "$src_abs" && $tmpbase != "$src_abs/"* ]] || die 'No suitable temporary directory'
work=$(mktemp -d -- "$tmpbase/dirpack.XXXXXXXX")
out_tmp=
cleanup() {
    [[ -z $out_tmp ]] || rm -f -- "$out_tmp"
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# NUL-delimited paths support spaces, newlines, glob characters, and leading '-'.
# find does not follow symbolic links. Keep the root entry even for empty trees.
find -P "$src_abs" -mindepth 1 -printf '%y%P\0' > "$work/entries"
: > "$work/ignored"
if (( ${#rules[@]} || use_gitignore )); then
    command -v git >/dev/null || die 'Git is required for ignore rules'
    mkdir -- "$work/empty"
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        git init --quiet --bare --template= "$work/git"
    mkdir -p -- "$work/git/info"
    : > "$work/git/info/exclude"
    for ((i=0; i<${#rules[@]}; i+=2)); do
        case ${rules[i]} in
            pattern)
                [[ ${rules[i+1]} != *$'\n'* ]] || die 'Use --ignore-from for multiline patterns'
                printf '%s\n' "${rules[i+1]}" >> "$work/git/info/exclude" ;;
            file)
                [[ -f ${rules[i+1]} && -r ${rules[i+1]} ]] || die "Cannot read rules: ${rules[i+1]}"
                cat -- "${rules[i+1]}" >> "$work/git/info/exclude"
                printf '\n' >> "$work/git/info/exclude" ;;
        esac
    done
    # A directory suffix lets Git distinguish directories from regular files,
    # even with the empty worktree used to disable implicit .gitignore rules.
    while IFS= read -r -d '' entry; do
        p=${entry:1}
        [[ ${entry:0:1} != d ]] || p+=/
        printf '%s\0' "$p"
    done < "$work/entries" > "$work/check"
    wt=$work/empty
    (( ! use_gitignore )) || wt=$src_abs
    status=0
    (cd -- "$wt" && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        git --git-dir="$work/git" --work-tree="$wt" -c core.excludesFile=/dev/null \
        check-ignore --no-index -z --stdin < "$work/check") > "$work/ignored" || status=$?
    (( status == 0 || status == 1 )) || die 'Git ignore evaluation failed'
fi

declare -A ignored=()
while IFS= read -r -d '' p; do ignored["${p%/}"]=1; done < "$work/ignored"
printf '.\0' > "$work/include"
while IFS= read -r -d '' entry; do
    kind=${entry:0:1}; p=${entry:1}
    [[ ! ${ignored[$p]+yes} ]] || continue
    case $kind in
        d|f|l) printf './%s\0' "$p" >> "$work/include" ;;
        *) printf 'Unsupported file type %s: %q\n' "$kind" "$p" >&2; exit 1 ;;
    esac
done < "$work/entries"

# Use a PAX archive for long names and high-resolution timestamps.
# --no-recursion prevents tar from bringing excluded children back in.
opts=()
(( preserve )) || opts+=(--mode='a=r,u+w,a+X')
tar --create --format=pax --file="$work/payload.tar" --directory="$src_abs" \
    "${opts[@]}" --no-recursion --null --files-from="$work/include"
read -r digest _ < <(sha256sum < "$work/payload.tar")
if [[ $mode == relative ]]; then target=./${src_abs##*/}; else target=$src_abs; fi

# Publish atomically, without overwriting an existing output.
out_tmp=$(mktemp -- "$out_parent/.dirpack-output.XXXXXXXX")
{
    cat <<'HEADER'
#!/usr/bin/env bash
# Self-contained directory archive generated by dirpack.sh.
set -euo pipefail
HEADER
    printf 'target=%q\nexpected_sha256=%q\n' "$target" "$digest"
    cat <<'BODY'
die() { printf 'restore: %s\n' "$*" >&2; exit 1; }
if (( $# )); then
    [[ $# == 1 && ( $1 == --help || $1 == -h ) ]] || die 'No arguments supported'
    printf 'Restore target: %q\nExisting targets are never overwritten.\n' "$target"
    exit 0
fi
for cmd in base64 tar sha256sum mktemp mv; do
    command -v "$cmd" >/dev/null || die "Missing command: $cmd"
done
[[ ! -e $target && ! -L $target ]] || die "Target already exists: $target"
archive= stage=
cleanup() {
    [[ -z $archive ]] || rm -f -- "$archive"
    if [[ -n $stage && -d $stage ]]; then
        chmod -R u+rwX -- "$stage" 2>/dev/null || :
        rm -rf -- "$stage" || :
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
archive=$(mktemp)
base64 --decode > "$archive" <<'DIRPACK_BASE64_PAYLOAD'
BODY
    base64 --wrap=76 -- "$work/payload.tar"
    cat <<'FOOTER'
DIRPACK_BASE64_PAYLOAD
read -r actual_sha256 _ < <(sha256sum < "$archive")
[[ $actual_sha256 == "$expected_sha256" ]] || die 'Payload SHA-256 mismatch'
parent=${target%/*}; parent=${parent:-/}
mkdir -p -- "$parent"
stage=$(mktemp -d -- "$parent/.dirpack-restore.XXXXXXXX")
# Never restore original uid/gid. Use archive mode bits independent of umask.
tar --extract --file="$archive" --directory="$stage" \
    --no-same-owner --same-permissions --delay-directory-restore
# mv -n may return success on a collision, so also check whether stage remains.
mv -T --no-clobber -- "$stage" "$target"
[[ ! -e $stage && ! -L $stage ]] || die "Target appeared during restore: $target"
stage=
printf 'Restored: %q\n' "$target"
FOOTER
} > "$out_tmp"
chmod 0700 -- "$out_tmp"
ln -T -- "$out_tmp" "$out_abs" || die 'Cannot publish output (possibly already exists)'
printf 'Created: %q\nRestore target: %q\n' "$out_abs" "$target"
