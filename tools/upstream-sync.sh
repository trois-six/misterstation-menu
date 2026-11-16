#!/bin/bash
# Follows Menu_MiSTer's releases (a release is a new releases/menu_*.rbf on
# its master branch; the repository has no GitHub releases or tags).
#
# When upstream has a release that is not merged yet:
#   * opens an issue "Menu_MiSTer menu_YYYYMMDD" (label `upstream`, once
#     per release) with the upstream commits, the files they change and
#     those this fork changes too;
#   * merges upstream into a branch upstream/menu_YYYYMMDD, the release
#     bitstreams (releases/) left out as in the fork;
#   * clean merge: pushes the branch and opens a pull request closing the
#     issue; conflicts: no pull request, the issue lists the files.
#
# Run from the repository's root on the branch to follow (main), with
# full history. Environment:
#   UPSTREAM_URL     default https://github.com/MiSTer-devel/Menu_MiSTer.git
#   UPSTREAM_BRANCH  default master
#   GH_TOKEN         for gh (issues, pull requests) and the push
#   DRY_RUN=1        print the issue and pull request instead of creating
#                    them: no remote, branch or commit is created, nothing
#                    is pushed, the checkout is left as it was (local tests)
#
# The merge is made in a temporary worktree, so the checkout the script
# runs from is never touched.
set -euo pipefail

UPSTREAM_URL=${UPSTREAM_URL:-https://github.com/MiSTer-devel/Menu_MiSTer.git}
UPSTREAM_BRANCH=${UPSTREAM_BRANCH:-master}
DRY_RUN=${DRY_RUN:-0}
LABEL=upstream

git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
up=$(git rev-parse FETCH_HEAD)
head=$(git rev-parse HEAD)
base=$(git merge-base "$head" "$up")
if [ "$base" = "$up" ]; then
	echo "Up to date with Menu_MiSTer $(git rev-parse --short "$up")."
	exit 0
fi

# The releases upstream added since the last merge, newest last.
mapfile -t releases < <(git diff --name-only --diff-filter=A "$base" "$up" -- 'releases/menu_*.rbf' | sort)
if [ "${#releases[@]}" -eq 0 ]; then
	echo "Menu_MiSTer moved ($(git rev-list --count "$base..$up") commits) without a new release."
	exit 0
fi
release=$(basename "${releases[-1]}" .rbf)
title="Menu_MiSTer $release"
branch="upstream/$release"

if [ "$DRY_RUN" != 1 ]; then
	gh label create "$LABEL" --color 0e8a16 \
		--description "A Menu_MiSTer release to merge" >/dev/null 2>&1 || true
	existing=$(gh issue list --state all --label "$LABEL" --limit 100 \
		--json number,title --jq ".[] | select(.title == \"$title\") | .number")
	if [ -n "$existing" ]; then
		echo "$title: already handled in issue #$existing."
		exit 0
	fi
fi

# What upstream changed, and what of it this fork changed too.
up_files=$(git diff --name-only "$base" "$up" -- . ':(exclude)releases')
fork_files=$(git diff --name-only "$base" "$head")
overlap=$(comm -12 <(sort <<<"$up_files") <(sort <<<"$fork_files") | sed '/^$/d')

# The merge, in a temporary worktree: on a new branch from the followed
# one, or (dry run) on a detached HEAD that is never committed.
target=$(git rev-parse --abbrev-ref HEAD)
wt=$(mktemp -d)
cleanup() {
	git worktree remove --force "$wt" >/dev/null 2>&1 || true
	rm -rf "$wt"
	# no branch left behind when nothing is pushed
	if [ "$DRY_RUN" != 1 ] && [ "${merged:-0}" != 1 ]; then git branch -q -D "$branch" 2>/dev/null || true; fi
}
trap cleanup EXIT
if [ "$DRY_RUN" = 1 ]; then
	git worktree add -q --detach "$wt" "$head"
else
	git worktree add -q -B "$branch" "$wt" "$head"
fi
merged=1
git -C "$wt" merge -q --no-ff --no-commit "$up" >/dev/null 2>&1 || merged=0
# The release bitstreams stay out of the fork.
git -C "$wt" rm -r -q --cached --ignore-unmatch releases >/dev/null
rm -rf "$wt/releases"
conflicts=$(git -C "$wt" diff --name-only --diff-filter=U)
if [ -n "$conflicts" ]; then
	merged=0
	git -C "$wt" merge --abort
elif [ "$merged" = 0 ] && ! git -C "$wt" rev-parse -q --verify MERGE_HEAD >/dev/null; then
	echo "The merge failed before any conflict." >&2
	exit 1
else
	merged=1
	if [ "$DRY_RUN" = 1 ]; then
		git -C "$wt" merge --abort
	else
		git -C "$wt" commit -q -m "chore(upstream): merge menu_mister $release" \
			-m "Menu_MiSTer $(git rev-parse --short "$up") ($UPSTREAM_URL), its releases/ left out."
	fi
fi

list() { if [ -n "$1" ]; then sed 's/^/* `/; s/$/`/' <<<"$1"; else echo "(none)"; fi; }
body=$(cat <<BODY
Menu_MiSTer published **$release** ($(printf '%s ' "${releases[@]##*/}")).

Upstream commits since the last merge ($(git rev-parse --short "$base")..$(git rev-parse --short "$up")):

\`\`\`
$(git log --format='%h %ad %s' --date=short "$base..$up")
\`\`\`

Files upstream changed (releases/ left out):

$(list "$up_files")

Of them, files this fork changed too (review these first; \`sys/\` comes from Template_MiSTer):

$(list "$overlap")

Merge: $(if [ "$merged" = 1 ]; then echo "clean, see the pull request of branch \`$branch\`."; else echo "**conflicts**, no pull request; merge by hand:"; echo; list "$conflicts"; fi)

Before merging: build the core (Quartus), run the model tests and simulations, test on the board (official menu vs this core, ENABLE cleared must match the official menu), check the timing report.
BODY
)

if [ "$DRY_RUN" = 1 ]; then
	printf '=== issue: %s\n%s\n' "$title" "$body"
	[ "$merged" = 1 ] && printf '=== pull request: %s -> %s\n' "$branch" "$target"
	exit 0
fi

issue_url=$(gh issue create --title "$title" --label "$LABEL" --body "$body")
echo "Opened $issue_url"
if [ "$merged" = 1 ]; then
	git push -q origin "$branch"
	gh pr create --head "$branch" --base "$target" \
		--title "chore(upstream): merge menu_mister $release" \
		--body "Closes #${issue_url##*/}. Merges Menu_MiSTer $release; see the issue for the changes and the checks to run before merging." \
		--label "$LABEL"
fi
