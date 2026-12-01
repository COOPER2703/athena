# Harnais d'installation (#219)

Seam 2 du Déploiement local : un conteneur **systemd jetable** Debian 13,
dans lequel `install.sh` installe réellement le Serveur depuis une archive de
release. Il complète `make e2e` (parcours navigateur) et ne le remplace pas.

Ce harnais ne remplace pas le build de l'archive : il **exige** une archive
réelle et refuse de faire semblant si elle manque.

## Prérequis

- Docker (avec le droit de lancer `--privileged`) ;
- une archive de release : `dist/athena-linux-x86_64.tar.gz` ;
- environ 2 Go libres (image Debian + archive + venv dans le conteneur).

Construire l'archive (long, réseau requis) :

```sh
bash packaging/build-release.sh --version <tag> --out dist
```

## Lancement

```sh
# Archive par défaut : dist/athena-linux-x86_64.tar.gz
make install-e2e

# Ou directement
python3 e2e/install/run.py --archive dist/athena-linux-x86_64.tar.gz

# Variable d'environnement équivalente
ATHENA_E2E_ARCHIVE=dist/athena-linux-x86_64.tar.gz python3 e2e/install/run.py
```

Options :

| Option | Effet |
| --- | --- |
| `--archive <chemin>` | archive à installer (sinon `ATHENA_E2E_ARCHIVE`, sinon `dist/…`). |
| `--distro debian` | distribution du conteneur ; Arch arrive avec #224. |
| `--keep` | conserve le conteneur principal pour inspection. |
| `--no-build` | réutilise l'image `athena-install-e2e:debian` existante. |

Le driver construit l'image, démarre le conteneur avec
`--privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw`, attend
systemd, copie l'archive et le harnais, exécute les scénarios, redémarre le
conteneur (simulation du boot), puis nettoie.

## Ce que le harnais vérifie

Avant toute écriture, dans le conteneur :

- le lancement en **root** est refusé (code 1, message parlant de `sudo`) ;
- un **port occupé** (8767 par `nc`) est refusé (code 1) ;
- une **distribution inconnue** (`ID=fedora`) est refusée en sourçant
  `detect_distro` ;
- un **disque insuffisant** est refusé dans un second conteneur dont `/opt` est
  un tmpfs de 1 Mio (code 1).

Installation réelle, pilotée par `expect` en tant qu'utilisateur `tester`
(sudo sans mot de passe) :

- `systemctl is-active athena` → `active` ;
- `/healthz` → `200` et `{"status":"ok"}` ;
- la SPA est servie sur `/` ;
- `/var/lib/athena`, `/var/log/athena` et `/var/cache/athena` appartiennent à
  `athena:athena` sans écriture groupe/autres ;
- `/etc/athena/athena.env` est `0640 root:athena` ;
- `/opt/athena/current` pointe une version de `releases/` avec `venv`,
  `bin/athena-server`, `web/dist` et `plugins` ;
- `POST /api/setup` crée le Compte et `setup_required` passe à `false` ;
- avec un drop-in `GEMINI_API_KEY` factice, les ports 8765, 8766 et 8767 ne
  sont liés qu'en loopback ;
- un **second passage** de `install.sh` est un no-op (même version, service
  actif, Compte conservé) ;
- après `docker restart`, le service remonte seul et `/healthz` répond encore.

## Limites assumées

- Aucune session PipeWire ni micro réel : le client desktop (#220) et sa
  checklist manuelle ne sont pas couverts ici.
- La clé Gemini factice ouvre les Surfaces sans appel réseau ; le validateur
  réel et le parcours d'Installation guidée appartiennent à #221/#222.
- Aucun scénario Arch : la matrice complète arrive avec #224.
- Le harnais ne construit pas l'archive : il l'exige, pour que « une commande »
  soit testée sur l'artefact réellement publié.
