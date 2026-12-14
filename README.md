# Faqieh Desktop

[Werb](https://github.com/AdamMusa/werb) opens [Faqieh](https://faqieh.com/ar) in the system web view. The app shows a splash screen while the site loads and requires an internet connection.

## Run locally

Install Git, Ruby and Bundler. The versions used for testing are Ruby 4.0.10 and Bundler 4.0.20.

```sh
bundle install
bundle exec werb dev
```

Bundler installs Werb from its `bundle` branch for development and packaging. The lockfile pins the exact revision.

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

Local builds default to `0.0.1`. Set `FAQIEH_VERSION` to override the version. macOS apps use an ad hoc signature and lack notarization. Windows installers are unsigned.

## Release

Pull requests build all five installers and keep them as GitHub Actions artifacts for seven days.

To publish, open [Actions → Release](https://github.com/ieasybooks/faqieh-desktop/actions/workflows/release.yml), choose **Run workflow** and select `main`. The workflow starts at `v0.0.1` and increments the highest published `v0.0.x` patch number. After all five builds succeed, it tags the commit it built and attaches the installers to one GitHub release.

## How it starts

Werb launches a bundled Ruby server on a temporary loopback port. The server redirects the window to `https://faqieh.com/ar`, where Faqieh handles navigation and sign-in. Users do not need Ruby installed.
