# Agent instructions

## Git history

- Use Conventional Commits for every commit, such as `feat(tui): ...`, `fix(cli): ...`, or `chore(release): ...`.
- Use `git rebase -i` to clean up recent task commits when their messages or grouping need correction.
- After an authorized rebase of a published branch, push with `--force-with-lease`.

## Releases

When Marian asks to merge an `rz` version bump, finish the release without waiting for a separate request.

1. Publish an annotated `vX.Y.Z` tag on the verified merge commit.
2. Verify the source archive, update `Formula/rz.rb` in `marianposaceanu/homebrew-tap` and push the formula.
3. Sync the local tap and run `brew upgrade marianposaceanu/tap/rz`.
4. Verify `rz --version` and run `brew test marianposaceanu/tap/rz`. Keep tests isolated from live Ghostty windows and sessions.
