# Faqieh Desktop

A macOS app that shows the Faqieh splash screen and opens [faqieh.com/ar](https://faqieh.com/ar) in WebKit. It requires an internet connection.

Werb starts the bundled Ruby server on a temporary loopback port. The server redirects the window to Faqieh, so the live site handles navigation and sign-in.

## Build on Apple Silicon

The preview was built with Ruby 4.0.10, Bundler 4.0.20 and Xcode command line tools. Run these commands from the repository root. The pinned Werb revision includes support for `app.bundle`.

```sh
werb="$(mktemp -d)"
revision=37ada6b9997b9b3726d3764e5c53b535471f2012
curl -fsSL "https://codeload.github.com/AdamMusa/werb/tar.gz/$revision" -o "$werb/source.tar.gz"
tar -xzf "$werb/source.tar.gz" --strip-components=1 -C "$werb"
ruby "$werb/exe/werb" dist macos --dmg
```

Open `dist/Faqieh-0.1.0-macos-arm64.dmg` and drag Faqieh into Applications. This local preview uses an ad hoc signature and has no Apple notarization.
