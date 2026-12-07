#!/usr/bin/env bash
# Run a native-picker selection with visible hook output and no action time limit.
# Adapted from rex-worktrunk; see LICENSE.
set -euo pipefail
export PATH="${PATH:-/usr/bin:/bin}:/opt/homebrew/bin"

finish() {
    local status=$?
    trap - EXIT
    if (( status != 0 )) && [[ -t 0 ]]; then
        printf '\nOperation stopped. See the output above. Press any key to close.\n'
        read -r -n1 || true
    fi
    exit "$status"
}
trap finish EXIT
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# == 7 ]] || fail 'Expected mode, target, source worktree, main worktree, origin block, app and session.'
mode=$1 target=$2 from=$3 main=$4 origin_block=$5 app=$6 session_id=$7
[[ -n $target ]] || fail 'No worktree target.'
[[ $target != -* || ( $mode == typed && $target == - ) ]] || fail 'Option-like branch names are not supported.'
for program in git wt jq rex; do command -v "$program" >/dev/null || fail "$program is not on PATH"; done

# Read fresh state, especially after a native confirmation was left open.
trees=$(wt list --format=json)
tree_filter='if type == "array" then .[] else .items[] end | {path: (.worktree.path // .path), main: (.worktree.main // .is_main // false)}'
if [[ $mode == remove || $mode == path ]]; then
    [[ $target == /* ]] || fail 'A worktree target must be an absolute path.'
    jq -e --arg path "$target" "$tree_filter | select(.path == \$path)" <<<"$trees" >/dev/null \
        || fail 'That worktree no longer exists. Reopen the picker.'
fi

if [[ $mode == remove ]]; then
    jq -e --arg path "$target" "$tree_filter | select(.path == \$path and .main == false)" <<<"$trees" >/dev/null \
        || fail 'The main worktree cannot be removed.'
    phases='["pre-remove","post-remove"]'
else
    phases='["pre-switch","post-switch","pre-start","post-start"]'
fi
approvals=$(wt config approvals list --format=json)
if jq -e --argjson phases "$phases" '.commands[] | select(.approved == false) | .phase as $phase | select($phases | index($phase))' <<<"$approvals" >/dev/null; then
    printf 'Repository hooks need approval. Review them in a terminal, then retry:\n\n  wt -C %q config approvals add\n' "$PWD" >&2
    exit 1
fi

if [[ $mode == remove ]]; then
    wt remove --foreground --no-delete-branch --format=json "$target"
    rex do -s "$session_id" -b "$origin_block" worktree_close "path=$target" "main=$main" "app=$app" >/dev/null
    exit 0
fi

args=(switch --no-cd --format=json)
case $mode in
    path) ;;
    local) git show-ref --quiet --verify "refs/heads/$target" || fail 'Local branch no longer exists.' ;;
    remote)
        git show-ref --quiet --verify "refs/remotes/$target" || fail 'Remote branch no longer exists.'
        if git show-ref --quiet --verify "refs/heads/$target"; then fail 'Remote ref conflicts with a local branch of the same name.'; fi
        ;;
    typed)
        case $target in
            '^'|'@'|'-'|pr:*|mr:*|https://*|http://*) ;;
            *)
                if ! git show-ref --quiet --verify "refs/heads/$target" && ! git show-ref --quiet --verify "refs/remotes/$target"; then
                    git check-ref-format --branch "$target" >/dev/null || fail 'Invalid branch name; names are kept exactly as typed.'
                    args+=(--create --base=@)
                fi
                ;;
        esac
        ;;
    *) fail "Unknown operation: $mode" ;;
esac

result=$(wt "${args[@]}" "$target")
path=$(jq -er '.path | select(type == "string" and startswith("/"))' <<<"$result")
branch=$(jq -r '.branch // ""' <<<"$result")
rex do -s "$session_id" -b "$origin_block" worktree_go "path=$path" "from=$from" "main=$main" "branch=$branch" "app=$app" >/dev/null
