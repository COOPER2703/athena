# Compte système et sandbox : le Serveur sous `athena`, le client sous l'Utilisateur

## Status

Accepté — 2026-12-01.

Complète l'ADR-0028 (Déploiement local natif) et fixe les décisions de
l'installeur serveur (#219). L'unité du client desktop est détaillée par
l'ADR-0030 (Capacités client, ticket #220).

## Contexte

Le Déploiement local pose un Serveur qui démarre au boot et un client desktop
qui accède au micro. Les deux n'ont ni les mêmes besoins ni les mêmes droits :
le Serveur lit des Secrets, écrit des bases et charge des plugins ; le client
parle à PipeWire et au bureau de l'Utilisateur.

Un plugin compromis ne doit pas pouvoir lire le home de l'Utilisateur, ses clés
SSH ni ses fichiers personnels. À l'inverse, un Compte système n'a ni
`XDG_RUNTIME_DIR` avec PipeWire, ni bus de session, ni ACL de périphérique
audio : y placer le client le rendrait sourd.

## Décision

- **Compte système dédié.** L'installeur crée le groupe et le compte `athena`
  (home `/var/lib/athena`, shell `nologin`, sans mot de passe). Le service
  tourne sous ce compte, jamais sous root ni sous l'Utilisateur.
- **Le programme est root:root, l'état appartient à `athena`.** Les versions
  vivent sous `/opt/athena/releases/<version>/`, publiées par root et lisibles
  par le service ; `/opt/athena/current` bascule atomiquement. L'état
  (`/var/lib/athena`), les journaux (`/var/log/athena`) et le cache
  (`/var/cache/athena`) appartiennent à `athena:athena` avec des modes
  restrictifs (pas d'écriture groupe/autres).
- **Unité système `athena.service` durcie.** `ProtectSystem=strict`,
  `ProtectHome=yes`, `PrivateTmp=yes`, `PrivateDevices=yes`,
  `NoNewPrivileges=yes`, les `Protect*` du noyau, `Restrict*`,
  `LockPersonality`, `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`,
  `SystemCallFilter=@system-service`, `UMask=0027`. `StateDirectory`,
  `LogsDirectory` et `CacheDirectory` ouvrent uniquement les chemins d'état ;
  `WorkingDirectory=/var/lib/athena`.
- **Redémarrage supervisé.** `Restart=always` est nécessaire pour qu'un Réglage
  appliqué (sortie propre, code 0 via `ATHENA_RESTART_ON_APPLY`) ramène le
  service. `RestartSec=5`, `StartLimitIntervalSec=60` et `StartLimitBurst=5`
  transforment une configuration invalide en échec visible plutôt qu'en boucle
  infinie.
- **Le client desktop reste sous l'Utilisateur.** PipeWire est par session ; un
  Compte système n'y a pas accès. L'unité `systemd --user` est sandboxée avec
  `ProtectHome=yes` et un seul trou en lecture-écriture sur `~/.config/athena`
  (`BindPaths=` / `ReadWritePaths=`). Ce choix est un fait technique, pas une
  préférence de moindre privilège.
- **Bind loopback.** Les trois Surfaces sont épinglées sur `127.0.0.1` par
  `/etc/athena/athena.env`, y compris `WS_HOST` dont le défaut de code est
  `0.0.0.0`. L'installeur refuse d'écrire si les ports sont déjà pris par un
  autre processus, mais accepte ceux du service `athena` actif pour que le
  re-run soit un no-op.
- **Configuration d'orchestration séparée du magasin.** `athena.env`
  (`0640 root:athena`) ne porte que ce qui appartient à l'orchestrateur : hôtes,
  ports, chemins, cache de modèles, redémarrage, fuseau. Les Réglages et les
  Secrets restent dans le magasin chiffré (ADR-0025), éditables depuis la
  Console.

## Ce que la sandbox ne couvre pas

- Le **client desktop** agit avec les droits de l'Utilisateur : sa sandbox
  limite les chemins et les appels système, pas ce que l'Utilisateur peut faire.
  Un futur Tool client devra passer par une **Capacité client** nommée et
  révocable (ouvrir une URL, contrôler la lecture), jamais par un shell libre.
  La doctrine sera figée par l'ADR-0030 avant le premier Tool.
- Le Serveur garde un accès réseau sortant (Gemini, plugins) et lit son cache
  de modèles ; la sandbox ne remplace pas une revue des plugins activés.
- `ProtectHome=yes` masque le home : le client a un trou explicite, le Serveur
  n'en a aucun. Aucune copie de la clé maître n'est écrite dans un home.

## Limites connues

- **Fenêtre de revendication** : entre le démarrage du Serveur et
  `POST /api/setup`, un processus local pourrait revendiquer l'instance. Le
  risque est borné par l'écoute en loopback et par le fait que l'installeur
  enchaîne immédiatement ; il est documenté, pas nié.
- **`curl | bash`** ne peut pas vérifier sa propre intégrité. L'installeur
  vérifie la somme SHA-256 du tarball avant extraction ; un utilisateur prudent
  télécharge `install.sh` séparément.
- **Retour arrière** : la version précédente reste dans `releases/`, mais
  aucune commande de rollback n'est fournie en v1 ; la bascule de `current` se
  fait manuellement.

## Alternatives écartées

- **Tout sous l'Utilisateur.** Un service utilisateur ne démarre pas au boot
  sans linger et exposerait les Secrets aux fichiers de l'Utilisateur ; un
  plugin compromis lirait son home.
- **Tout sous root.** Un plugin compromis obtiendrait les droits de la machine ;
  aucun besoin ne le justifie.
- **Le client sous `athena`.** Pas de session PipeWire, donc pas de micro ni de
  haut-parleur : le produit serait inutilisable.
- **Un conteneur sur le poste.** Démon supplémentaire, pas d'accès micro, et le
  démarrage au boot demanderait une configuration Docker propre : contredit la
  cible « poste personnel » (ADR-0028).
