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
| macOS | Xcode Command Line Tools | Disk image (`.dmg`) |
| Windows | RubyInstaller x64 and WebView2 | Setup program (`.exe`) |
| Linux | GTK 3 and WebKitGTK 4.1 | Debian package (`.deb`) |

The macOS build uses an ad hoc signature for local testing. Windows packaging is unverified.

## How it starts

Werb launches a bundled Ruby server on a temporary loopback port. The server redirects the window to `https://faqieh.com/ar`, where Faqieh handles navigation and sign-in. Users do not need Ruby installed.
