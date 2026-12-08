cask "mac-control-plugin-vpn-proxy" do
  version "2.0.4"
  sha256 "b6e183735d9d46b43ffa30d9784f855f3dc4231688378a04ababd5728b0bc0f8"

  url "https://github.com/cp-347/homebrew-tap/releases/download/vpn-proxy-#{version}/vpn-proxy-#{version}.zip"
  name "Proxy VPN"
  desc "Proxy local qui suit le VPN Cisco, installé et réglé depuis son onglet"
  homepage "https://github.com/cp-347/homebrew-tap"

  artifact "vpn-proxy.mcplugin",
           target: "#{Dir.home}/Library/Application Support/mac-control/Plugins/vpn-proxy.mcplugin"

  uninstall launchctl: "local.vpn-proxy"

  zap trash: [
    "~/.config/vpn-proxy",
    "~/.local/share/vpn-proxy",
    "~/Library/LaunchAgents/local.vpn-proxy.plist",
    "~/Library/Logs/vpn-proxy*.log",
  ]

  caveats <<~EOS
    Dans Mac Control, accepter le plugin « Proxy VPN », saisir le proxy d'entreprise
    dans son onglet puis cliquer sur « Installer ».
    La désinstallation laisse le bloc « vpn-proxy » de ~/.zshrc : le retirer à la main.
  EOS
end
