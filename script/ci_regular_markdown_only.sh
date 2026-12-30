# Shared by the Windows and Linux routing scripts (which enable pipefail).
# Return success only when the selected diff is empty or contains nothing but
# ordinary non-executable Windows Markdown additions, edits and deletions.
ci_regular_markdown_only() {
    local base="${1-}" metadata path old_mode new_mode old_oid new_oid status extra entry
    local saw_markdown=false
    [[ -n "$base" ]] || return 1
    shift
    # Do not exclude paths before checking their Git modes: a Markdown-named
    # symlink can point to a runtime plugin directory, and a rename from code
    # must retain the deletion of the original runtime input.
    git diff --raw -z --no-ext-diff --no-renames --ignore-submodules=none "$base" HEAD -- "$@" |
        {
            while IFS= read -r -d '' metadata; do
                IFS= read -r -d '' path || return 1
                [[ "$path" == windows/*.md ]] || return 1
                IFS=' ' read -r old_mode new_mode old_oid new_oid status extra <<< "$metadata"
                [[ -z "$extra" ]] || return 1
                case "$status:$old_mode:$new_mode" in
                    A::000000:100644|M::100644:100644|D::100644:000000) ;;
                    *) return 1 ;;
                esac
                saw_markdown=true
            done
            # An unchanged runtime symlink can expose a changed Markdown file
            # under a different name. If the selected tree contains aliases
            # or submodules, do not infer that a Markdown change is inert.
            if [[ "$saw_markdown" == true ]]; then
                git ls-tree -r -z HEAD -- "$@" |
                    while IFS= read -r -d '' entry; do
                        case "$entry" in
                            '120000 '*|'160000 '*) return 1 ;;
                        esac
                    done
            fi
        }
}
