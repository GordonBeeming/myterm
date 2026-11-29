---
name: create-release
description: Publish and verify a signed MyTerm macOS release. Use only when Gordon explicitly asks to create, cut, publish, or ship a MyTerm release.
---

# Create a MyTerm release

Publish a release from `GordonBeeming/myterm` and follow it through app signing, app notarization, DMG signing, DMG notarization, the GitHub asset, and the signed Homebrew tap update. Do not create any release unless Gordon explicitly invokes this skill or clearly asks to publish one.

Use `docs/RELEASING.md` as the repository release reference and keep its trust chain intact.

## Preconditions

Stop before publishing unless all of these are true:

- Resolve the release SHA from GitHub's `main` branch. Keep the current checkout and branch in place.
- Verify that exact commit's signature locally and confirm GitHub reports it verified.
- The public repository is `GordonBeeming/myterm`.
- The GitHub `prod` environment contains these secret names:
  - `APPLE_ID`
  - `APPLE_TEAM_ID`
  - `APPLE_APP_PASSWORD`
  - `DEVELOPER_ID_CERTIFICATE`
  - `DEVELOPER_ID_PASSWORD`
  - `HOMEBREW_TAP_DEPLOY_KEY`
- Local verification passes for the pinned SHA. Run the checks from a clean source tree that matches its Git tree, on any branch. Reuse passing local checks on an identical Git tree if you verified that source was clean when checked. Fetch the commit if its object is missing, following the git-usage skill. If you need a separate checkout to run tests, follow the session's checkout authorization rules.

  ```bash
  swift test --parallel
  make verify VERSION=0.1.0 BUILD=1
  actionlint .github/workflows/build.yml
  shellcheck run.sh script/*.sh Resources/myterm-browser
  ```

`swift test` and `make verify` both build SwiftTerm, which compiles a `.metal` shader. Without a
Metal compiler on the machine they fail at `unable to spawn process 'metal'`. Command Line Tools
alone do not provide one: Metal ships as a separate Xcode component, so the fix is a full Xcode
install plus `xcodebuild -downloadComponent MetalToolchain`. `actionlint` and `shellcheck` are
unaffected and must still pass.

When the Metal toolchain is missing, both build gates may run on CI instead, but only with all of
this confirmed and reported for the exact release head:

- the `Build & Test` job is green, and its `Build all targets` and `Run tests` steps both succeeded
- the `Verify App Bundle` job is green. This is the substitute for `make verify`, and it runs the
  same `make verify` command, so it assembles the bundle, copies resources, writes the plist, signs
  ad-hoc, and then runs `codesign --verify --deep --strict` and `plutil -lint` against the result
- the release workflow's signing job declares `needs: [build-and-test, verify-bundle]`, so both gate
  the signed artifacts on the release run itself

**Do not treat the Developer ID job as the bundle check.** It is triggered by `release.published`,
so it only starts once the release exists. A packaging failure caught there leaves a published tag
whose distribution run failed, and this skill forbids deleting that tag. The bundle has to be proven
before `gh release create`, which is what `Verify App Bundle` is for.

Tell Gordon which gates ran where rather than reporting the precondition block as passed.

List environment secret names with `gh secret list --repo GordonBeeming/myterm --env prod`. Never print or retrieve their values.

## Version convention

- Prefer `vMAJOR.MINOR` for normal releases, for example `v0.2`.
- Increment the minor version unless Gordon requests a different version.
- Use `vMAJOR.MINOR.PATCH` only for an explicit patch or hotfix release.
- The workflow accepts both forms, strips the leading `v` for the app version, and produces `myterm-VERSION-aarch64.dmg`.
- Never reuse, move, delete, or overwrite an existing tag or release.

## Publish

1. Pin GitHub's `main` commit and verify its signature:

   ```bash
   release_sha=$(gh api repos/GordonBeeming/myterm/branches/main --jq '.commit.sha')
   test -n "$release_sha" &&
     gh api "repos/GordonBeeming/myterm/commits/$release_sha" |
       jq -e --arg sha "$release_sha" 'select(.sha == $sha and .commit.verification.verified == true) | {sha, verified: .commit.verification.verified}' &&
     git verify-commit "$release_sha"
   ```

   For a GitHub-signed squash commit, use GitHub's [public web-flow signing key](https://github.com/web-flow.gpg) in a temporary GPG keyring if the key is unavailable locally.

2. Choose the next version from the latest published stable release. If the tag is absent locally, fetch it by name using the authenticated fetch procedure in the git-usage skill. Review the changes from that release to the pinned SHA:

   ```bash
   gh release list --repo GordonBeeming/myterm --limit 10
   last_stable_tag=$(gh release view --repo GordonBeeming/myterm --json tagName --jq .tagName)
   git log "$last_stable_tag..$release_sha" --oneline
   ```

3. Write concise release notes from the actual commits. Include the Homebrew install command and any real compatibility or entitlement limitation.

   An update must keep attaching to terminals the previous build started. If
   `SessionHostMessage.protocolVersion` or an existing attachment or checkpoint format changed since
   the last stable tag, stop and tell Gordon before publishing. Explain which running terminals
   will lose reattachment and record that in the release notes.

4. Recheck that GitHub's `main` still resolves to the pinned SHA. If it moved, repeat the checks for the new commit. Require a new tag, then verify the published tag resolves to the pinned SHA. The `release.published` event starts distribution.

   ```bash
   release_tag=vMAJOR.MINOR
   tag_count=$(gh api "repos/GordonBeeming/myterm/git/matching-refs/tags/$release_tag" |
     jq -er --arg ref "refs/tags/$release_tag" '[.[] | select(.ref == $ref)] | length')
   test "$tag_count" = 0 &&
     test "$(gh api repos/GordonBeeming/myterm/branches/main --jq '.commit.sha')" = "$release_sha" &&
     gh release create "$release_tag" \
       --repo GordonBeeming/myterm \
       --target "$release_sha" \
       --title "MyTerm vMAJOR.MINOR" \
       --notes-file /path/to/release-notes.md &&
     test "$(gh api "repos/GordonBeeming/myterm/commits/$release_tag" --jq '.sha')" = "$release_sha"
   ```

## Watch the distribution workflow

Find the new `release` event run and watch it to completion:

```bash
gh run list \
  --repo GordonBeeming/myterm \
  --workflow "Build and Test" \
  --event release \
  --limit 10 \
  --json databaseId,createdAt,status,conclusion,headSha,url
gh run watch RUN_ID --repo GordonBeeming/myterm --exit-status
```

The successful run must perform this exact security chain:

1. Build the arm64 app.
2. Sign `myterm.app` with Developer ID Application, hardened runtime, and secure timestamp.
3. Verify, notarize, staple, and validate the app.
4. Create `myterm-VERSION-aarch64.dmg`.
5. Sign the DMG with Developer ID and secure timestamp as a separate artifact.
6. Verify, notarize, staple, and validate the DMG with `codesign`, `stapler`, `hdiutil`, and Gatekeeper.
7. Upload the DMG to the release.
8. Update `GordonBeeming/homebrew-tap/Casks/myterm.rb` with an unsigned `myterm-release[bot]` commit.

On failure, inspect `gh run view RUN_ID --log-failed`, report the exact failed gate, and fix forward. Never bypass signing, notarization, or validation, and never silently delete the failed release or tag.

## Verify the published result

1. Confirm the release is published, its tag resolves to the pinned SHA, and it contains the expected DMG asset:

   ```bash
   gh release view "vMAJOR.MINOR" --repo GordonBeeming/myterm \
     --json url,isDraft,isPrerelease,tagName,targetCommitish,assets
   gh api repos/GordonBeeming/myterm/commits/vMAJOR.MINOR --jq .sha
   ```

2. Download the asset into a temporary directory and verify the DMG independently:

   ```bash
   RELEASE_TMP=$(mktemp -d)
   gh release download "vMAJOR.MINOR" \
     --repo GordonBeeming/myterm \
     --pattern 'myterm-VERSION-aarch64.dmg' \
     --dir "$RELEASE_TMP"
   codesign --verify --strict --verbose=2 "$RELEASE_TMP/myterm-VERSION-aarch64.dmg"
   xcrun stapler validate "$RELEASE_TMP/myterm-VERSION-aarch64.dmg"
   hdiutil verify "$RELEASE_TMP/myterm-VERSION-aarch64.dmg"
   spctl --assess --type open --context context:primary-signature --verbose=2 \
     "$RELEASE_TMP/myterm-VERSION-aarch64.dmg"
   ```

3. Confirm the tap cask uses the release version, URL, and DMG SHA-256 (compare the cask's `sha256` against `shasum -a 256` of the DMG you downloaded, not against the workflow log). Confirm the tap update commit is authored by `myterm-release[bot]`.

   That commit is unsigned by design. `myterm-release[bot]` is a bot identity with no GitHub account
   behind it, so there's no account to attach a signing key to and no way GitHub could ever verify a
   signature on its commits. Don't expect one, and don't treat its absence as a failed gate.

4. Remove only the temporary verification directory after every check succeeds.

Never install, upgrade, or replace the local `/Applications/myterm.app`, through Homebrew or
otherwise. Gordon upgrades with the app's own updater. Swapping the bundle under a running myterm
breaks its helper signature checks, so new panes fail until he restarts it.

Report the release URL, workflow URL and conclusion, source commit verification, app and DMG trust checks, asset name, tap commit, and cask SHA verification. Do not call the release complete while any one of these remains unverified.
