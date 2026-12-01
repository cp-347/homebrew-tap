# homebrew-tap

Casks Homebrew de cp-347.

## Proxy VPN (plugin Mac Control)

Un proxy local (`127.0.0.1:3128`) qui suit le VPN Cisco : il passe par le proxy d'entreprise quand celui-ci
répond, en direct sinon. Les outils en ligne de commande (Claude Code, Codex, npm, git…) gardent le réseau
quand le VPN bascule, sans être relancés.

### Installer

Prérequis : [Mac Control](https://github.com/LaButteRonde/homebrew-mac-control) et les Command Line Tools
d'Apple (`xcode-select --install`, pour `python3`).

```sh
brew tap cp-347/tap && brew trust cp-347/tap
brew install --cask mac-control-plugin-vpn-proxy
```

Homebrew refuse les taps tiers tant qu'ils ne sont pas approuvés : c'est le rôle de `brew trust`.

Puis dans Mac Control :

1. accepter le plugin « Proxy VPN » ;
2. dans son onglet, saisir le **proxy d'entreprise** (`hôte:port`) et, si besoin, les domaines internes
   qui ne doivent pas passer par le proxy ;
3. cliquer sur **Installer**, puis ouvrir un nouveau terminal.

Aucun mot de passe administrateur : tout est installé pour l'utilisateur (LaunchAgent, bloc dans `~/.zshrc`).

### Réglages

Modifiables dans l'onglet (bouton **Appliquer**), enregistrés dans `~/.config/vpn-proxy/settings` :

| Réglage | Défaut |
|---|---|
| Proxy d'entreprise | aucun (obligatoire) |
| Sans proxy | `localhost,127.0.0.1,::1,0.0.0.0,.local` |
| Adresse de test | `https://www.apple.com` |
| Port local | `3128` |

Le script `vpn-proxy.sh`, livré dans le plugin, s'utilise aussi seul :

```sh
VPN_PROXY_UPSTREAM=proxy.exemple.com:8080 ./vpn-proxy.sh install
./vpn-proxy.sh status
./vpn-proxy.sh help
```

### Désinstaller

```sh
brew uninstall --zap --cask mac-control-plugin-vpn-proxy
```

puis retirer le bloc `# >>> vpn-proxy >>>` de `~/.zshrc`.
