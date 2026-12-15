# Faqieh Desktop

[Werb](https://github.com/AdamMusa/werb) opens [Faqieh](https://faqieh.com/ar) in the system web view. The app can also download public audio and search timed transcripts offline. This development build needs a compatible Faqieh web deployment for desktop controls.

The window opens at 1280 × 800. You can resize it down to a content area of 1024 × 640.

## Run locally

Install Git, Ruby, Bundler, a C compiler, curl, tar and [Spinel](https://github.com/matz/spinel/tree/a93fdcb7cf574757f514d56adebaddfe9810648e). Set `SPINEL` to its executable. Linux builds need GTK 3 and WebKitGTK 4.1 headers. The versions used for testing are Ruby 4.0.10 and Bundler 4.0.20.

```sh
bundle install
bundle exec ruby test/all.rb
bundle exec ruby bin/dev
```

Development uses upstream Werb `main`. The lockfile pins the tested revision.

## Offline transcript search

Tests, development and packaging compile [sqlite-tokenizer-ar 0.1.16](https://github.com/yshalsager/sqlite-tokenizer-ar/tree/5061544cc29b1cc6aaade15239ca56b123bf433a) from a checksum-verified source download cached under `build/`. The installed app uses the bundled extension offline. Downloads search applies the upstream defaults to normalized transcript text. For example, «علم» finds «العلم». Common words such as «في» are dropped and different words such as «قرآن» and «قرون» can share a stem. Highlights show the matching words in the original text.

A writable library builds the Arabic index in batches from saved passages. The standard index remains available while that runs and on older builds. Changes made without the extension cause a rebuild on the next writable open with it. A read-only library uses whichever complete index is available. Both indexes are derived from the saved transcripts. Media titles and other catalog tabs keep their existing search. Find inside a single transcript continues to match parts of words as you type, including while indexing.

The [offline comparison tools](docs/arabic-search.md) measure both indexes on the same library and are excluded from installers.

## Build a package

Run on the target operating system and CPU architecture. Development and packaging use the same upstream Werb revision. Werb starts the local server and bundles Ruby with the app.

```sh
ruby packaging/build.rb
```

| System | Prerequisites | Output in `dist/` |
| --- | --- | --- |
| macOS (Apple Silicon or Intel) | Xcode Command Line Tools | Disk image (`.dmg`) |
| Windows (x64) | RubyInstaller x64, MSYS2 UCRT64 with Make and GCC, and WebView2 | Setup program (`.exe`) |
| Linux (AMD64 or ARM64) | GTK 3 and WebKitGTK 4.1 | Debian package (`.deb`) |

macOS and Windows builds compile a local-only FFmpeg executable with LAME for MP3 clips. The build script pins and checks both source archives, includes their licenses and prepares the corresponding source archive for distribution. Debian and Ubuntu use system FFmpeg, GStreamer and Zenity. Use `bash packaging/codecs.sh` to rebuild the helper.

Local builds use the version in `werb.rb`. Set `FAQIEH_VERSION` to override it. macOS apps use an ad hoc signature and lack notarization. Windows installers are unsigned.

## Release

Use [Conventional Commits](https://www.conventionalcommits.org/) for changes that should ship, such as `feat: add keyboard shortcuts` or `fix: restore the window size`. For squash merges, use that format in the PR title.

[Release Please](https://github.com/googleapis/release-please) keeps a release PR up to date on `main` with the version and changelog. The first release is `v0.0.1`. Each release increments the patch number, including releases with new features.

**Keep the release PR open until milestone acceptance is complete.** Merging it starts a tagged build. The workflow keeps the GitHub release in draft until the five packages pass verification, the signed feed and sources are attached, and GitHub Pages deploys the APT repository and stable installer links. Rerun failed jobs for the same tag in **Actions → Release**.

## Release configuration

Enable GitHub Pages with GitHub Actions as its source. Restrict the `desktop-release` environment to approved release tags. Use the same public keys throughout the release. Store private keys in environment secrets. Development builds use disposable test keys or leave app-managed updates disabled.

| Purpose | Environment variables in GitHub Actions | Environment secrets in GitHub Actions |
| --- | --- | --- |
| Whole-app updates and Sparkle | `UPDATE_PUBLIC_PEM` (Ed25519) | `UPDATE_PRIVATE_PEM` |
| APT | `APT_PUBLIC_KEY` (ASCII armor), `APT_FINGERPRINT` | `APT_PRIVATE_KEY` (dedicated signing key usable in batch mode) |
| Apple | `DEVELOPER_ID` (certificate identity), `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER` | `MAC_CERTIFICATE_BASE64` (PKCS#12), `MAC_CERTIFICATE_PASSWORD`, `APPLE_NOTARY_KEY` |

On macOS and Windows a background check uses the signed manifest from the latest release. An installer becomes available after its length, digest and Ed25519 signature match. Restarting rechecks the package. macOS uses Sparkle and Windows uses Werb Setup with a backup for rollback. On Debian and Ubuntu the release installer registers the repository at `https://ieasybooks.github.io/faqieh-desktop/apt` and limits it to Faqieh. APT schedules updates independently of manual offline mode.

Pull request builds keep their installers as GitHub Actions artifacts for seven days.

## How it starts

Werb launches bundled Ruby and WEBrick on a loopback port. A small shell extension reads a single-use form from the private profile. The app window exchanges it for a per-launch cookie. Ordinary browsers cannot open the library. The server fetches live pages from Faqieh over verified HTTPS and serves saved audio and local pages from the same window origin. The account cookie jar stays on this computer.

For local development set `FAQIEH_SITE` to your trusted HTTPS Faqieh development origin under `.localhost`. The default is `https://faqieh.com`. Development writes to `tmp/dev`. Packaged apps use Werb’s per-user data directory.

## Shared interface

The desktop build pins the rendered Arabic and English interface, compiled browser controls, icons, styles, Kitab and Noto fonts under `public/ui`. Refresh from an approved export with `ruby packaging/ui.rb /path/to/export` and review the diff. Run `ruby packaging/ui.rb` to verify the file list and SHA-256 checksums. Before publishing a new pin, rebuild the export from a clean checkout of its source revision. Run `ruby packaging/ui.rb --compare /path/to/rebuild` to compare every file byte for byte. No Rails checkout is needed to build or run Faqieh Desktop.
