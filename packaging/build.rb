# Run outside the app bundle so Werb can install the app's own Gemfile into the package.
require "rbconfig"

Dir.chdir(File.expand_path("..", __dir__))
ENV["BUNDLE_GEMFILE"] = File.expand_path("Gemfile", __dir__)
bundle = [RbConfig.ruby, "-S", "bundle"]
system(*bundle, "install", exception: true)
exec(*bundle, "exec", "werb", "dist")
