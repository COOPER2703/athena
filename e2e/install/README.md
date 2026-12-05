# Harnais d'installation (#219, matrice #224)

Seam 2 du Déploiement local : un conteneur **systemd jetable** — Debian 13 ou
Arch — dans lequel `install.sh` installe réellement le Serveur depuis une
archive de release. Il complète `make e2e` (parcours navigateur) et ne le
remplace pas.

Les deux distributions exécutent **exactement les mêmes scénarios et les mêmes
assertions** ; seules l'image et les noms de conteneurs changent. Un échec
nomme toujours la distribution concernée.

Ce harnais ne remplace pas le build de l'archive : il **exige** une archive
réelle et refuse de faire semblant si elle manque.

## Prérequis

- Docker (avec le droit de lancer `--privileged`) ;
- une archive de release : `dist/athena-linux-x86_64.tar.gz` ;
- environ 2 Go libres par distribution (image + archive + venv dans le
  conteneur) ; `--distro both` en demande donc à peu près le double.

Construire l'archive (long, réseau requis) :

```sh
bash packaging/build-release.sh --version <tag> --out dist
```

## Lancement

```sh
# Archive par défaut : dist/athena-linux-x86_64.tar.gz
make install-e2e

# Ou directement, distribution par distribution
python3 e2e/install/run.py --distro debian --archive dist/athena-linux-x86_64.tar.gz
python3 e2e/install/run.py --distro arch --archive dist/athena-linux-x86_64.tar.gz

# Les deux à la suite (mêmes assertions, sorties séparées)
python3 e2e/install/run.py --distro both --archive dist/athena-linux-x86_64.tar.gz

# Variable d'environnement équivalente pour l'archive
ATHENA_E2E_ARCHIVE=dist/athena-linux-x86_64.tar.gz python3 e2e/install/run.py --distro arch
```

Options :

| Option | Effet |
| --- | --- |
| `--archive <chemin>` | archive à installer (sinon `ATHENA_E2E_ARCHIVE`, sinon `dist/…`). |
| `--distro debian` | conteneur Debian 13 (`athena-install-e2e:debian`). |
| `--distro arch` | conteneur Arch (`athena-install-e2e:arch`). |
| `--distro both` | Debian puis Arch ; chaque échec nomme sa distribution. |
| `--keep` | conserve les conteneurs (inspection par `docker exec`). |
| `--no-build` | réutilise les images `athena-install-e2e:*` existantes. |

Le driver construit l'image de la distribution demandée, démarre le conteneur
avec `--privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw`,
attend systemd, copie l'archive et le harnais, exécute les scénarios, redémarre
le conteneur (simulation du boot), puis nettoie. `--distro both` enchaîne les
deux et rend un code non nul si l'une échoue.

## Matrice et déclencheurs

| Où | Déclencheur |
| --- | --- |
| Local | `make install-e2e` (Debian) ou `run.py --distro arch` / `both`. |
| CI, à la demande | `workflow_dispatch` du workflow `Installation E2E`. |
| CI, nocturne | `schedule: cron '0 3 * * *'`, pour détecter une dérive des paquets. |
| CI, PR ciblée | `pull_request` **avec `paths`** : `install.sh`, `packaging/**`, `e2e/install/**`, `pyproject.toml`, `uv.lock`, `Dockerfile`, le workflow lui-même. |

La matrice CI construit d'abord l'archive réelle
(`packaging/build-release.sh`), la téléverse comme artefact, puis lance un job
`install` par distribution (`debian`, `arch`) avec `fail-fast: false`.
Chaque job téléverse son journal (`install-e2e-logs-<distro>`) en cas d'échec,
ce qui rend un échec directement attribuable à une distribution.

Le workflow **ne tourne pas sur chaque PR** : une PR qui ne touche pas le
packaging ne la déclenche pas.

## Ce que le harnais vérifie

Les scénarios ci-dessous sont identiques sur Debian et sur Arch.

Avant toute écriture, dans le conteneur :

- le lancement en **root** est refusé (code 1, message parlant de `sudo`) ;
- un **port occupé** (8767 par `nc`) est refusé (code 1) ;
- une **distribution inconnue** (`ID=fedora`) est refusée en sourçant
  `detect_distro` ;
- un **disque insuffisant** est refusé dans un second conteneur dont `/opt` est
  un tmpfs de 1 Mio (code 1) ; les tests sourcés couvrent aussi le seuil de
  3 Gio dans `TMPDIR` (l'archive y est extraite) et celui de 2 Gio sur
  `/opt`/`/var`.

Installation réelle, pilotée par `expect` en tant qu'utilisateur `tester`
(sudo sans mot de passe) :

- `systemctl is-active athena` → `active` ;
- `/healthz` → `200` et `{"status":"ok"}` ;
- la SPA est servie sur `/` ;
- le Compte et le groupe système `athena` existent, et son shell `nologin`
  enregistré est exécutable (son chemin diffère entre Debian et Arch) ;
- `/var/lib/athena`, `/var/log/athena` et `/var/cache/athena` appartiennent à
  `athena:athena` sans écriture groupe/autres ;
- `/etc/athena/athena.env` est `0640 root:athena` ;
- `/opt/athena/current` pointe une version de `releases/` avec `venv`,
  `bin/athena-server`, `web/dist` et `plugins` ;
- `POST /api/setup` crée le Compte et `setup_required` passe à `false` ;
- le **mode Console** (défaut, #221) est exercé par `expect/console.exp` : la
  Console est ouverte (faux `xdg-open`, URL dans `/tmp/opened-urls`) **avant**
  la complétion, le script attend sans recevoir d'Entrée, le harnais complète
  l'Installation par l'API (drop-in `GEMINI_API_KEY` factice + redémarrage),
  la boucle détecte `installation_complete`, puis la page du client
  (`8768`) est ouverte et le rappel « Réglages → Jetons d'accès / collez »
  apparaît ;
- `server-ok.exp` et `client.exp` envoient une **Entrée** si l'attente du mode
  Console apparaît : le chemin « Installation explicitement passée » est donc
  aussi exercé par un vrai pty. Le **timeout** (code 3) est couvert par les
  tests sourcés de `e2e/install/tests/test_console_static.py`, avec
  `ATHENA_CONSOLE_TIMEOUT_SECONDS` et `ATHENA_CONSOLE_POLL_SECONDS` réduits ;
- avec ce drop-in, les ports 8765, 8766 et 8767 ne sont liés qu'en loopback ;
- un **second passage** de `install.sh` est un no-op (même version, service
  actif, Compte conservé) ;
- après `docker restart`, le service remonte seul et `/healthz` répond encore.

Client desktop (#220), dans le même conteneur :

- un passage avec le **menu `2`** ajoute le client sans réinstaller le Serveur
  (même version) ;
- `~/.config/athena/client.json` est en `0600` dans un dossier `0700`, contient
  `server_url` et **aucun** `access_token` en mode Console ;
- `~/.config/systemd/user/athena-client.service` existe et `systemctl --user
  is-enabled athena-client` vaut `enabled` ;
- avec une session graphique simulée (`XDG_RUNTIME_DIR`, `DISPLAY` et
  `user@1000.service` démarré), l'unité est `active` et `GET
  http://127.0.0.1:8768/api/state` répond avec `token_configured: false` ;
- sans `DISPLAY`/`WAYLAND_DISPLAY`, l'unité reste `enabled` mais **pas**
  démarrée, et le message « prochaine ouverture de session » est présent ;
- sans micro dans le conteneur, l'avertissement « Veille indisponible » est
  présent et la page reste vivante.

Mode `--headless` (#222), à la fin du même conteneur :

- le harnais repart d'une instance neuve (bases d'auth et de réglages et
  `master.key` retirés, service redémarré) ;
- **scénario a — clé refusée** : `expect/headless.exp` choisit le menu `1`,
  répond aux vraies invites (nom, mot de passe deux fois, confirmation de la
  clé maître, clé Gemini), saisit une fausse clé Gemini ; le validateur réel la
  refuse, le message est lisible, l'Installation reste incomplète et
  `install.sh` sort en **code 3** ; aucun navigateur n'est ouvert ;
- **scénario b — Installation complète** : un drop-in systemd fournit une clé
  Gemini factice effective ; `headless.exp` choisit le menu `2`, répond aux
  mêmes invites et appuie sur Entrée à l'invite Gemini ; `setup_required` vaut
  `false`, `installation_complete` vaut `true`, le Jeton stable
  `athena-local-client` est forgé, `~/.config/athena/client.json` est `0600`
  (dossier `0700`) avec `server_url` et `access_token`, et
  `GET /api/state` atteint `connected` ;
- la clé maître n'apparaît pas dans le home (aucune copie, aucun fichier
  `master.key`), et `expect` coupe sa journalisation pendant l'affichage ; le
  Jeton n'apparaît dans aucune sortie persistée (journaux du harnais et
  `/var/log/athena`) ;
- les ports 8765, 8766 et 8767 restent liés en loopback avec la clé effective.

Connexion `--headless` sur l'instance existante, juste après :

- `expect/headless-login.exp` relance `install.sh --headless` sur l'instance
  déjà installée, choisit le menu `1`, saisit le nom et le mot de passe
  existants ;
- la sortie dit « connexion réussie », ne contient ni `already_installed` ni
  clé maître, `setup_required` reste `false`, `installation_complete` reste
  `true` et le script sort en **code 0** (la clé Gemini effective vient du
  drop-in systemd).

Mise à jour vers une seconde version, avant le cycle de vie :

- le harnais extrait l'archive réelle, écrit `VERSION` avec un suffixe
  `-next`, recompresse `athena/`, recalcule le `SHA256SUMS` interne et le
  `SHA256SUMS` voisin, puis lance
  `install.sh --archive /work/update/archive.tar.gz` ;
- le service reste `active`, `/healthz` répond, `setup_required` vaut `false`
  (l'état est intact), `readlink /opt/athena/current` pointe la nouvelle
  version et l'ancien répertoire `releases/<version>` subsiste.

Cycle de vie (#223), après le test de redémarrage du conteneur :

- `install.sh --uninstall` sur un pty (`expect/lifecycle.exp`) arrête et
  désactive les deux unités, retire `/etc/systemd/system/athena.service`,
  `~/.config/systemd/user/athena-client.service`, `/opt/athena`, `/etc/athena`
  et `/var/cache/athena` ;
- `/var/lib/athena`, `/var/log/athena`, le Compte système `athena` et le
  fichier de couplage `~/.config/athena/client.json` subsistent, et la clé
  maître est inchangée ;
- réinstaller la **même archive** remonte le service sans nouvelle Installation
  applicative : `setup_required` reste `false` et la clé maître est retrouvée ;
- `--purge` avec une confirmation fausse (`expect/purge.exp wrong`) sort en
  code 1 et ne supprime rien : service actif, `/opt/athena` et `/var/lib/athena`
  présents, Compte système présent ;
- `--purge` avec `PURGE` (`expect/purge.exp confirm`) efface `/var/lib/athena`,
  `/var/log/athena`, `/opt/athena`, `/etc/athena`, `/var/cache/athena` et
  `~/.config/athena` ; `getent passwd athena` échoue et le service est arrêté.

Le scénario de cycle de vie est lancé par `run.py` **après** le redémarrage du
conteneur, parce que la purge finale supprime le service que ce redémarrage
vérifie.

## Limites assumées

- Aucune session PipeWire ni micro réel : la Veille, le couplage audio et le
  push-to-talk ne sont pas automatisés. La **checklist manuelle PipeWire** de
  `docs/deploiement-local.md` (section 5) les couvre.
- La clé Gemini factice du mode Console (#221) ouvre les Surfaces sans appel
  réseau ; le mode `--headless` (#222) exerce séparément le refus du vrai
  validateur et le parcours complet, y compris le Jeton et le client connecté.
- Arch et Debian sont des conteneurs, pas des postes réels : ni session
  graphique réelle ni PipeWire. La matrice prouve l'installation systemd et le
  client sandboxé, pas le rendu audio.
- Le harnais ne construit pas l'archive : il l'exige, pour que « une commande »
  soit testée sur l'artefact réellement publié. L'archive doit avoir été
  construite depuis le même commit (elle embarque `install.sh`).
