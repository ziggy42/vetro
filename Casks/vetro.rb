cask "vetro" do
  version "0.0.1"
  sha256 "eae1390c1861d60b2e9913292323f2966502819a5450a1e9c6f62ae72e2e018d"

  url "https://github.com/ziggy42/vetro/releases/download/v#{version}/Vetro-#{version}-arm64.zip"
  name "Vetro"
  desc "Lean, security-first ARM64 Linux virtual machine manager and CLI"
  homepage "https://github.com/ziggy42/vetro"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :tahoe
  depends_on arch: :arm64

  app "Vetro.app"
  binary "#{appdir}/Vetro.app/Contents/Helpers/vetro"

  caveats <<~EOS
    Vetro is ad-hoc signed (not notarized with a paid Apple Developer ID),
    so macOS will show a misleading "'Vetro' is damaged" warning until you
    clear the quarantine attribute once:

      xattr -dr com.apple.quarantine "#{appdir}/Vetro.app"

    VM data is stored in ~/.vetro/ and is intentionally preserved on uninstall.
  EOS
end
