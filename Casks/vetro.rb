cask "vetro" do
  version "0.0.1"
  sha256 "1f64a4ab1f3300f5f421fb3856376a53d1f5d96361af2d6d20f7f5d435e7f44a"

  url "https://github.com/ziggy42/vetro/releases/download/v#{version}/Vetro-#{version}-arm64.zip"
  name "Vetro"
  desc "Lean ARM64 VM manager and CLI"
  homepage "https://github.com/ziggy42/vetro"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :tahoe
  depends_on arch: :arm64

  app "Vetro.app"
  binary "#{appdir}/Vetro.app/Contents/Helpers/vetro"

  zap trash: [
    "~/.vetro",
    "~/Library/Preferences/io.github.ziggy42.vetro.plist",
  ]

  caveats <<~EOS
    Vetro is ad-hoc signed (not notarized with a paid Apple Developer ID),
    so macOS may warn that it cannot be verified on first launch.

    Clear the quarantine attribute once before opening:

      xattr -dr com.apple.quarantine "#{appdir}/Vetro.app"

    Or open System Settings → Privacy & Security → Open Anyway.
  EOS
end
