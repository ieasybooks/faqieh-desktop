# Faqieh Desktop

[Werb](https://github.com/AdamMusa/werb) opens [Faqieh](https://faqieh.com/ar) in the system web view. The app can also download public audio and search timed transcripts offline. This development build needs a compatible Faqieh web deployment for desktop controls.

The window opens maximized. You can unmaximize or resize it down to a content area of 1024 × 640.

## Run locally

Install Git, Ruby, Bundler, a C compiler, curl, tar and [Spinel](https://github.com/matz/spinel/tree/a93fdcb7cf574757f514d56adebaddfe9810648e). Set `SPINEL` to its executable. Linux builds need GTK 3 and WebKitGTK 4.1 headers. The versions used for testing are Ruby 4.0.10 and Bundler 4.0.20.

```sh
bundle install
bundle exec ruby test/all.rb
bundle exec ruby bin/dev
```

Development uses upstream Werb `main`. The lockfile pins the tested revision.

Linux packages require glibc 2.38 or newer, available on Debian 13 and Ubuntu 24.04. Install the package with APT so it also installs WebKitGTK, the playback codecs, FFmpeg and Zenity.

## Offline transcript search

Tests, development and packaging compile [sqlite-tokenizer-ar 0.1.16](https://github.com/yshalsager/sqlite-tokenizer-ar/tree/5061544cc29b1cc6aaade15239ca56b123bf433a) from a checksum-verified source download cached under `build/`. The installed app uses the bundled extension offline. Downloads search applies the upstream defaults to normalized transcript text. For example, «علم» finds «العلم». Common words such as «في» are dropped and different words such as «قرآن» and «قرون» can share a stem. Highlights show the matching words in the original text.

A writable library builds the Arabic index in batches from saved passages. The standard index remains available while that runs and on older builds. Changes made without the extension cause a rebuild on the next writable open with it. A read-only library uses whichever complete index is available. Both indexes are derived from the saved transcripts. Media titles and other catalog tabs keep their existing search. Find inside a single transcript continues to match parts of words as you type, including while indexing.

The [offline comparison tools](docs/arabic-search.md) measure both indexes on the same library and are excluded from installers.

## Moving a library

Choose **Move library** in Settings and keep the original drive connected until the move finishes. After an interruption, retry the move to the same folder. Faqieh compares the files with the original before switching to a completed copy. Include `library.id`, `library.copy` and `library.source` in backups when present. They help Faqieh identify the original folder and distinguish it from an unfinished copy after a drive reconnects.

If Faqieh reports that the library folder has changed, reconnect the original drive. If you restored a backup there, choose **Open existing library** in Downloads and select the restored folder. Faqieh still checks for unfinished and abandoned moves before opening it.

On Windows, keep libraries and personal files outside `%LOCALAPPDATA%\Programs\Faqieh`. Setup and the updater replace this directory. Uninstall removes the entire `app` and `runtime` folders. If an update detects a library or extra files, move them out and retry in the same window. If Faqieh cannot check the folder, run Setup again to repair the installation.

If the installation folder is a link or the installation has lost its file list, close Faqieh and run Setup interactively. Setup asks before renaming the old folder or link and shows the backup path. The link target stays in place. A silent installation stops without making that change.

## Build a package

Run on the target operating system and CPU architecture. Development and packaging use the same upstream Werb revision. Werb starts the local server and bundles Ruby with the app.

```sh
ruby packaging/build.rb
```

| System | Prerequisites | Output in `dist/` |
| --- | --- | --- |
| macOS 15 or later (Apple Silicon or Intel) | Xcode Command Line Tools | Disk image (`.dmg`) |
| Windows (x64) | RubyInstaller x64, MSYS2 UCRT64 with Make and GCC, and WebView2 | Setup program (`.exe`) |
| Linux (AMD64 or ARM64) | GTK 3 and WebKitGTK 4.1 | Debian package (`.deb`) |

macOS and Windows builds compile a local-only FFmpeg executable with LAME for MP3 clips. The build script pins and checks both source archives, includes their licenses and prepares the corresponding source archive for distribution. Debian and Ubuntu use system FFmpeg, GStreamer and Zenity. Use `bash packaging/codecs.sh` to rebuild the helper.

Local builds use the Release Please manifest, or the configured initial version before the first release. Set `FAQIEH_VERSION` to override it. macOS apps use an ad hoc signature and lack notarization. Windows installers are unsigned.

## Release

Use [Conventional Commits](https://www.conventionalcommits.org/) for changes that should ship, such as `feat: add keyboard shortcuts` or `fix: restore the window size`. For squash merges, use that format in the PR title.

[Release Please](https://github.com/googleapis/release-please) keeps a release PR up to date on `main` with the version and changelog. The first release is `v0.0.1`. Each release increments the patch number, including releases with new features.

**Merging the release PR approves publication.** The designated release owner merges it on `main`. Release Please creates the tag and draft, then calls the installer workflow for the tagged commit. All five builds must pass. The Mac jobs sign and notarize the disk images. The publisher signs the update manifest and APT index and attaches the five versioned installers, their five stable copies, the update manifest, the codec sources and five APT files to the same draft.

The publisher checks the tag and compares the names, sizes and SHA-256 digests of all 17 assets with GitHub's copy. It rejects stale releases and unexpected files. It then publishes the draft as the latest [GitHub Release](https://github.com/ieasybooks/faqieh-desktop/releases). The final job downloads the public files without a token and retries stale responses for up to ten minutes.

- If a build or draft check fails, fix the cause and rerun the failed jobs on the original **Release Please** run. Keep the draft private until the checks pass.
- If signing needs a workflow repair, merge the repair first. The release owner can run **Release Please** on `main` with the numeric ID of the existing draft in `resume_draft`. The workflow checks the draft, tag, commit and current version again. All five installers build from the tagged sources. Only the Mac signing tools come from the repaired workflow after the app is built.
- If the public download check fails, the release is already public. Inspect the failed URL and rerun the verification job after confirming the expected bytes. For the initial rollout, deploy the website after all five public download links pass verification.
- Pull requests and manual runs of **Release** build test installers in `desktop-test`. Their artifacts expire after seven days. They do not publish.

## Release configuration

The two production GitHub environments accept only `main`. The Cloudflare vault checks the repository, actor, event, ref, caller workflow, called workflow and environment using GitHub OIDC. The release owner must match the vault policy. There is no separate approval after the release PR merge.

| Environment | Access granted by the vault |
| --- | --- |
| `desktop-apple` | Developer ID Application identity, its password and the App Store Connect key for notarization |
| `desktop-release` | Ed25519 application update key and the separate OpenPGP APT signing key |

Only public verification data belongs in the repository variables `UPDATE_PUBLIC_PEM`, `APT_PUBLIC_KEY` and `APT_FINGERPRINT`. Preserve the update keys across releases so installed clients continue to trust updates.

On macOS and Windows, the app checks the signed manifest and verifies the installer length, SHA-256 digest and Ed25519 signature before offering an update. Restarting rechecks the package. macOS uses Sparkle. Windows uses Werb Setup with a backup for rollback. The Windows installer has no Authenticode publisher signature.

The Debian packages register a flat APT source under `https://github.com/ieasybooks/faqieh-desktop/releases/` with suite `latest/download/`. APT checks the signed index with the bundled key and pins this archive to the `faqieh` package. Each index names the versioned packages under its own tag, so a cached index still points at the correct bytes after a new release. APT schedules updates independently of the app's offline mode. If Faqieh is open during an upgrade, it keeps its loaded interface until you quit and reopen it.

## How it starts

Werb launches bundled Ruby and WEBrick on a loopback port. A small shell extension reads a single-use form from the private profile. The app window exchanges it for a per-launch cookie. Ordinary browsers cannot open the library. The server fetches live pages from Faqieh over verified HTTPS and serves saved audio and local pages from the same window origin. The account cookie jar stays on this computer.

For local development set `FAQIEH_SITE` to your trusted HTTPS Faqieh development origin under `.localhost`. The default is `https://faqieh.com`. Development writes to `tmp/dev`. Packaged apps use Werb’s per-user data directory.

## Shared interface

The desktop build pins the rendered Arabic and English interface, compiled browser controls, icons, styles and six WOFF2 files under `public/ui`. The offline stylesheet uses local copies of Kitab, Noto, Gilroy and Thmanyah. Refresh from an approved export with `ruby packaging/ui.rb /path/to/export` and review the diff. Run `ruby packaging/ui.rb` to verify the file list and SHA-256 checksums. Before publishing a new pin, rebuild the export from a clean checkout of its source revision. Run `ruby packaging/ui.rb --compare /path/to/rebuild` to compare every file byte for byte. No Rails checkout is needed to build or run Faqieh Desktop.
