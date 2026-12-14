# Faqieh Desktop

[Werb](https://github.com/AdamMusa/werb) opens [Faqieh](https://faqieh.com/ar) in the system web view. The app can also download public audio and search timed transcripts offline. This development build needs a compatible Faqieh web deployment for desktop controls.

The window opens at 1280 × 800. You can resize it down to a content area of 1024 × 640.

## Run locally

Install Git, Ruby, Bundler and [Spinel](https://github.com/matz/spinel/tree/a93fdcb7cf574757f514d56adebaddfe9810648e). Set `SPINEL` to its executable. Linux builds need GTK 3 and WebKitGTK 4.1 headers. The versions used for testing are Ruby 4.0.10 and Bundler 4.0.20.

```sh
bundle install
bundle exec ruby test/all.rb
bundle exec ruby bin/dev
```

Development uses upstream Werb `main`. The lockfile pins the tested revision.

## Build a package

Run on the target operating system and CPU architecture. Upstream Werb supports `app.server` for development. Until its `app.bundle` work lands on main, the packaging Gemfile pins the [combined build](https://github.com/AliOsm/werb/tree/3a3e1d189ba2c11a9e50a008ec308d680b3bb7f3) with Ruby bundling and minimum window sizes.

```sh
ruby packaging/build.rb
```

| System | Prerequisites | Output in `dist/` |
| --- | --- | --- |
| macOS (Apple Silicon or Intel) | Xcode Command Line Tools | Disk image (`.dmg`) |
| Windows (x64) | RubyInstaller x64 and WebView2 | Setup program (`.exe`) |
| Linux (AMD64 or ARM64) | GTK 3 and WebKitGTK 4.1 | Debian package (`.deb`) |

Local builds use the version in `werb.rb`. Set `FAQIEH_VERSION` to override it. macOS apps use an ad hoc signature and lack notarization. Windows installers are unsigned.

## Release

Use [Conventional Commits](https://www.conventionalcommits.org/) for changes that should ship, such as `feat: add keyboard shortcuts` or `fix: restore the window size`. For squash merges, use that format in the PR title.

[Release Please](https://github.com/googleapis/release-please) keeps a release PR up to date on `main` with the version and changelog. The first release is `v0.0.1`. Each release increments the patch number, including releases with new features.

**Merge the release PR to ship.** GitHub Actions builds all five installers from the tag and publishes the draft release once all five are attached. If a build or upload fails, rerun the failed jobs in **Actions → Release** for the same tag.

Pull request builds keep their installers as GitHub Actions artifacts for seven days.

## How it starts

Werb launches bundled Ruby and WEBrick on a loopback port. A small shell extension reads a single-use form from the private profile. The app window exchanges it for a per-launch cookie. Ordinary browsers cannot open the library. The server fetches live pages from Faqieh over verified HTTPS and serves saved audio and local pages from the same window origin. The account cookie jar stays on this computer.

For local development set `FAQIEH_SITE` to your trusted HTTPS Faqieh development origin under `.localhost`. The default is `https://faqieh.com`. Development writes to `tmp/dev`. Packaged apps use Werb’s per-user data directory.

## Shared interface

The desktop build pins the rendered Arabic and English shell, icons, styles and Noto fonts under `public/ui`. Refresh from an approved export with `ruby packaging/ui.rb /path/to/export` and review the diff. Run `ruby packaging/ui.rb` to verify the file list and SHA-256 checksums. No Rails checkout is needed to build or run Faqieh Desktop.
