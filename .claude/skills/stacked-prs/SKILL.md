---
name: stacked-prs
description: Create, link, restack, or merge a chain of dependent pull requests using GitHub's stacked-PRs feature. Use when a change is too big for one PR, when a PR must land on top of another unmerged PR, or when merging such a chain.
---

# Stacked PRs

Sessions in this repo have rediscovered GitHub's stack feature and its API several times; this skill is the single place that records it.

## When to use

- A change is large enough that reviewers want it split, but the parts depend on each other.
- A branch must build on another branch whose PR is still open.
- You are merging, restacking, or dissolving an existing chain.

Not for independent PRs. Two PRs that both branch off `main` are not a stack.

## The model

A stack is an ordered list of open PRs in one repository: the bottom PR targets trunk, and each PR above targets the branch below it. Merging bottom-up merges one PR at a time; merging a mid-stack PR merges everything below it too and re-targets the PRs above at trunk. Branch protection is evaluated on *every* PR in the stack against the bottom PR's base, so every member needs its own green checks and approval.

Public preview. Same-repo branches only — no forks.

## Create or link a stack

Preferred: link existing PRs, bottom first. Needs no local tracking, so TBD's worktree-per-branch layout works fine.

```
gh extension install github/gh-stack          # one-time
gh stack link 101 102 103                     # PR numbers, URLs, or branch names
gh stack link 42 104                          # first arg = stack number: append to top
gh stack view --json                          # requires the current branch to be in the stack
gh stack unstack 42                           # dissolve
```

Branch arguments are pushed and get PRs created with the chaining already correct. `gh stack init/add/submit/sync/rebase/push` are the locally-tracked variant; skip them unless one worktree holds the whole chain.

REST equivalents (all need `-H "X-GitHub-Api-Version: 2026-03-10"`):

- `GET /repos/{owner}/{repo}/stacks` — list; `?pull_request=N` filters to the stack containing PR N
- `GET /repos/{owner}/{repo}/stacks/{number}` — one stack: `{number, base:{ref}, open, pull_requests:[{number, head:{ref,sha}, base:{ref}, state, merged_at, draft}]}`
- `POST /repos/{owner}/{repo}/stacks` with `{"pull_requests":[101,102,103]}` — create, bottom first
- `POST /repos/{owner}/{repo}/stacks/{number}/add` — append to the top
- `POST /repos/{owner}/{repo}/stacks/{number}/unstack` — remove unmerged PRs; the stack dissolves when empty

Without the extension, `gh api` makes the same calls and fills in `{owner}` and `{repo}` from the current checkout. Create a stack from PR numbers, bottom first, then read one back by number:

```
gh api -X POST -H "X-GitHub-Api-Version: 2026-03-10" repos/{owner}/{repo}/stacks \
  --input - <<< '{"pull_requests":[101,102,103]}'
gh api -H "X-GitHub-Api-Version: 2026-03-10" repos/{owner}/{repo}/stacks/826
```

GraphQL reads the same shape through `PullRequest.stack` and `PullRequest.stackEntry`:

```
gh api graphql -f query='query($o:String!,$r:String!,$n:Int!){
  repository(owner:$o,name:$r){ pullRequest(number:$n){
    stack { number size baseRefName
      entries(first:20){ nodes { position pullRequest { number baseRefName } } } } } }
}' -f o={owner} -f r={repo} -F n=101
```

The merge is a `stackMerge` mutation, but its input type is not exposed by introspection. Use `gh stack merge`; that is the supported path.

## Keep it green

1. **Dispatch tests for upper PRs.** `.github/workflows/test.yml` runs on `pull_request` only for PRs based on `main`, and on `push` only to `main`, so a PR whose base is another branch gets no `Test` run. Dispatch it: `gh workflow run test.yml --ref <branch> -f scope=full`. Of main's required checks, the dispatch produces only `test`. That check run lands on the head SHA and does satisfy main's required `test` check, even though `gh pr checks` will not list it. Confirm with `gh api repos/{owner}/{repo}/commits/<sha>/check-runs`. The required `Lint` check comes from `.github/workflows/lint.yml`, whose `pull_request` trigger, like `phone.yml`'s, has no branch filter, so it runs on every PR in a stack by itself and an upper PR gets `Lint` without a dispatch. Dispatch either (`gh workflow run lint.yml --ref <branch>`, `gh workflow run phone.yml --ref <branch>`) only to re-run it; a dispatch of `lint.yml` always runs the macOS self-tests.
2. **`claude-review` needs nothing extra.** It is `pull_request_target` with no branch filter, so it fires for every PR in the stack.
3. **Every PR needs its own approval.** The stack merge bypasses nothing.
4. **Restack after a lower branch changes.** `git rebase --onto <newLower> <oldLower>` on each branch above, bottom-up, then `git push --force-with-lease`. With local tracking, `gh stack sync` does it.
5. **Pull trunk into the bottom PR with `gh pr update-branch <bottom>`** — it makes a merge commit and never rewrites the bottom branch — then restack upward.

## Merge in one go

```
gh stack merge <stackNumber|prNumber> --squash --yes
```

Atomic and all-or-nothing up to the PR you name: if any member cannot merge, none do. This repo is squash-only, so always `--squash`. If the base has a merge queue, the stack is queued instead of merged directly. `delete_branch_on_merge` is on, so merged branches disappear on their own.

Never merge a chain top-down: a PR merged into the branch below it reaches `main` only inside the bottom PR's squash commit, under its title. Merging bottom-up one PR at a time is fine, since GitHub re-targets the PRs above at trunk after each merge.

## Gotchas

1. Exit code 9 from `gh stack` means the feature is not enabled for that repo or account.
2. `gh stack view` needs the current branch to be in the stack; `link` adds no local tracking, so read the stack over the API or by number instead.
3. `gh stack link` never removes PRs — re-listing a shorter set does not truncate the stack. Use `unstack`.
4. Order matters: arguments are bottom-to-top, and a wrong order rewrites PR bases.
5. Keep the chain linear. A branch with two children is not a stack and cannot be linked as one.
6. Never force-push the bottom branch after `gh pr update-branch` — you would drop the merge commit.
7. Merging a mid-stack PR silently merges everything below it. Name the PR you actually mean.
8. Forks are unsupported; every branch must live in `{owner}/{repo}`.
9. Every PR body still ends with the worktree deep-link and the session line (see CLAUDE.md).
10. If the base PR squash-merges before the upper PR is opened, its branch is deleted, and `gh pr create --base <that branch>` fails with "Base ref must be a branch" and "No commits between". Open the upper PR against `main`. To bring the squash in, `git merge -s ours origin/main` keeps the upper branch's tree as it is, which is right only when the squash's tree equals the base tip the upper branch already holds and `main` has nothing else it lacks: check that `git diff <old-base-tip> <squash-sha>` prints nothing and `git log HEAD..origin/main` lists only the squash. Otherwise merge `origin/main` normally, or `git rebase --onto origin/main <old-base-tip>`. An upper PR that is already open is re-targeted at `main` by GitHub itself.
