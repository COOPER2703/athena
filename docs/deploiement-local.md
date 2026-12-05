# Déploiement local — contrat d'exploitation du poste

Ce document est le contrat du **Déploiement local** : installer Athena sur un poste Linux
personnel, sans conteneur, avec systemd. Il est le miroir de `docs/deploiement.md` pour
l'Image Docker, qui reste le chemin du VPS.

La décision est fixée par l'ADR-0028. Les sections sont remplies par les tickets #218 à
#223 ; la matrice Arch et les déclencheurs CI du harnais relèvent de #224.

Cible v1 : Linux x86_64 avec systemd — Arch, Debian 13 et Ubuntu 24.04. Aucun support
d'aarch64 ni d'une distribution sans systemd.

---

## 1. Artefact de release

### Contenu

Une archive par version, `athena-linux-x86_64.tar.gz`. Sa racine est un unique répertoire
`athena/` :

```
athena/
  install.sh       # script d'installation (aussi publié comme artefact séparé)
  VERSION          # version exacte passée au build ; jamais « latest »
  python/          # CPython 3.12 autonome (python-build-standalone)
                   #   python/bin/python3.12
  wheelhouse/      # le projet + toutes les dépendances, installables hors ligne
  models/          # cache Hugging Face préchauffé (all-MiniLM-L6-v2)
  web/dist/        # build de la SPA servi par la Console
  plugins/         # dossiers de plugins, non activés
  SHA256SUMS       # sommes des fichiers internes (pas du tarball)
```

L'archive est **autonome pour Python, la SPA et le modèle** : après son téléchargement,
l'installation ne contacte ni PyPI, ni Hugging Face, ni un dépôt Git, et ne demande sur
l'hôte ni compilateur, ni Node, ni `git`, ni `uv`. Elle n'est pas « entièrement hors ligne »
pour autant : avant l'archive, l'installateur installe des paquets du **dépôt de la
distribution**, ce qui exige un accès à ce dépôt (`apt-get update` sur Debian/Ubuntu) :

- **PortAudio** (`libportaudio2` sur Debian/Ubuntu, `portaudio` sur Arch), parce que PyAudio
  charge `libportaudio` à l'exécution ;
- **`ca-certificates`** sur Debian/Ubuntu, pour que les appels TLS (Gemini, plugins) aient
  une ancre de confiance ;
- **`tzdata`**, pour que le fuseau détecté et écrit dans `TZ` soit réellement résolu.

Sur Arch, `ca-certificates` fait partie de `base` ; `install_packages` y installe `portaudio`
et `tzdata`.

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
publication de trois artefacts à noms fixes sur le dépôt public qui héberge le code
(GitHub Releases appelle ces fichiers des *assets*) :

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

La commande unique, telle que la publie le workflow de release (l'artefact
`install.sh` accompagne l'archive) :

```sh
curl -fsSL https://github.com/COOPER2703/athena/releases/latest/download/install.sh \
  | bash
```

Une version précise ou une archive locale :

```sh
# Version publiée
curl -fsSL https://github.com/COOPER2703/athena/releases/latest/download/install.sh \
  | bash -s -- --version v0.2.0

# Archive déjà téléchargée et vérifiée
curl -fsSL https://github.com/COOPER2703/athena/releases/latest/download/install.sh \
  | bash -s -- --archive /chemin/athena-linux-x86_64.tar.gz
```

Le script peut aussi être téléchargé puis lancé directement (`chmod +x
install.sh; ./install.sh …`). Dans tous les cas, les invites sont lues sur
`/dev/tty` : le tube ne sert qu'à transporter le script, et l'installation
reste interactive. Un `curl … | bash` ne peut pas vérifier sa propre intégrité
(section 1) ; c'est l'archive qui est contrôlée par `SHA256SUMS`.

Le script vérifie systemd, la distribution, le gestionnaire de paquets,
l'architecture x86_64, les ports 8765 à 8768 et l'espace disque **avant toute
écriture**, puis annonce chaque étape privilégiée. Il refuse d'être lancé en
root : relancez-le en utilisateur normal, il escalade par `sudo` étape par
étape. Sans terminal de contrôle, le menu initial **refuse** au lieu de choisir
un défaut.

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

## 3. Mode Console (défaut)

Sans `--headless`, `install.sh` guide l'Installation dans le navigateur. Une
fois le service sain (`/healthz` répond `200`) et la SPA vérifiée, il :

1. ouvre la Console sur `http://localhost:8767/` via `xdg-open`, sinon
   `$BROWSER`, sinon affiche l'URL — l'ouverture ne bloque jamais le script ;
2. interroge `GET /api/session` toutes les 2 s jusqu'à
   `installation_complete: true` ;
3. rend aussi la main sur une **Entrée** lue sur `/dev/tty` ;
4. après **30 minutes**, annonce que l'Installation est incomplète (clé Gemini
   manquante), laisse le service actif et sort en **code 3** ;
5. **après l'attente seulement**, installe le client desktop s'il a été choisi
   et n'est pas déjà présent — un re-run répare ainsi un client manquant sans
   retarder l'ouverture de la Console — puis ouvre `http://127.0.0.1:8768/` et
   rappelle qu'un Jeton se crée dans **Console → Réglages → Jetons d'accès**,
   avant de se coller dans la page locale ;
6. affiche le récapitulatif et sort en **code 0** (Installation complète ou
   explicitement passée).

Une Installation déjà complète ne fait pas attendre : la Console est ouverte,
puis le script enchaîne immédiatement sur le client retenu et le
récapitulatif. Un re-run sur la même version traverse le même mode Console
après le no-op serveur : ouvrir la Console n'installe ni ne modifie rien.

`Ctrl-C` à tout moment — y compris pendant l'attente de santé ou l'attente de
l'Installation — annonce que les services déjà installés **restent actifs** et
sort en **code 130**. Rien n'est désinstallé ; relancer l'installateur reprend
là où l'état du système en est.

Deux variables d'environnement réduisent les durées pour les tests
automatisés ; les valeurs par défaut sont le contrat :

| Variable | Défaut | Effet |
| --- | --- | --- |
| `ATHENA_CONSOLE_TIMEOUT_SECONDS` | `1800` | délai maximal d'attente de `installation_complete`. |
| `ATHENA_CONSOLE_POLL_SECONDS` | `2` | intervalle entre deux lectures de `/api/session`. |

Le mode `--headless` (tout au terminal, sans navigateur, clé maître affichée
une fois et Jeton client forgé) est décrit à la section suivante.

## 4. Installation `--headless`

Avec `--headless`, aucune page n'est ouverte : toutes les étapes de
l'Installation applicative se font au terminal. Le menu **Serveur seul /
Serveur + client desktop** est posé avant, comme dans tout parcours, et reste
la seule façon de choisir le client : il n'existe ni `--yes`, ni secret fourni
par l'environnement.

```sh
./install.sh --headless --archive /chemin/athena-linux-x86_64.tar.gz
```

L'installateur est un vrai client de l'API de la Console. Il garde son Ticket
dans un **cookie jar temporaire** (`0600`, dans son répertoire de travail,
supprimé à la sortie), envoie `Origin: http://127.0.0.1:8767` sur chaque
requête mutante, et passe les corps JSON par fichier (`--data-binary @fichier`)
pour qu'aucun mot de passe ni clé n'apparaisse en argument de commande.

### Instance neuve (`setup_required: true`)

1. **Nom d'utilisateur** — demandé sur `/dev/tty`, redemandé s'il est vide.
2. **Mot de passe** — la longueur minimale est lue dans `GET /api/session`
   (`password_min_length`, `12` par défaut). La saisie est faite deux fois
   avec `read -s` sur `/dev/tty` ; l'installateur boucle tant que le mot de
   passe est trop court ou que les deux saisies diffèrent. Il n'est jamais
   affiché ni journalisé.
3. **Création du Compte** — `POST /api/setup`. Un `409 already_installed`
   inattendu (un autre processus a revendiqué l'instance) bascule sur le
   parcours de connexion ci-dessous au lieu d'échouer.
4. **Clé maître** — si la réponse porte `master_key`, elle est affichée **une
   seule fois** sur `/dev/tty`, puis l'installateur attend **Entrée** pour
   confirmer qu'elle a été sauvegardée. Elle n'est jamais écrite dans le home,
   dans un journal ni dans le récapitulatif : sa seule copie serveur est
   `${STATE_DIR}/master.key`, à sauvegarder avec `settings.db`.
5. **Clé Gemini (facultative)** — **Entrée** passe l'étape. Sinon la clé est
   envoyée à `PUT /api/secrets/GEMINI_API_KEY` : le Serveur la valide par un
   vrai appel `count_tokens` avant de l'enregistrer. Un `400` affiche un
   message clair, ne bloque pas le reste du parcours, laisse l'Installation
   incomplète et se traduit par le **code de sortie 3**.

### Instance existante (`setup_required: false`)

L'installateur demande le nom d'utilisateur et le mot de passe, puis
`POST /api/login`, avec **au plus trois tentatives**. Un `401` affiche
« identifiants incorrects (tentative n/3) » ; un `429` annonce le blocage
temporaire et arrête les tentatives. Aucun `409 already_installed` n'est
possible sur ce chemin : un Compte existe déjà.

### Client desktop retenu (menu 2)

Quand le client a été choisi, l'installateur :

1. installe le lanceur, l'unité `systemd --user` et l'active (section 5) ;
2. lit `GET /api/tokens`, révoque par `DELETE /api/tokens/{id}` un Jeton
   existant nommé **`athena-local-client`**, puis crée un Jeton neuf avec
   `POST /api/tokens` (`kind: "client"`) ;
3. n'affiche **jamais** le secret : il écrit `~/.config/athena/client.json`
   (dossier `0700`, fichier `0600`) avec `server_url` (`ws://127.0.0.1:8765`)
   et `access_token`, par remplacement atomique ;
4. s'il y a une session graphique, démarre `athena-client.service` et attend
   `GET http://127.0.0.1:8768/api/state` avec `"connection": "connected"`
   pendant **60 secondes** (`ATHENA_HEADLESS_CLIENT_TIMEOUT_SECONDS` réduit le
   délai pour les tests). Un échec n'est pas fatal : l'unité reste installée et
   redémarre, mais le parcours sort en **code 3** ;
5. sans session graphique, l'unité reste installée et activée, avec le message
   « elle démarrera à la prochaine ouverture de session ». Ce n'est pas un
   échec.

Un re-run en `--headless` sur une instance existante se connecte, révoque et
reforge le Jeton stable, puis réécrit le fichier de couplage : le nom ne
s'accumule pas, et un Jeton périmé est remplacé.

### Codes de sortie

| Code | Sens en `--headless` |
| --- | --- |
| `0` | Installation complète : Compte créé ou connexion réussie, `installation_complete` vrai (clé Gemini fournie ou déjà effective), client couplé s'il était retenu. |
| `3` | Service sain mais Installation incomplète : clé Gemini refusée, passée ou absente, ou client non connecté. La Console et le récapitulatif indiquent quoi reprendre. |
| `2` | Échec d'installation (archive, venv, unité, démarrage, `curl` absent). |
| `1` | Pré-vérification refusée, avant toute écriture. |
| `130` | Interruption Ctrl-C ; les services restent actifs. |

Le parcours `--headless` ne passe jamais par le mode Console : aucun
navigateur n'est ouvert et aucune attente de 30 minutes n'a lieu.

## 5. Client desktop

Le menu initial de `install.sh` propose **avant toute écriture** :

```
  1) Serveur seul
  2) Serveur + client desktop de cette machine
```

La réponse est lue sur `/dev/tty`, validée, et vide vaut `1`. Un mode non
interactif est interdit en v1 : sans terminal de contrôle (tube, CI), le menu
**refuse** (code 1, « aucune installation n'a été modifiée ») au lieu de choisir
un défaut silencieux. Le client ne s'installe jamais sans un choix explicite.
Le choix conditionne réellement ce qui est installé ; relancer l'installateur
avec `2` ajoute ou répare le client sans réinstaller le Serveur.

### Unité `systemd --user` `athena-client.service`

Le template est `packaging/systemd/athena-client.service`, écrit par
l'installateur dans `~/.config/systemd/user/athena-client.service` (le heredoc
du script et le template publié sont comparés par les tests). L'unité :

- est liée à la session graphique : `PartOf=`, `After=` et
  `WantedBy=graphical-session.target` ; elle démarre à l'ouverture de session
  et s'arrête à la déconnexion ;
- redémarre toujours (`Restart=always`, `RestartSec=2`) ;
- exécute `/opt/athena/current/bin/athena-client`, un lanceur qui fait
  `exec /opt/athena/current/venv/bin/python -m client` — le même venv que le
  Serveur, une seule copie des dépendances ;
- fixe `ATHENA_CLIENT_CONFIG=%h/.config/athena/client.json` et **pas** l'URL ni
  le Jeton par environnement : le fichier de couplage reste la source, sinon la
  page ne pourrait plus les corriger ;
- applique la sandbox : `ProtectSystem=strict`, `ProtectHome=yes`,
  `PrivateTmp=yes`, `NoNewPrivileges=yes`, `RestrictNamespaces=yes`,
  `LockPersonality=yes`, `RestrictAddressFamilies=AF_UNIX AF_INET`,
  `SystemCallFilter=@system-service`, `UMask=0077`.

`ProtectHome=yes` masque tout le home ; deux directives percent un seul trou
en lecture-écriture pour le couplage :

```
BindPaths=-%h/.config/athena
ReadWritePaths=-%h/.config/athena
```

Le préfixe `-` rend le chemin optionnel : si `~/.config/athena` a été supprimé,
l'unité démarre quand même et la page de couplage reste disponible (elle recrée
le dossier à l'écriture).

Le client n'a **pas** `PrivateDevices=yes` : il a besoin du micro et de
PipeWire. Il tourne sous l'Utilisateur, jamais sous le Compte système `athena`
(ADR-0029).

### Démarrage selon la session

L'installateur détecte une session graphique avec `XDG_RUNTIME_DIR`,
`WAYLAND_DISPLAY` ou `DISPLAY`, et un gestionnaire `systemctl --user` qui
répond (`is-system-running` vaut `running` ou `degraded`).

- **Session présente** : l'unité est activée puis démarrée ; l'installateur
  attend `http://127.0.0.1:8768/api/state` et signale l'absence de Jeton.
- **Aucune session** (SSH, terminal seul, CI) : l'unité est installée et
  **activée mais pas démarrée**, avec le message « elle démarrera à la prochaine
  ouverture de session ». Si `systemctl --user` n'est pas joignable,
  l'activation se fait par le lien symbolique équivalent dans
  `graphical-session.target.wants` : l'unité reste `enabled`.

Commandes utiles :

```sh
systemctl --user status athena-client
journalctl --user -u athena-client -f
systemctl --user restart athena-client
```

### Fichier de couplage

`~/.config/athena/client.json`, dossier `0700`, fichier `0600`. En mode Console,
il ne contient que l'URL :

```json
{
  "server_url": "ws://127.0.0.1:8765"
}
```

Aucun Jeton : il se crée dans **Console → Réglages → Jetons d'accès**, puis se
colle dans la page locale `http://127.0.0.1:8768/`. En `--headless`, l'installateur
écrit l'URL **et** le Jeton (section 4). Un fichier déjà présent est conservé par
un re-run en mode Console : l'installateur n'efface pas un Jeton déjà collé.

La page locale répond **même sans Jeton** et même si le Serveur est
injoignable : elle affiche l'état du micro, de la Veille et de la connexion, et
permet de corriger une URL ou un Jeton sans redémarrer le processus.

### Sans micro

L'installateur ne refuse jamais l'installation faute de micro. Il vérifie
`/dev/snd` et un serveur audio (`pactl info` ou `wpctl status`) ; si l'un
manque, il avertit :

> aucun micro utilisable détecté : la Veille sera indisponible ; le push-to-talk
> et la page de couplage restent utilisables.

Le client démarre quand même : la page reste vivante et le push-to-talk (Entrée
sur stdin) n'est proposé que lorsque le client tourne dans un terminal ; sous
l'unité, la Veille et la page sont les chemins normaux.

### Checklist manuelle PipeWire

Aucun conteneur n'a de session PipeWire : l'automatisation ne couvre ni le
micro réel, ni la Veille, ni le couplage audio. À faire une fois sur le poste
(Omarchy/Arch, ou un bureau Debian/Ubuntu avec PipeWire) :

- [ ] **Micro visible** — `wpctl status` (ou `pactl info` puis `pactl
      list short sources`) liste une source d'entrée. Brancher/débrancher un
      casque met l'état à jour.
- [ ] **Page et absence de Jeton** — `curl -fsS
      http://127.0.0.1:8768/api/state` répond et `token_configured` vaut
      `false` tant qu'aucun Jeton n'est collé ; après collage, il vaut `true`
      et le Jeton n'apparaît jamais dans la réponse.
- [ ] **Connexion** — après avoir collé un Jeton client valide, la page passe
      à `connected` ; un Jeton refusé laisse la page vivante avec un message
      lisible et se corrige sans redémarrer le processus.
- [ ] **Veille** — dire « Athena » déclenche une Session ; l'état `wake_word`
      de la page est `ready`. Sans micro, il est `unavailable` et la page
      l'explique.
- [ ] **Push-to-talk (terminal)** — lancer le client à la main
      (`/opt/athena/current/bin/athena-client`) dans un terminal, puis Entrée :
      une Session démarre (ou un barge-in si une Session est active).
- [ ] **Sandbox** — `systemd-analyze security --user athena-client` montre les
      restrictions ; `cat /proc/$(pgrep -u "$USER" -f 'python -m
      client')/status` tourne sous l'Utilisateur, et `ProtectHome=yes` masque
      le home sauf `~/.config/athena`.
- [ ] **Persistance** — se déconnecter/reconnecter : l'unité redémarre avec
      `graphical-session.target` ; `loginctl show-user "$USER" -p Linger`
      n'est pas nécessaire au client (il suit la session graphique).

### Limites assumées

- Le client agit avec les droits de l'Utilisateur : la sandbox limite les
  chemins et les appels système, pas l'intention. Un futur Tool client passera
  par une **Capacité client** nommée, jamais par un shell libre (ADR-0030).
- L'automatisation d'installation ne couvre pas PipeWire : la checklist
  ci-dessus est la preuve manuelle.
- La sandbox du client s'appuie sur les espaces de noms utilisateur non
  privilégiés de `systemd --user`. Une distribution ou une politique AppArmor
  qui les interdit doit les autoriser pour le gestionnaire utilisateur, sinon
  l'unité échoue au démarrage (`Failed to set up mount namespacing`) et
  redémarre ; `journalctl --user -u athena-client` le dit.
- Un client sur une autre machine que le Serveur reste hors périmètre : l'URL
  par défaut est `ws://127.0.0.1:8765`.

## 6. Cycle de vie

Athena ne se met jamais à jour tout seul. Le cycle de vie tient dans trois gestes :
relancer `install.sh` pour mettre à jour, `--uninstall` pour retirer le programme en
conservant les données, `--purge` pour tout effacer après une confirmation explicite.

### Mise à jour

Une nouvelle `--version` (ou une autre archive `--archive`) installe la version dans
`/opt/athena/releases/<version>/`, puis bascule le lien `/opt/athena/current` vers elle :

```sh
curl -fsSL https://github.com/COOPER2703/athena/releases/latest/download/install.sh \
  | bash -s -- --version v0.2.0
```

- la copie se fait dans un répertoire de staging, le `venv` et le wheelhouse sont
  installés dans `releases/<version>`, puis `/opt/athena/current` bascule atomiquement
  (`ln` temporaire + `mv -Tf`) : un échec avant la bascule laisse l'ancienne version
  active et intacte, et une version identique déjà présente est mise de côté puis
  restaurée si le `venv` échoue ;
- `systemctl daemon-reload` puis `systemctl restart athena` chargent la nouvelle version ;
- l'**ancienne version reste dans `releases/`** pour un retour manuel ;
- `/var/lib/athena` (bases, `master.key`, `plugins.json`), `/var/log/athena`, le Compte
  système et `/etc/athena/athena.env` ne bougent pas : aucune nouvelle Installation
  applicative n'est demandée ;
- relancer avec la **même version active** est un no-op : le script vérifie la santé,
  répare le client manquant et s'arrête sans réextraire l'archive.

`/opt/athena/models` est partagé entre versions : le cache d'embedding n'est copié qu'une
fois.

### Retour arrière manuel

L'ancienne version est conservée. Pour revenir en arrière :

```sh
sudo ln -sfn /opt/athena/releases/<ancienne-version> /opt/athena/current.tmp
sudo mv -Tf /opt/athena/current.tmp /opt/athena/current
sudo systemctl restart athena
```

Un `install.sh --version <ancienne-version>` refait la même bascule de façon guidée.

### Désinstallation `--uninstall`

```sh
curl -fsSL https://github.com/COOPER2703/athena/releases/latest/download/install.sh \
  | bash -s -- --uninstall
```

`--uninstall` s'exécute **avant** les pré-vérifications de distribution, de ports et
d'espace disque : une machine déjà démontée peut encore être nettoyée. Chaque étape
privilégiée est annoncée ; la commande est idempotente.

Elle arrête et désactive `athena.service` (s'il existe) et `athena-client.service` dans le
gestionnaire `systemd --user` de l'utilisateur courant, retire
`/etc/systemd/system/athena.service` (et ses drop-ins), `~/.config/systemd/user/athena-client.service`
(et son lien `.wants`), `/opt/athena` (toutes les releases, modèles compris), `/etc/athena`
et `/var/cache/athena`, puis recharge systemd.

**Conservé volontairement :**

| Élément | Raison |
| --- | --- |
| `/var/lib/athena` | bases, `settings.db`, `master.key`, `plugins.json` : l'état et les Secrets. |
| `/var/log/athena` | journaux de diagnostic. |
| Compte et groupe système `athena` | réutilisés à la réinstallation. |
| `~/.config/athena/client.json` | couplage du client local (URL, Jeton s'il y en a un). |

Une réinstallation ultérieure retrouve ces données : `setup_required` reste `false`, le
Compte et la clé maître existent déjà, et l'Installation applicative n'est pas rejouée.

### Purge `--purge`

```sh
curl -fsSL https://github.com/COOPER2703/athena/releases/latest/download/install.sh \
  | bash -s -- --purge
```

La purge est irréversible et demande une confirmation **tapée en toutes lettres sur
`/dev/tty`** :

```
Tapez PURGE en toutes lettres pour confirmer :
```

- une réponse différente (ou vide) affiche un message, **ne modifie rien** et sort en
  **code 1** ; c'est un refus explicite, pas un échec d'installation ;
- la réponse exacte `PURGE` enchaîne `--uninstall`, puis supprime `/var/lib/athena`,
  `/var/log/athena`, `/var/cache/athena`, le Compte et le groupe système `athena`
  (`userdel`, `groupdel`) et `~/.config/athena` ;
- la commande est idempotente : les éléments déjà absents sont ignorés.

Comme `--uninstall`, `--purge` ne demande ni distribution reconnue, ni ports libres, ni
espace disque : elle nettoie une machine déjà démontée.

### Codes de sortie du cycle de vie

| Code | Signification |
| --- | --- |
| `0` | mise à jour, désinstallation ou purge réussie. |
| `1` | purge refusée : la confirmation tapée n'était pas `PURGE`, rien n'a été modifié. |
| `2` | échec pendant la suppression (étape privilégiée), après annonce de l'étape. |

La sauvegarde de `/var/lib/athena` et de `master.key` reste la même qu'en section 2 :
arrêter le service, puis copier l'arborescence entière. `--uninstall` la rend possible
sans perdre l'état ; `--purge` la rend définitive.

## 7. Dépannage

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
processus autre que le service propriétaire tient un port : `athena.service`
pour 8765 à 8767, `athena-client.service` (gestionnaire `systemd --user`) pour
8768. Un `athena` actif ne réserve donc pas 8768.

```sh
sudo ss -ltnp | grep -E ':876[5-8]'
```

Un re-run pendant que les services concernés sont actifs est accepté (no-op).

**Espace disque insuffisant.** L'installateur exige **3 Gio libres dans
`TMPDIR`** (par défaut `/tmp`) : c'est là que l'archive est téléchargée et
extraite. Il exige aussi **2 Gio libres sur `/opt` et `/var`** pour
l'installation et l'état ; quand ces deux chemins partagent un système de
fichiers, il n'est vérifié qu'une fois. `df -h /tmp /opt /var` montre les trois.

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

## 8. Harnais et matrice

Le harnais `e2e/install/` installe l'archive réelle dans un conteneur systemd
jetable, **Debian 13 ou Arch**, et vérifie le service, les ports loopback, les
fichiers, le client, le mode `--headless` (clé Gemini refusée en code 3,
Installation complète avec Jeton et client connecté), la connexion
`--headless` sur une instance existante (jamais de nouveau setup), la mise à
jour vers une seconde archive (bascule de `current`, ancienne version
conservée, état intact) et le cycle de vie (`--uninstall` qui conserve l'état,
réinstallation sans nouvelle Installation, `--purge` refusée puis confirmée).
Les deux distributions passent les mêmes assertions ; un échec nomme sa
distribution. La référence complète (scénarios, options, déclencheurs CI) est
`e2e/install/README.md`.

```sh
# Une distribution
python3 e2e/install/run.py --distro arch --archive dist/athena-linux-x86_64.tar.gz

# La matrice locale
python3 e2e/install/run.py --distro both --archive dist/athena-linux-x86_64.tar.gz
```

Le workflow `Installation E2E` tourne à la demande, chaque nuit
(`cron '0 3 * * *'`) et sur les PR qui touchent `install.sh`, `packaging/**`,
`e2e/install/**`, `pyproject.toml`, `uv.lock`, `Dockerfile` ou le workflow
lui-même — jamais sur chaque PR. Il construit une archive, puis lance un job
par distribution (`debian`, `arch`, `fail-fast: false`) et téléverse le journal
de la distribution en échec.

Limite inchangée : aucun conteneur n'a de PipeWire ni de micro réel. La
**checklist manuelle PipeWire** de la section 5 reste la preuve de ce chemin.
