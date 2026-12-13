cask "vetro" do
  version "0.0.2"
  sha256 "eec0d797b7b23692e8adc662286ebe04665c6745ee56781ab3aac0442b02fe03"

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
