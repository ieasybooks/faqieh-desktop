# Faqieh Desktop

[Werb](https://github.com/AdamMusa/werb) opens [Faqieh](https://faqieh.com/ar) in the system web view. The app shows a splash screen while the site loads and requires an internet connection.

The window opens at 1280 × 800. You can resize it down to a content area of 1024 × 640.

## Run locally

Install Git, Ruby and Bundler. The versions used for testing are Ruby 4.0.10 and Bundler 4.0.20.

```sh
bundle install
bundle exec werb dev
```

The lockfile pins a [Werb fork](https://github.com/AliOsm/werb/tree/faqieh-bundle) that combines upstream `main` with `app.bundle` and rebuilt desktop runtimes that enforce the minimum window size.

## Build a package

Run the following command on the target operating system and CPU architecture.

```sh
bundle exec werb dist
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

Werb launches a bundled Ruby server on a temporary loopback port. The server redirects the window to `https://faqieh.com/ar`, where Faqieh handles navigation and sign-in. Users do not need Ruby installed.
