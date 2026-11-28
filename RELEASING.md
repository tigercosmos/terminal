# Releasing terminal

There are two release paths, and they are independent:

- **The GitHub Release `.dmg`** — what people download today. Pushing a `v*`
  tag builds it in CI and attaches it to the release, with the Linux app's
  `.deb` beside it. No keys, no accounts, and nothing to set up. It ships
  *unsigned*. See [below](#the-github-release-dmg) and
  [the `.deb`](#the-linux-deb).
- **The signed, notarized, self-updating build** — `bun scripts/release.ts`,
  run on a maintainer's Mac. It needs a Developer ID, a Sparkle key, and a host
  for the archives, none of which this fork has yet. Everything after the next
  section describes it.

---

## The GitHub Release `.dmg`

[`.github/workflows/release.yml`](.github/workflows/release.yml) runs on a
`v*` tag push and:

1. runs [`scripts/build-dmg.ts`](scripts/build-dmg.ts), which builds the app
   universal (arm64 + x86_64) in Release, **unsigned** —
   `CODE_SIGNING_ALLOWED=NO`, the same reasoning as the
   [Makefile](Makefile): an ad-hoc signature plus Hardened Runtime trips
   Library Validation on the embedded `Sparkle.framework` and the app dies at
   launch;
2. checks the tag against `MARKETING_VERSION` and fails if they disagree, so a
   mistyped tag can't publish a mislabelled build;
3. packages `terminal-<version>.dmg` with `hdiutil` (the app plus an
   `/Applications` symlink — `create-dmg`'s arranged window needs Finder
   scripting, which is unreliable on a headless runner);
4. creates the release if the tag doesn't have one yet, using this version's
   [`CHANGELOG.md`](CHANGELOG.md) section as the notes, and uploads the `.dmg`;
   if you created the release yourself when tagging, it only uploads;
5. starts the Pages workflow again, because the site's download button is
   prerendered from the newest release and the push that bumped the version
   built it before this one existed. If the site still shows the old version
   after the release run is green, `gh workflow run pages.yml` does the same.

Cutting one:

```sh
# bump MARKETING_VERSION + CURRENT_PROJECT_VERSION, retitle the CHANGELOG
# section, commit, then:
git tag v1.1 && git push origin v1.1
```

The `release` skill in `.claude/skills/` walks an agent through this, including
the changelog, README, and website updates that go with it.

It runs on `xcode-27`, GitHub's preview image, because that is the only hosted
runner carrying an Xcode that can open this project — `macos-latest` stops at
26.6. Preview images can queue for a while or go missing; if the job can't
start, build the same `.dmg` on your own Mac and attach it by hand:

```sh
bun scripts/build-dmg.ts            # the same script the workflow runs
gh release upload v1.1 build/terminal-1.1.dmg
```

Because the build is unsigned, macOS quarantines the download and refuses to
open it until the flag is cleared:

```sh
xattr -dr com.apple.quarantine /Applications/Terminal.app
```

The workflow puts that line in every release's notes, and the website repeats
it under the download button. There is no in-app update from these builds —
Sparkle stays off until the setup below exists.

### The Linux `.deb`

The same tag push builds the Linux app as a Debian package for Ubuntu 22.04,
`tigercosmos-terminal_<version>_amd64.deb`, and attaches it to the same
release:

1. the `deb` job runs `make deb VERSION=<tag without its v>` in the
   `swift:6.4.3-jammy` container, at the same time as the `dmg` job. `make deb`
   refuses a version that is not `MARKETING_VERSION` (a `+suffix` or `~suffix`
   is allowed), as the `.dmg`'s `--expect` does;
2. the `publish-deb` job starts when both builds are done, whatever happened
   to the `dmg` job. It uploads the `.deb` to the release the `dmg` job made.
   If there is no release yet, because the `dmg` job failed or never started,
   it creates the release with the same notes. The two jobs never try to
   create the release at the same time.

The package is what `make install` installs, under `/usr`: the app and the
`terminal` command in `/usr/lib/terminal`, `/usr/bin/terminal` linked to the
command, the resources in `/usr/share/terminal`, the app's own desktop entry
(`terminal-linux --print-desktop-entry`) and its icons, and the licence in
`/usr/share/doc/tigercosmos-terminal/copyright`. `Depends` comes from
`dpkg-shlibdeps`, raised to the floors in the `Makefile`'s table. The
binaries have no debug information. There are no maintainer scripts: dpkg's
triggers update the desktop database and the icon cache. See
[`scripts/build-deb.sh`](scripts/build-deb.sh).

To build it by hand on Ubuntu 22.04, for example when the job fails:

```sh
make deb                    # build/tigercosmos-terminal_<version>_amd64.deb
gh release upload v1.1 build/tigercosmos-terminal_1.1_amd64.deb
```

`make test-linux-install` builds the package too. It checks the package's
fields and files, then runs the app unpacked from a temporary root. It never
installs the package.

---

## Sparkle: signed, notarized, self-updating builds

Terminal is built to auto-update with [Sparkle](https://sparkle-project.org),
but **this fork ships with updating turned off**: `SUFeedURL` and
`SUPublicEDKey` in `terminal/Info.plist` are both empty, and `Updater.swift`
declines to start Sparkle until they are set. Nothing below works until you
supply your own infrastructure:

- a host for the archives and `appcast.xml`, given to the scripts as
  `DOWNLOAD_URL_PREFIX` (there is no default — the scripts fail without it);
- **your own** EdDSA key pair (step 1). The key that used to be here belonged
  to the upstream project; you cannot sign with it, and it must not be trusted
  by builds you publish;
- optionally a Homebrew tap, named by `TAP_REPO`; release with `NO_TAP=1`
  until you have one.

With those in place, one release command produces the `.dmg` and the delta
updates.

Once set up, cutting a release is one command:

```sh
bun scripts/release.ts        # or: bun run release
```

- Updater code: [`terminal/Updater.swift`](terminal/Updater.swift) — **Check for Updates…**
  (app menu) and the **Updates** section in Settings.
- Feed URL + public key: [`terminal/Info.plist`](terminal/Info.plist)
  (`SUFeedURL`, `SUPublicEDKey`).
- Release automation (Bun + TypeScript): [`scripts/release.ts`](scripts/release.ts),
  [`scripts/generate-appcast.ts`](scripts/generate-appcast.ts),
  [`scripts/ExportOptions.plist`](scripts/ExportOptions.plist).

---

## One-time setup

The release script runs on [Bun](https://bun.sh) (`brew install bun`) and builds
the disk image with [`create-dmg`](https://github.com/create-dmg/create-dmg)
(`brew install create-dmg`). Optionally run `bun install` once for editor
type-checking of the scripts — it isn't needed to run them.

### 1. Sparkle signing keys

Every update is signed with an ed25519 key. The **private** key stays in your
login keychain; the **public** key ships in the app.

Download the Sparkle tools (`Sparkle-<version>.tar.xz` from the
[releases page](https://github.com/sparkle-project/Sparkle/releases)), unpack,
then:

```sh
./bin/generate_keys
```

Copy the printed public key into [`terminal/Info.plist`](terminal/Info.plist), replacing
the placeholder `SUPublicEDKey` (it decodes to `REPLACE-ME-WITH-REAL-SPARKLE-KEY`,
so it's obvious if you forget). Back the private key up somewhere safe:

```sh
./bin/generate_keys -x sparkle_private_key.txt   # export → password manager
./bin/generate_keys -f sparkle_private_key.txt   # import on another machine / CI
```

> ⚠️ Lose the private key and you can't ship updates to existing users. Keep it.

Put the Sparkle `bin/` on your `PATH`, or point the release at it with
`SPARKLE_BIN=/path/to/Sparkle/bin`.

### 2. Developer ID signing + notarization

Sparkle needs the app signed with your **Developer ID** and **notarized**
(Gatekeeper blocks un-notarized apps; Hardened Runtime is already enabled in the
project).

- Install your **Developer ID Application** certificate in the login keychain.
  The script signs the `.dmg` with it too; if you have more than one such cert,
  set `SIGN_IDENTITY` to the exact name or SHA-1.
- Set `teamID` in [`scripts/ExportOptions.plist`](scripts/ExportOptions.plist)
  (find it with `xcrun security find-identity -v -p codesigning`).
- Store notarization credentials once as a keychain profile named `NOTARY`:
  ```sh
  xcrun notarytool store-credentials NOTARY \
    --apple-id you@example.com --team-id XXXXXXXXXX
  # (paste an app-specific password, or use --key for an App Store Connect API key)
  ```

### 3. Cloudflare R2 bucket + domain

1. Create an R2 bucket (default name the script expects: `terminal-releases` — or set
   `R2_BUCKET`).
2. Attach a custom domain you control to the bucket
   (R2 → your bucket → Settings → Custom Domains). This serves objects publicly
   at `<DOWNLOAD_URL_PREFIX>/<file>`.
3. Create an **R2 API token** (R2 → Manage API Tokens → Object Read & Write).
   It only needs access to this one bucket — the script passes
   `--s3-no-check-bucket`, so no bucket-creation permission is required.

### 4. rclone remote for R2

The script uses [rclone](https://rclone.org) to sync the bucket
(`brew install rclone`). Add an R2 remote named `r2` — either run
`rclone config` (type **S3**, provider **Cloudflare**), or drop this into
`~/.config/rclone/rclone.conf`:

```ini
[r2]
type = s3
provider = Cloudflare
access_key_id = <R2 access key id>
secret_access_key = <R2 secret access key>
endpoint = https://<ACCOUNT_ID>.r2.cloudflarestorage.com
region = auto
no_check_bucket = true
```

`no_check_bucket = true` stops rclone from trying to create the (already
existing) bucket — needed for bucket-scoped tokens. The script also passes
`--s3-no-check-bucket`, so this line is belt-and-suspenders.

Verify with `rclone lsf r2:terminal-releases --s3-no-check-bucket`.

---

## Cutting a release

Steps 1 and 2 are shared with the GitHub Release `.dmg` above — the tag push
and this script both read the version and the notes from the same two places.

1. **Bump the version** in the `terminal` target's build settings:
   - `MARKETING_VERSION` — user-visible, e.g. `1.1` (`CFBundleShortVersionString`).
   - `CURRENT_PROJECT_VERSION` — build number, e.g. `2` (`CFBundleVersion`).
     **Must increase every release** — Sparkle compares it to decide what's newer.
2. **Write the release notes** — add a `## [1.1]` section at the top of
   [`CHANGELOG.md`](CHANGELOG.md) (the heading must match `MARKETING_VERSION`).
3. **Run it:**
   ```sh
   bun scripts/release.ts        # or: bun run release
   ```

That's it. The script archives → exports a Developer ID app → builds a
notarized, stapled **`.dmg`** → staples the app and zips it for Sparkle →
attaches the matching `CHANGELOG.md` section as release notes → pulls the 15
most recent archives from R2 by default (so Sparkle can build deltas) →
regenerates `appcast.xml` → uploads the DMG and the update archives to R2. When
it finishes:

- **Download link** (for the website): `<DOWNLOAD_URL_PREFIX>/terminal-<version>.dmg`
- **In-app updates**: served from the same origin via the appcast.

Notarizing the DMG also notarizes the app's code, so the script staples both from
a single submission — the DMG for direct downloads, the app for the Sparkle zip.

Finally it bumps the **Homebrew cask** (see below).

Test by running an **older** build and choosing **Check for Updates…**.

### Options

| Env | Default | Purpose |
| --- | --- | --- |
| `R2_BUCKET` | `terminal-releases` | R2 bucket name |
| `R2_REMOTE` | `r2` | rclone remote name |
| `NOTARY_PROFILE` | `NOTARY` | `notarytool` keychain profile |
| `SIGN_IDENTITY` | `Developer ID Application` | codesigning identity for the DMG |
| `EXPORT_OPTIONS` | `scripts/ExportOptions.plist` | export config |
| `DOWNLOAD_URL_PREFIX` | — (required) | base URL in the appcast |
| `HISTORY_COUNT` | `15` | number of recent archives to pull for delta generation |
| `TAP_REPO` | — (required for `NO_TAP` unset) | tap holding the Homebrew cask |
| `TAP_CASK` | `Casks/terminal.rb` | cask path within the tap |
| `TAP_DIR` | `build/homebrew-tap` | local checkout of the tap |
| `FORCE=1` | — | re-release a version that already exists |
| `NO_TAP=1` | — | skip bumping the Homebrew cask |
| `NO_HISTORY=1` | — | skip pulling old archives (full updates, no deltas) |

---

## The Homebrew cask

There is no Homebrew tap for this fork yet. Once you create one, set
`TAP_REPO` to it (for example `<you>/homebrew-tap`) and the cask at
`Casks/terminal.rb` will point at the same `.dmg` your release host serves, so
it needs the new version and its `sha256` after every release. Until then,
release with `NO_TAP=1`.

`scripts/release.ts` does that for you as its last step
([`scripts/bump-cask.ts`](scripts/bump-cask.ts)): it hashes the DMG it just
built, clones/refreshes the tap under `build/homebrew-tap`, rewrites the
`version` and `sha256` stanzas, and pushes a `terminal <version>` commit. It needs
**push access to the tap over SSH** — nothing else.

The bump runs *after* the upload, so the hash always covers a DMG that's already
fetchable, and a failure there is a warning rather than a failed release — the
release is live either way. Retry it on its own:

```sh
bun scripts/bump-cask.ts 1.1     # downloads the published DMG if it's not in build/
```

Re-running when the cask already names that version is a no-op. Set `NO_TAP=1`
to skip the bump entirely.

The cask's `depends_on macos:` mirrors the app's `LSMinimumSystemVersion`, which
the bump doesn't touch — it only warns when the two drift apart. If you raise the
deployment target, edit that stanza in the tap by hand.

---

## Notes

- **Two artifacts per release:** a notarized `.dmg` (what people download) and a
  `.zip` (what Sparkle installs, with binary deltas). Only the `.zip` goes in the
  appcast; point your website's download button at
  `<DOWNLOAD_URL_PREFIX>/terminal-<version>.dmg`. Want a stable URL? Add a
  redirect from e.g. `/download` to the newest `.dmg`.
- **Automatic checks:** by default Sparkle asks the user once whether to allow
  automatic update checks. To opt in by default (no prompt), add to
  [`terminal/Info.plist`](terminal/Info.plist):
  ```xml
  <key>SUEnableAutomaticChecks</key>
  <true/>
  ```
  The **Updates** settings toggle lets users change it either way.
- **Release notes** live in [`CHANGELOG.md`](CHANGELOG.md). The release script
  publishes the matching version section as `terminal-<version>.md` next to the
  archive, and `generate_appcast` links it as the update's release notes
  (Sparkle 2.9+ renders Markdown). No matching section → the release just ships
  without notes. Notes for older versions stay in R2, so they keep showing.
- Until the real `SUPublicEDKey` is in place, the app runs and checks the feed
  fine, but installing an update fails signature verification by design.
- terminal isn't sandboxed, so no Sparkle XPC services need bundling.
- Old archives stay in R2 so users far behind can still download them. Only the
  recent archives needed for new deltas are staged under `build/`, which is
  git-ignored.
