# Capacités client : des verbes nommés, jamais un shell libre

## Status

Accepté — 2026-12-01.

Complète l'ADR-0029 (Compte système et sandbox) et ferme la doctrine annoncée
par l'ADR-0028 pour les Tools qui agiront sur le poste de l'Utilisateur. Aucune
Capacité client n'est livrée en v1 : la décision fixe le cadre avant le premier
Tool.

## Contexte

Le client desktop tourne sous l'**Utilisateur**, dans une unité `systemd --user`
sandboxée (ADR-0029). Il voit PipeWire, le bureau et la session graphique ; le
Serveur, sous le Compte système `athena`, n'y a aucun accès. Un Tool exécuté
côté client pourrait donc faire ce que l'Utilisateur peut faire : ouvrir une
URL, lancer une lecture, lire une notification — ou, si on le laisse faire,
n'importe quelle commande.

Le Serveur possède déjà des Tools (ADR-0008). Le jour où un Tool a besoin du
poste plutôt que du Serveur, la frontière entre les deux processus devient une
frontière de sécurité : le Serveur ne doit pas pouvoir transformer le client en
exécuteur arbitraire. La sandbox limite les chemins et les appels système ; elle
ne décide pas de la sémantique de ce qu'un Tool a le droit de demander.

## Décision

- **Toute action locale est une Capacité client nommée.** Une Capacité est un
  verbe du domaine, déclaré à l'avance dans le client : un nom stable, une
  entrée typée et bornée, un handler unique, un effet décrit. Un Tool du Serveur
  ne fait que nommer une Capacité et ses paramètres ; il ne peut ni en inventer
  une, ni en composer une à l'exécution.
- **Liste fermée.** L'ensemble des Capacités est énuméré dans le code du
  client et dans sa documentation. En v1 il est **vide**. Ajouter une Capacité
  demande une modification explicite du client et de cette liste, avec son
  contrat (entrée, effet, consentement, audit) — jamais un paramètre libre qui
  élargit une Capacité existante.
- **Refus explicite du shell libre.** Aucune Capacité ne prend une commande, un
  script, une expression, un chemin de programme ou un « run » générique.
  `eval`, `exec`, `subprocess`, un shell, un interpréteur ou un appel de
  programme arbitraire sont hors contrat, y compris derrière un nom de
  Capacité. Une Capacité qui a besoin d'un programme ouvre une action précise
  (ouvrir une URL, contrôler la lecture) et rien d'autre.
- **Consentement de l'Utilisateur.** Une Capacité sensible affiche son nom, sa
  cible et son effet avant d'agir, et l'Utilisateur peut refuser. Le
  consentement n'est ni global ni implicite : il porte sur l'appel affiché, et
  il est révocable. Un refus est un résultat normal, pas une erreur interne.
- **Le client agit avec les droits de l'Utilisateur.** La Capacité s'exécute
  dans le processus sandboxé, avec la session de l'Utilisateur ; elle ne
  demande ni élévation, ni contournement de la sandbox. Elle ne lit pas le home
  hors du trou `~/.config/athena` et n'écrit que ce que son contrat déclare.
- **Le Serveur ne contourne pas le client.** Un Tool serveur ne peut pas
  exécuter localement à la place du client, ni joindre un chemin arbitraire. La
  Capacité est la seule porte, et c'est le client qui décide de l'ouvrir.

## Conséquences

- Un futur Tool « client » se décrit comme un adaptateur mince : il valide son
  entrée côté Serveur, nomme une Capacité, puis attend un résultat borné
  (succès, refus, erreur lisible). Il n'a aucune primitive d'exécution.
- L'interface de la page de couplage et le journal local devront afficher les
  demandes de Capacité et les refus. Rien de tel n'est livré ici : la décision
  précède l'implémentation.
- Une Capacité peut rester dangereuse même bien nommée (ouvrir une URL de
  phishing, couper une lecture). La revue porte donc sur l'effet, pas seulement
  sur l'absence de shell.
- La sandbox et la doctrine sont complémentaires : la sandbox réduit la surface
  (home masqué, appels système filtrés), la Capacité réduit l'intention (un
  verbe connu, un effet décrit).

## Ce que la sandbox ne couvre pas

- Le client tourne avec les droits de l'Utilisateur : une Capacité mal conçue
  peut faire tout ce que l'Utilisateur peut faire dans sa session (bureau,
  portefeuille de clés déverrouillé, navigateur déjà authentifié). La sandbox
  ne remplace pas cette doctrine.
- Le trou `BindPaths=%h/.config/athena` est en lecture-écriture : le fichier de
  couplage et ses Secrets locaux y vivent. Une Capacité ne doit pas l'élargir.
- Le client garde un accès réseau sortant vers le Serveur en boucle locale et
  un accès `AF_UNIX` à la session (PipeWire, bus utilisateur). La sandbox ne
  juge pas ce qu'une Capacité demande à ces services.
- Aucun Tool client, aucune Capacité et aucune interface de consentement ne
  sont implémentés par ce ticket : ce qui n'existe pas ne peut pas être
  contourné, et la liste fermée reste vide jusqu'à la prochaine décision.

## Alternatives écartées

- **Un shell libre ou un « run command » générique.** Donne au Serveur, donc à
  un plugin ou à un prompt compromis, les droits complets de l'Utilisateur. Le
  nommer « outil » ne change rien au risque.
- **Un interpréteur ou un langage de script côté client.** Déplace le problème
  d'un cran : la surface reste arbitraire et l'audit devient impossible.
- **Exécuter les Tools serveur sur l'hôte sans passer par le client.** Le
  Serveur n'a ni session PipeWire ni bureau ; il faudrait lui donner les droits
  de l'Utilisateur, ce que l'ADR-0029 refuse.
- **Une liste ouverte de Capacités fournies par un plugin.** Un plugin
  compromis pourrait en déclarer une nouvelle. La liste reste dans le client,
  fermée et versionnée avec lui.
