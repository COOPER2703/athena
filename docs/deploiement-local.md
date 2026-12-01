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

> À remplir par #219 (Serveur au boot) : `/opt/athena/releases/<version>/`,
> `/opt/athena/current`, `/opt/athena/models`, `/var/lib/athena`, `/var/log/athena`,
> `/var/cache/athena`, `/etc/athena/athena.env`, Compte `athena`, `athena.service`,
> sandbox et variables d'orchestration.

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

> À remplir par #219-#224 : `systemctl status athena`, journaux dans `/var/log/athena`,
> vérification loopback avec `ss -ltn`, redémarrage, ports occupés, espace disque.
