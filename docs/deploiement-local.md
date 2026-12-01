# Déploiement local — contrat d'exploitation du poste

Ce document est le contrat du **Déploiement local** : installer Athena sur un poste Linux
personnel, sans conteneur, avec systemd. Il est le miroir de `docs/deploiement.md` pour
l'Image Docker, qui reste le chemin du VPS.

La décision est fixée par l'ADR-0028. Les sections marquées « à remplir » appartiennent aux
tickets suivants ; elles sont laissées vides ici pour que ce document ne devine pas leur
contenu.

Cible v1 : Linux x86_64 avec systemd — Arch, Debian 13 et Ubuntu 24.04. Aucun support
d'aarch64 ni d'une distribution sans systemd.

---

## 1. Artefact de release

### Contenu

Une archive par version, `athena-linux-x86_64.tar.gz`. Sa racine est un unique répertoire
`athena/` :

```
athena/
  install.sh       # script d'installation (aussi publié comme asset séparé)
  VERSION          # version exacte passée au build ; jamais « latest »
  python/          # CPython 3.12 autonome (python-build-standalone)
                   #   python/bin/python3.12
  wheelhouse/      # le projet + toutes les dépendances, installables hors ligne
  models/          # cache Hugging Face préchauffé (all-MiniLM-L6-v2)
  web/dist/        # build de la SPA servi par la Console
  plugins/         # dossiers de plugins, non activés
  SHA256SUMS       # sommes des fichiers internes (pas du tarball)
```

L'archive est **autonome** : après son téléchargement, l'installation ne contacte ni PyPI, ni
Hugging Face, ni un dépôt Git. Elle ne demande sur l'hôte ni compilateur, ni Node, ni `git`,
ni `uv`. Le seul paquet de distribution requis est la bibliothèque PortAudio
(`libportaudio2` sur Debian/Ubuntu, `portaudio` sur Arch), parce que PyAudio charge
`libportaudio` à l'exécution.

Trois points sont figés dans l'archive :

- **PyAudio** est compilé à la construction dans l'image `manylinux_2_28`, contre la glibc de
  référence la plus ancienne supportée. Le wheel produit reste installable sur les glibc plus
  récentes d'Arch, Debian 13 et Ubuntu 24.04.
- **Torch est CPU seulement.** La pile CUDA du lock (`nvidia-*`, `cuda-*`, `triton`, près
  d'un gigaoctet) est retirée de la liste d'installation ; le wheel `torch==<version>+cpu`
  vient de l'index CPU de PyTorch, sans dépendances.
- **Le protobuf généré est dans le wheel `athena`**, avec `server`, `client`, `plugin_api` et
  `testkit`. Aucun `protoc` n'est requis sur l'hôte.

Les plugins sont présents mais **aucun n'est activé** ; leur activation reste une décision
d'exploitation, prise depuis la Console, et prend effet au redémarrage.

### Poids

Compter 400 à 500 Mo pour l'archive téléchargée et de l'ordre de 1,3 Go une fois le venv créé
et l'archive extraite. L'installateur vérifie l'espace disque avant toute écriture.

### Construction

La construction est réservée à la CI et aux mainteneurs ; elle n'est pas nécessaire pour
installer. Elle exige Docker avec BuildKit/buildx, un accès réseau et plusieurs centaines de
Mo de cache. Elle est longue (torch CPU, dépendances du lock, modèle) : elle ne tourne pas à
chaque PR.

```sh
# Archive + vérification dans un conteneur propre
make release-archive RELEASE_VERSION=0.2.0

# Équivalent direct
bash packaging/build-release.sh --version 0.2.0 --out dist
```

Le build produit `dist/athena-linux-x86_64.tar.gz`, `dist/install.sh` et
`dist/SHA256SUMS`. `--no-verify` saute la vérification en conteneur ; `make release-verify`
la relance sur une archive déjà construite. Le mode d'emploi mainteneur détaillé est
`packaging/README.md`.

La version inscrite dans `VERSION` est exactement celle passée à `--version`. Aucune archive
ne fige `latest` : `latest` est une convention d'URL de GitHub Releases, jamais un contenu.

### Publication

Un tag `v*` déclenche `.github/workflows/release.yml` : construction, vérification, puis
publication de trois assets à noms fixes sur le dépôt public qui héberge le code :

```
releases/download/<tag>/athena-linux-x86_64.tar.gz
releases/download/<tag>/install.sh
releases/download/<tag>/SHA256SUMS
```

Le workflow utilise le `GITHUB_TOKEN` fourni par GitHub (`permissions: contents: write`) ;
aucun secret de dépôt supplémentaire n'est nécessaire. Un `workflow_dispatch` avec une
version permet de reconstruire la même release. `latest` pointe vers la release marquée
comme telle par GitHub.

### Vérification SHA-256

`SHA256SUMS` publié à côté de l'archive contient la somme du tarball. L'installateur la
vérifie **avant toute extraction** ; quand l'archive est locale, il lit le `SHA256SUMS` de son
répertoire, et quand elle vient d'une URL, il télécharge le `SHA256SUMS` voisin.

```sh
# Vérification manuelle après téléchargement
sha256sum -c SHA256SUMS
```

À l'intérieur de l'archive, un second `SHA256SUMS` couvre les fichiers extraits (hors
lui-même). Il est vérifié par `packaging/verify-archive.sh`, pas par l'installateur, qui ne
fait confiance qu'au tarball publié.

### La limite du `curl | bash`

Un script qui arrive par un tube ne peut pas vérifier sa propre intégrité : le `bash` lit
déjà le contenu pendant qu'il s'exécute. La vérification SHA-256 porte donc sur **l'archive**,
pas sur `install.sh`.

La commande courte reste possible, mais la limite est assumée et documentée. Un utilisateur
qui veut vérifier l'installateur lui-même télécharge `install.sh` et `SHA256SUMS`, inspecte le
script, puis le lance localement avec `--archive` pointant sur l'archive vérifiée.

---

## 2. Chemins, Compte système et unités

### Chemins

Tout est sous trois racines, plus la configuration :

| Chemin | Rôle | Propriétaire / mode |
| --- | --- | --- |
| `/opt/athena/releases/<version>/` | programme d'une version : `python/`, `venv/`, `web/dist/`, `plugins/`, `bin/`, `VERSION` | `root:root`, lisible par le service |
| `/opt/athena/current` | lien symbolique vers la version active (bascule atomique) | `root:root` |
| `/opt/athena/models` | cache Hugging Face partagé entre versions (`HF_HOME`) | `root:root`, lisible |
| `/var/lib/athena` | état : bases `auth.db`, `athena_memory.db`, `settings.db`, `master.key`, `plugins.json` | `athena:athena`, `0750` |
| `/var/log/athena` | journaux, dont `server.log` | `athena:athena`, `0750` |
| `/var/cache/athena` | cache d'exécution (`XDG_CACHE_HOME`) | `athena:athena`, `0750` |
| `/etc/athena/athena.env` | variables d'orchestration | `root:athena`, `0640` |

`install.sh` crée ces répertoires avant d'écrire. L'archive est extraite et
vérifiée dans un répertoire temporaire ; rien du système n'est modifié avant
les pré-vérifications.

### Compte système

Un groupe et un compte système `athena` sont créés s'ils manquent :

```
groupe : athena
compte : athena (système, sans login)
home   : /var/lib/athena
shell  : /usr/sbin/nologin (ou /sbin/nologin)
```

Le programme appartient à `root:root` ; seul l'état appartient à `athena`. Un
plugin compromis ne peut donc pas réécrire le code, et le Serveur ne lit pas le
home de l'Utilisateur (`ProtectHome=yes`). La décision est l'ADR-0029.

### Unité système `athena.service`

Le template est `packaging/systemd/athena.service`, installé par `install.sh`
en `/etc/systemd/system/athena.service` (l'archive embarque le même contenu
dans le script). Le service :

- démarre après `network-online.target`, redémarre toujours (`Restart=always`,
  `RestartSec=5`) et borne les boucles (`StartLimitIntervalSec=60`,
  `StartLimitBurst=5`, `TimeoutStopSec=30`) ;
- tourne sous `User=athena`, `Group=athena`, `WorkingDirectory=/var/lib/athena`,
  avec `EnvironmentFile=/etc/athena/athena.env` ;
- ouvre `StateDirectory`, `LogsDirectory` et `CacheDirectory` sur les chemins
  d'état, et rien d'autre en écriture ;
- applique la sandbox : `ProtectSystem=strict`, `ProtectHome=yes`,
  `PrivateTmp=yes`, `PrivateDevices=yes`, `NoNewPrivileges=yes`,
  `ProtectKernelTunables`, `ProtectKernelModules`, `ProtectControlGroups`,
  `ProtectClock`, `ProtectHostname`, `RestrictSUIDSGID`, `RestrictRealtime`,
  `RestrictNamespaces`, `LockPersonality`,
  `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`,
  `SystemCallFilter=@system-service`, `UMask=0027`.

L'unité est activée par `systemctl enable athena.service` : le service remonte
seul au boot, sans commande.

### Variables d'orchestration

`/etc/athena/athena.env` ne contient **que** ce qui appartient à
l'orchestrateur. Les Réglages et les Secrets restent dans le magasin chiffré
(ADR-0025), éditables depuis la Console.

```
TZ=<détecté (/etc/timezone, sinon timedatectl, sinon UTC)>
WS_HOST=127.0.0.1
WS_PORT=8765
ATHENA_WEBHOOK_ENABLED=1
ATHENA_WEBHOOK_HOST=127.0.0.1
ATHENA_WEBHOOK_PORT=8766
ATHENA_CONSOLE_ENABLED=1
ATHENA_CONSOLE_HOST=127.0.0.1
ATHENA_CONSOLE_PORT=8767
ATHENA_CONSOLE_STATIC_DIR=/opt/athena/current/web/dist
ATHENA_PLUGINS_DIR=/opt/athena/current/plugins
ATHENA_PLUGINS_STATE=/var/lib/athena/plugins.json
ATHENA_AUTH_DB=/var/lib/athena/auth.db
ATHENA_MEMORY_DB=/var/lib/athena/athena_memory.db
ATHENA_SETTINGS_DB=/var/lib/athena/settings.db
ATHENA_MASTER_KEY_FILE=/var/lib/athena/master.key
ATHENA_LOG_DIR=/var/log/athena
ATHENA_RESTART_ON_APPLY=1
ATHENA_RESTART_COMMAND=systemctl restart athena
HF_HOME=/opt/athena/models
HF_HUB_OFFLINE=1
HOME=/var/lib/athena
XDG_CACHE_HOME=/var/cache/athena
PYTHONUNBUFFERED=1
PYTHONDONTWRITEBYTECODE=1
```

`WS_HOST` est forcé à `127.0.0.1` parce que le défaut du code est `0.0.0.0`.
Les trois Surfaces n'écoutent qu'en boucle locale ; ne les ouvrez au réseau
qu'en connaissance de cause.

### Premier démarrage

```sh
# Une seule commande, depuis une archive vérifiée
chmod +x install.sh
./install.sh --archive /chemin/athena-linux-x86_64.tar.gz
# ou une version publiée
./install.sh --version v0.2.0
```

Le script vérifie systemd, la distribution, le gestionnaire de paquets,
l'architecture x86_64, les ports 8765 à 8768 et l'espace disque **avant toute
écriture**, puis annonce chaque étape privilégiée. Il refuse d'être lancé en
root : relancez-le en utilisateur normal, il escalade par `sudo` étape par
étape.

À la fin, le service est `active`, `/healthz` répond `200`, la SPA est servie
et la Console attend sur `http://127.0.0.1:8767/`. Sans Compte, la Console
propose l'Installation : la clé maître y est affichée **une seule fois**, à
sauvegarder avec `settings.db`. Enregistrer la première clé Gemini active les
Surfaces à chaud, sans redémarrage (ADR-0026).

Le script est idempotent : relancer la même version vérifie la santé et ne
réinstalle rien ; l'état et les journaux sont conservés. Une nouvelle version
est extraite dans un nouveau répertoire, `current` bascule atomiquement, et la
version précédente reste sous `releases/` pour un retour arrière manuel.

### Sauvegarde

L'état tient dans **une seule arborescence** : `/var/lib/athena`. Les bases et
`master.key` doivent voyager ensemble ; sans la clé maître, les Secrets sont
illisibles (le serveur démarre quand même et demande de les resaisir).

```sh
sudo systemctl stop athena
sudo tar -C /var/lib -czf athena-state-$(date +%F).tar.gz athena
sudo systemctl start athena
```

Sauvegardez aussi `/etc/athena/athena.env` si vous l'avez personnalisé. Les
journaux (`/var/log/athena`) ne sont pas nécessaires à une restauration.

## 3. Modes d'Installation

> À remplir par #221 (mode Console) et #222 (`--headless`) : parcours navigateur, parcours
> terminal, clé maître affichée une fois, clé Gemini facultative, forge du Jeton client.

## 4. Client desktop

> À remplir par #220 : unité `athena-client.service`, fichier de couplage
> `~/.config/athena/client.json`, sandbox `ProtectHome=yes` + `BindPaths`, checklist
> PipeWire.

## 5. Cycle de vie

> À remplir par #223 : ré-run idempotent, mise à jour et bascule de `current`, `--uninstall`,
> `--purge`, sauvegarde de l'état et de `master.key`, codes de sortie.

## 6. Dépannage

Le service et ses journaux :

```sh
systemctl status athena
journalctl -u athena -f
curl -fsS http://127.0.0.1:8767/healthz
```

Le fichier `/var/log/athena/server.log` rejoue le flux de traces du serveur,
filtré par `LOG_LEVEL` (même contenu que `journalctl`, utile hors terminal).

**Le service ne démarre pas.** `journalctl -u athena -n 100` donne la cause.
Une configuration invalide fait sortir le processus ; les bornes
`StartLimit*` transforment la boucle en échec visible. Après correction,
`sudo systemctl restart athena`.

**Un port est déjà pris.** L'installeur refuse avant toute écriture si un
processus autre que `athena` tient 8765 à 8768 :

```sh
sudo ss -ltnp | grep -E ':876[5-8]'
```

Un re-run pendant que `athena` est actif est accepté (no-op).

**Espace disque insuffisant.** Compter 2 Gio libres avant extraction.
`df -h /opt /var` ; l'installation et l'état partagent souvent le même système
de fichiers, il n'est alors vérifié qu'une fois.

**La SPA ne s'affiche pas.** Vérifier que `/opt/athena/current/web/dist/index.html`
existe et que `ATHENA_CONSOLE_STATIC_DIR` pointe dessus, puis redémarrer.

**Secrets illisibles.** `master.key` a été perdue ou `settings.db` restauré
sans elle : la Console expose `secrets_unreadable` et demande de resaisir les
Secrets. Rien n'est réinitialisé en silence.

**Réinitialiser sans perdre l'état.** `sudo systemctl restart athena` ; pour
changer de version, relancer `install.sh --version <tag>` (la bascule de
`current` est atomique et conserve l'ancienne version).

**Retour arrière manuel.** `sudo ln -sfn /opt/athena/releases/<ancienne>
/opt/athena/current.tmp && sudo mv -Tf /opt/athena/current.tmp
/opt/athena/current`, puis `sudo systemctl restart athena`.
