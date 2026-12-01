cask "mac-control-plugin-vpn-proxy" do
  version "2.0.0"
  sha256 "daca3924d895d6da86c9e398ab0c427b9c1a1fc12d4e011f40bef6845f76825a"

  url "https://github.com/cp-347/homebrew-tap/releases/download/vpn-proxy-#{version}/vpn-proxy-#{version}.zip"
  name "Proxy VPN"
  desc "Proxy local qui suit le VPN Cisco, à installer et régler depuis Mac Control"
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
