cask "hyprmac@beta" do
  version "0.30.0-beta.5"
  sha256 "d1ccf8bba0fdb0e5b07504c9d46e1e6667afbec5fc56a83895c089b7a30af32a"

  url "https://github.com/zacharytgray/HyprMac/releases/download/v#{version}/HyprMac.dmg"
  name "HyprMac"
  desc "Tiling window manager for macOS inspired by Hyprland"
  homepage "https://hyprmac.app"

  auto_updates true
  conflicts_with cask: "hyprmac"
  depends_on macos: :ventura

  app "HyprMac.app"

  zap trash: [
    "~/Library/Application Support/HyprMac",
  ]

  caveats <<~EOS
    HyprMac requires Accessibility permission.
    Grant it in System Settings → Privacy & Security → Accessibility.
  EOS
end
