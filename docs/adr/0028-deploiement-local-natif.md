# Déploiement local natif : une archive autonome, systemd, pas de conteneur sur le poste

## Status

Accepté — 2026-12-01.

Fixe le mode de déploiement du poste personnel (spec #217). Ne modifie pas l'ADR-0005 (une
boucle, trois Surfaces) ni l'Image Docker, qui reste le chemin du VPS.

## Contexte

Jusqu'ici, le seul artefact déployable est l'Image Docker (`docs/deploiement.md`). Elle
suppose un démon Docker, ne donne aucun accès au micro de l'hôte et ne correspond pas à un
poste personnel : on y veut un service qui démarre au boot, un client desktop qui accède à
PipeWire, et une commande d'installation.

Installer Athena à la main demande aujourd'hui de cloner le dépôt, d'installer Python 3.12,
`git`, un compilateur et `portaudio19-dev`, de compiler PyAudio, de construire la SPA avec
Node, puis d'écrire soi-même des unités systemd. C'est un tutoriel de dix étapes, pas une
installation.

Le produit reste privé, mais le dépôt qui l'héberge est public : les releases peuvent y être
publiées sans créer un second dépôt.

## Décision

- **Déploiement natif, sans conteneur sur le poste.** Le Serveur tourne sous un Compte
  système dédié, démarré par une unité `athena.service` ; le client desktop tourne sous
  l'Utilisateur, dans une unité `systemd --user` liée à la session graphique. L'Image Docker
  reste inchangée pour le VPS.
- **Un artefact de release autonome** : `athena-linux-x86_64.tar.gz` pour Linux x86_64,
  publié avec `install.sh` et `SHA256SUMS` sous des noms fixes. Il contient un CPython 3.12
  autonome, un wheelhouse complet (torch CPU sans pile CUDA, `pyaudio` compilé pour la glibc
  de référence), le modèle d'embedding préchauffé, le build de la SPA, le protobuf généré
  dans le wheel `athena` et les dossiers de plugins.
- **Rien à installer sur l'hôte pour Python** : ni `uv`, ni Node, ni `git`, ni compilateur.
  Les paquets de distribution restent limités à ce que le runtime exige : PortAudio
  (`libportaudio2` sur Debian/Ubuntu, `portaudio` sur Arch) pour PyAudio, `ca-certificates`
  sur Debian/Ubuntu pour les appels TLS, et `tzdata` pour que le `TZ` détecté soit résolu.
  `uv` et Node restent des outils de construction en CI.
- **Aucune dépendance Python téléchargée à l'installation** : le venv se crée depuis
  l'interpréteur embarqué et s'installe depuis le wheelhouse (`pip --no-index --find-links`).
  Le modèle est lu depuis `HF_HOME`, avec `HF_HUB_OFFLINE=1` ; aucune requête vers PyPI ou
  Hugging Face. Ce n'est pas « entièrement hors ligne » : les paquets de distribution
  ci-dessus viennent du dépôt système et l'installateur y accède avant l'archive.
- **Une seule commande** : `install.sh` détecte la distribution, vérifie systemd, les ports
  et l'espace disque, puis choisit Serveur seul ou Serveur + client desktop. Les invites
  passent par `/dev/tty` ; l'installateur refuse d'être lancé en root et escalade par `sudo`
  étape par étape.
- **Release publique sur le même dépôt** : le tag `v*` construit l'archive, la vérifie dans
  un conteneur propre, puis publie les trois artefacts avec le `GITHUB_TOKEN` du workflow. Aucun
  secret de dépôt supplémentaire, aucun nouveau dépôt GitHub.
- **Vérification de l'archive dans un conteneur propre** : Debian 13 minimal, sans
  compilateur, sans Node et sans git ; le venv s'installe, le Serveur démarre sur un état
  temporaire, `/healthz` répond 200 et la SPA est servie.
- **Un contrat écrit** : `docs/deploiement-local.md` décrit l'artefact, les chemins, les
  unités, les modes, le cycle de vie et le dépannage, comme `docs/deploiement.md` le fait
  pour l'Image.

## Conséquences

- L'archive pèse 400 à 500 Mo et l'installation de l'ordre de 1,3 Go : l'espace disque est
  une pré-vérification, pas une surprise en cours d'extraction.
- Le build n'est pas exécuté à chaque PR : il télécharge torch CPU, les dépendances du lock
  et le modèle. Il tourne sur tag et à la demande (`workflow_dispatch`), avec un cache
  Docker.
- La compatibilité binaire est bornée par la glibc de référence `manylinux_2_28` ; v1 ne
  cible que x86_64, Arch, Debian 13 et Ubuntu 24.04.
- `curl | bash` ne peut pas vérifier sa propre intégrité. L'installateur vérifie le tarball
  contre `SHA256SUMS`, et la limite est documentée ; un utilisateur prudent télécharge
  `install.sh` séparément.
- Le mode natif n'a pas de `docker restart` : l'application d'un Réglage passe par
  `ATHENA_RESTART_ON_APPLY=1` et le superviseur systemd (`Restart=always`), avec des bornes
  `StartLimit*` pour transformer une boucle en échec visible.
- Le client desktop n'est pas sous le Compte système : PipeWire est par utilisateur, et un
  Compte système n'a ni bus de session ni ACL de périphérique. Ce fait technique est repris
  par l'ADR du Compte système et de la sandbox.
- Aucun conteneur n'a de session PipeWire : le micro réel, la Veille et le couplage audio
  restent une checklist manuelle documentée, pas une prétention des tests automatisés.

## Alternatives écartées

- **Déployer avec Docker sur le poste.** Démon supplémentaire, pas d'accès micro, pas de
  démarrage au boot sans configuration Docker propre : contredit la cible « poste personnel ».
- **Installer Python et les dépendances avec le gestionnaire de paquets.** Version de Python
  variable, compilation de PyAudio à la merci des en-têtes, et réseau requis à l'installation.
- **Publier sur un second dépôt de releases.** Le dépôt est déjà public et les releases y
  vivent ; un second dépôt ajouterait une infrastructure sans bénéfice de confidentialité, le
  code du produit n'y serait pas.
- **Un script non interactif (`--yes`, secrets par environnement) en v1.** Le parcours est
  interactif par conception ; l'automatisation viendra d'un besoin réel, pas d'une option
  cachée.
