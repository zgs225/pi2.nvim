---
name: release
description: Cut a GitHub release for this Neovim plugin. Pick the next semver tag, build user-facing release notes (from CHANGELOG.md first, git log as fallback), confirm with the user, then publish and verify with the gh CLI. Use when the user asks to "make a release", "publish", or "tag a version".
---

# Release

Use this skill when the user wants to publish a GitHub release. `AGENTS.md` is the architecture charter; this skill is authoritative for the **release workflow**.

## Prerequisites

- `gh` CLI installed (Arch: `sudo pacman -S github-cli`) and authenticated:
  - `gh auth status` must show the account with the `repo` scope.
- Remote is `git@github.com:zgs225/pi2.nvim.git`; releases go to that repo.

## Workflow

1. Verify auth and inspect state:
   - `gh auth status`
   - `git tag --sort=-creatordate | head` and `gh release list --limit 5` — find the latest release.
   - `git status --short` and `git branch --show-current` — confirm a clean tree on `main`.
   - `git log --oneline -1` — the commit the tag will point at.
2. Determine the version with the user (do not assume):
   - First release: agree on a starting version (e.g. `v1.0.0`).
   - Subsequent releases: bump semver from the latest tag — `MAJOR` for breaking changes (`!` commits / `**BREAKING:**` changelog entries), `MINOR` for features, `PATCH` for fixes.
   - Confirm draft/prerelease status (default: normal release) and the target commit (default: latest `main`).
3. Build the release notes from the fixed template below. Show the draft to the user and get confirmation before publishing.
   - Collect the PRs/commits included since the previous release tag and identify any PR whose author is not the repository owner (`zgs225`); those contributors **must** be credited in the `## Contributors` section.
4. Write the confirmed notes to a temp file and publish:
   - `gh release create <tag> --target main --title "<tag>" --notes-file /tmp/<repo>-release-notes.md`
   - `gh release create` auto-creates **and pushes** the tag — no separate `git tag` / `git push --tags` needed.
5. Verify:
   - `gh release view <tag> --json tagName,name,isDraft,isPrerelease,targetCommitish,url`
   - Report the release URL.

## Release notes

`CHANGELOG.md` is the authoritative user-facing record — **draw notes from it first**, not from raw `git log`.

### Content rules

- Collect the changelog date sections accumulated since the previous release tag.
- Condense each entry to a single user-facing bullet; keep config keys, commands, and keymaps in backticks.
- Prefer user-facing framing over implementation detail — same rule as the `commit` skill.
- Only fall back to `git log --oneline --no-merges` when there is no changelog coverage — and never list all commits for a large history.
- **External PR contributors are mandatory:** for every PR included in this release whose author is not `zgs225` (the repository owner), add that PR's author to `## Contributors` with a GitHub profile link and the PR link. Do not omit credit for an external PR.

### Fixed template

Every release body MUST use exactly this structure and these headings, in this order — do not replace them with themed groups or other headings (`Added`, `Fixed`, etc.):

```markdown
## What's Changed

- **<Title>** — <User-facing description>.

- **<Title>** — <User-facing description>.

## Contributors

- [@<github-login>](https://github.com/<github-login>) — <short contribution summary> ([#<PR>](https://github.com/zgs225/pi2.nvim/pull/<PR>))

**Full Changelog**: https://github.com/zgs225/pi2.nvim/commits/<tag>
```

- Keep `## What's Changed` first; one bold-titled bullet per user-facing change, separated by a blank line.
- Include `## Contributors` only when the release contains PRs from people other than `zgs225`; omit the whole section when there are none (never leave it empty). One bullet per external contributor, naming their PR(s) and linking their GitHub profile and PR(s).
- Keep `**Full Changelog**: https://github.com/zgs225/pi2.nvim/commits/<tag>` as the final line.
- For the first release only, an intro paragraph describing the project may precede the fixed structure; do not change the headings.

## Output

When asked to release:
- state the proposed version, target commit, and draft/prerelease flags
- show the draft notes and wait for confirmation
- run `gh release create`
- report the created release URL and verified metadata

If the working tree is dirty or not on `main`, say so and resolve that before tagging.
