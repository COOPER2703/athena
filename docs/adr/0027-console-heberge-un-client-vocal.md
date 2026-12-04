# La Console héberge un Client pour la conversation vocale

## Status

accepted

Amende l'ADR-0003 et l'ADR-0024 : la Console n'est toujours **pas** un Client, mais elle
**héberge** un **Client Console** le temps d'une conversation vocale.

## Contexte

La Console sert déjà la conversation écrite par **Tours** (ADR-0024) : un message, une
Connexion Live ouverte pour sa durée, une réponse en texte et en audio, puis retour au Repos.
Elle ne capte pas le micro du navigateur, et l'ADR-0024 l'assume.

Une conversation vocale continue — parler, entendre, interrompre, laisser Athena enchaîner —
n'est pas une suite de Tours. Un Tour referme sa Connexion Live à chaque réponse : il n'y a
ni barge-in d'un tour sur l'autre, ni détection de fin de parole enchaînée, ni Session à
fermer, donc pas de `end_session` ni de timeout d'inactivité. Le noyau possède déjà cette
machine à états, mais elle suppose un **Client** : un `owner_client_id`, de l'audio transmis
en continu, un Client actif qui reçoit l'audio et les appels de Tools.

Or le navigateur ne peut pas être ce Client : il ne parle pas le Protocole partagé
(ADR-0002), et il ne doit pas détenir un **Jeton d'accès** `client` lisible par JavaScript
(ADR-0017). La Console, elle, est authentifiée par le seul **Ticket Console**.

Il fallait donc choisir : déformer le Tour, inventer une troisième unité, ou reconnaître
qu'une conversation vocale a besoin d'une Session — et donc d'un Client.

## Décision

### La Console héberge un Client Console

- Un adaptateur **en mémoire** du serveur tient le rôle de Client pendant la conversation. Il
  reçoit un `client_id`, un nom `Console (<navigateur>)` déduit côté serveur de l'en-tête
  `User-Agent`, et la plateforme `web`. Le nom ne vient jamais de la page.
- Il est routé comme les autres Clients : l'audio sortant lui est adressé par `client_id`, et
  sa disparition produit `ClientDisconnected`.
- Il est **éphémère** : il naît au démarrage de la conversation et meurt à sa fin. Hors
  conversation, l'instantané ne montre aucun Client Console.
- Il ne déclare aucun Tool client, ne reçoit aucun appel de Tool et n'a ni **Veille** ni
  **Wake word** : il ne capte que pendant sa Session.
- Il n'existe **aucun Jeton** associé : le Client Console est créé par le serveur pour une
  Console déjà authentifiée, il ne s'authentifie pas lui-même.

### Le navigateur reste hors du Protocole partagé

- L'authentification de la conversation vocale reste le **Ticket Console**.
- La voix utilise une **WebSocket dédiée** : binaire montant (PCM 16 bits mono 16 kHz,
  rééchantillonné dans le navigateur) et JSON descendant. L'ADR-0024 écartait une WebSocket
  pour le chat parce que le SSE suffisait à un flux unidirectionnel ; une conversation est
  bidirectionnelle et porte du binaire.
- Le navigateur ne manipule ni Protobuf, ni Jeton, ni `client_id`.

### Une Session ordinaire

- Le noyau ne change pas de machine à états : le Client Console dépose les mêmes entrées que
  les autres Clients, et la Session qui en résulte est une Session visible ordinaire.
- `end_session`, le timeout d'inactivité, le barge-in, le Journal et le Diagnostic
  s'appliquent sans règle nouvelle.
- Un seul Tour ou une seule Session à la fois. La Console **refuse** de démarrer si un autre
  Client tient déjà une Session, plutôt que de la préempter : voler la parole à un téléphone
  depuis un onglet web n'est pas un comportement de surface d'observation.
- Le noyau ignore l'audio reçu avant que la Connexion Live soit prête. La WebSocket expose
  donc un signal de disponibilité : le navigateur n'ouvre le micro qu'une fois celui-ci reçu.

### Transcription

- Les fragments de transcription d'entrée sont **accumulés dans l'adaptateur Gemini** et émis
  une seule fois à la fin du tour utilisateur : un énoncé produit un tour au Journal et un
  seul Rappel.
- La transcription de la réponse n'est disponible qu'en fin de tour (comportement de Gemini
  Live). Le fil affiche vos mots en direct, la réponse d'Athena d'un bloc — pas de sous-titre
  mot-à-mot.

### Interface

- Un bouton à côté de la barre de saisie démarre la conversation. La barre devient une **onde
  réactive au niveau réel du micro**, avec une croix pour terminer ; le fil reste visible
  au-dessus, sans plein écran.
- La **sourdine** disparaît pendant la conversation : on écoute Athena, la croix est le seul
  contrôle.
- La direction artistique existante s'applique : un seul accent, mouvement court ;
  `prefers-reduced-motion` remplace l'animation par un niveau statique.

### Durée de vie et arrière-plan

- La conversation continue lors d'un changement de zone dans la Console, et lorsque l'onglet
  est masqué sur un navigateur de bureau.
- Sur mobile, elle est **premier plan uniquement** : le système suspend le micro dès que la
  page passe en arrière-plan, et la conversation se termine avec un message qui l'explique.
  Aucune notification n'est demandée ; le web n'offre pas de service d'arrière-plan.
- Une coupure de liaison affiche un message explicite, tente **une** reconnexion automatique,
  puis propose de reprendre. Elle ne redemande jamais la permission micro.

## Pourquoi

- **La Session garde son sens.** Elle reste audio, avec un propriétaire, un timeout, un
  barge-in et une fin décidée par le modèle ; aucune de ces règles n'est réécrite.
- **Un seul cerveau.** La voix réutilise le prompt, la mémoire, les Tools et le Journal de la
  Session ; il n'y a pas de second assemblage de contexte.
- **Le navigateur ne détient aucun secret.** Le Ticket Console suffit, et le Client Console
  vit côté serveur.
- **Le Diagnostic dit la vérité.** Un Client Console visible et nommé vaut mieux qu'une
  Session sans propriétaire, qui laisserait croire à un appareil fantôme.

## Alternatives écartées

- **Étendre le Tour à l'audio entrant.** Chaque Tour referme sa Connexion Live : pas de
  conversation continue, pas de barge-in d'un tour sur l'autre, pas de `end_session` ni de
  timeout à fermer. C'est le cœur de ce qui était demandé.
- **Une troisième unité, « Conversation vocale ».** Ni Session ni Tour, il aurait fallu
  réimplémenter timeout, barge-in, visibilité et routage de l'audio, et maintenir deux cycles
  de vie en parallèle pour un vocabulaire qui ment sur ce qui se passe.
- **Le navigateur comme Client du Protocole.** Il faudrait un Jeton `client` lisible par
  JavaScript (ADR-0017) et du Protobuf dans le navigateur (ADR-0002).
- **Un Client Console persistant.** Il apparaîtrait dans les Clients sans rien faire et
  occuperait en permanence la place d'un Client actif.
- **Préempter la Session d'un autre appareil.** La préemption reste le comportement des
  Clients entre eux ; la Console refuse et l'explique.

## Conséquences

- Les définitions de `Console web` et le nouveau terme `Client Console` entrent au glossaire ;
  ADR-0003 et ADR-0024 sont amendés.
- L'accumulation des transcriptions d'entrée change aussi les Sessions desktop : un énoncé
  produit un tour au Journal, plus plusieurs fragments.
- L'avertissement « Session vocale en cours » de l'onglet Conversation doit ignorer le Client
  Console, sinon la Console se signale elle-même.
- Le micro exige un contexte sécurisé : `127.0.0.1` en développement, HTTPS en déploiement —
  déjà imposé par le cookie de la Console.
- Un second onglet qui demande une conversation est refusé par la règle de contention, sans
  identité distincte.
- Aucun appel de Tool client n'existe encore côté transport : le Client Console n'en reçoit
  pas, et cette décision n'en crée pas.

## Amendement : démarrage automatique depuis un lien

Un lien peut exprimer l'intention d'ouvrir une conversation vocale sans tap préalable :
`/conversation?voice=1`. Sur iPhone, le raccourci ouvre
`webapp://athena/conversation?voice=1` ; l'équivalent HTTPS
`https://<hôte>/conversation?voice=1` sert au bureau et aux tests. Le mode d'emploi vit dans
`docs/raccourci-vocal-iphone.md`.

### Une intention, pas un credential

Le paramètre est page-scoped et sans rapport avec le réglage « voix » des Réglages. Il
n'exprime qu'une intention : le **Ticket Console**, la permission du navigateur et la
vérification préalable gardent seuls l'autorité. Aucun Jeton, aucun endpoint et aucun drapeau
serveur ne sont ajoutés ; n'importe quel lien peut demander le lancement, mais pas obtenir une
Session sans ces conditions.

`voice=1` est lu une fois puis retiré de l'URL par un remplacement d'historique, en
préservant les autres paramètres et l'ancre. La valeur reste statique : relancer le raccourci
réajoute le paramètre et produit une nouvelle intention ; un rechargement ou un retour
arrière ne relance rien. La redirection de `/` vers `/conversation` ne conserve pas la query,
donc le lien doit viser `/conversation?voice=1`.

### Contrainte iOS et promesse tenue

iOS WebKit exige souvent un geste utilisateur pour `getUserMedia` comme pour démarrer
l'audio. Même permission micro accordée, un démarrage automatique peut être refusé ou rester
muet : il n'est **jamais garanti**. L'interface ne prétend pas qu'une Session a démarré avant
la trame `ready`, et aucun Client Console n'est créé tant que la préparation n'a pas abouti.

### Vérification préalable et règle audio

Après le premier chargement du Journal — dont l'identifiant maximal fixe le repère de départ,
comme au démarrage manuel — le lancement relit l'occupation réelle, puis tente en parallèle la
reprise de la lecture et l'acquisition du micro avec une attente bornée (10 s). La lecture
n'est **pas** un préalable : un navigateur de bureau qui la retient faute de geste laisse
néanmoins ouvrir le micro, et la session démarre. Seul un micro réellement indisponible
(permission refusée, appareil absent, iOS sans geste) mène au repli. Une erreur de Journal mène
au repli plutôt qu'à un repère hasardeux.

Les reprises de contexte sont elles aussi bornées : un `resume()` qui reste en suspens ne
bloque ni la session ni le rendu. Quand la lecture ou la capture reste suspendue, la barre
vocale affiche une invite discrète « Activer le son » — jamais le ton d'un avertissement — et
le premier geste n'importe où sur la page reprend les deux contextes, sans redemander le micro
ni rouvrir de WebSocket.

L'acquisition du micro est donc anticipée pour l'essai automatique, mais **aucune trame audio
n'est envoyée avant `ready`** : la règle « le micro n'émet qu'après `ready` » reste vraie pour
le transport. Le démarrage manuel garde le geste comme déblocage immédiat de la lecture et de
la capture.

### Repli gestuel

Si la préparation du micro échoue pour une cause qu'un geste peut corriger — micro refusé ou
indisponible, page passée en arrière-plan, Journal illisible —, un écran plein « Touchez pour
parler » l'explique et propose un grand bouton « Parler ». Une lecture simplement suspendue ne
passe plus par cet écran : la session démarre et l'invite « Activer le son » suffit. Le tap du
repli emprunte le démarrage gestuel ordinaire, jamais le chemin automatique qui vient
d'échouer ; « Continuer en texte » ou Échap referme l'écran. Un navigateur sans voix ou un
contexte non sécurisé ne passe pas par ce repli : l'avertissement de refus existant s'affiche,
car un tap ne peut pas corriger la cause.

### Occupation et non-préemption

Avant toute demande de micro, le lancement relit l'occupation : si un autre Client tient une
Session ou si un Tour texte répond, un écran plein « Athena est occupée » s'affiche, sans
micro ni WebSocket. « Réessayer » relit l'occupation réelle et, si Athena est libre, emprunte
le démarrage gestuel ; il ne préempte jamais. La Session d'un autre Client reste intacte et
le Diagnostic ne montre aucun Client Console.

### Visibilité et arrière-plan

Aucune vérification préalable ni demande de micro n'a lieu tant que la page est masquée. Si
elle passe en arrière-plan pendant la préparation, les ressources sont libérées et le
lancement est abandonné. Quitter la Conversation pendant la préparation l'abandonne de la
même façon : le flux micro et le contexte de lecture préparés sont libérés, et aucune
WebSocket vocale ne s'ouvre hors écran.

### Connexion et Installation

L'intention survit à l'écran de connexion par le `from` existant, qui conserve le chemin et
la query : après connexion, elle est consommée une fois et produit le démarrage ou le repli.
Pendant l'Installation, le lien est ignoré : la Conversation reste l'écran désactivé existant,
aucun micro n'est demandé et aucune intention ne reste en attente.
