# Raccourci vocal iPhone

Ce guide décrit le raccourci iPhone qui ouvre la Console et tente d'y démarrer une
conversation vocale. Le comportement complet et ses limites sont dans l'ADR-0027, section
« démarrage automatique depuis un lien ».

## L'URL

Le raccourci vise la Conversation avec le paramètre d'intention :

```
webapp://athena/conversation?voice=1
```

Adaptez l'hôte (`athena`) à votre instance. L'équivalent HTTPS, utile au bureau et aux
tests navigateur, est :

```
https://<hôte>/conversation?voice=1
```

Le lien doit viser `/conversation` : la redirection de `/` vers `/conversation` ne conserve
pas la query. `voice=1` est une intention one-shot, sans rapport avec le réglage « voix »
des Réglages ; l'application le retire de l'URL dès qu'elle l'a lu.

## Créer le raccourci

1. Ouvrir l'app **Raccourcis**.
2. Créer un raccourci et ajouter l'action **Ouvrir des URL**.
3. Y coller `webapp://athena/conversation?voice=1`.
4. Nommer le raccourci, par exemple « Parler à Athena ».

C'est tout : aucune clé, aucun jeton et aucun secret ne se recopient dans le raccourci. Le
**Ticket Console** du navigateur et la permission micro restent seuls à décider si la voix
peut démarrer.

## Premier lancement

- Le raccourci ouvre la Conversation. Si le Ticket a expiré, l'écran de connexion s'affiche
  d'abord ; l'intention est conservée et rejouée après la connexion.
- iOS demande souvent un geste pour le micro et pour l'audio. Au premier lancement, la
  Console peut donc afficher l'écran plein **« Touchez pour parler »** : touchez **Parler**
  et autorisez le micro. Aucune Session n'a démarré avant ce tap.
- Si un autre appareil tient déjà une Session, ou si une réponse texte est en cours, la
  Console affiche **« Athena est occupée »** avec **Réessayer**. Elle ne demande pas le micro
  et ne prend jamais la Session d'un autre Client.

## Lancements suivants

Selon le navigateur et la permission déjà accordée, le raccourci peut démarrer la
conversation sans tap. **Ce n'est pas garanti** : iOS WebKit peut encore exiger un geste, au
quel cas l'écran « Touchez pour parler » reste le chemin normal. La Console ne prétend jamais
qu'une conversation a commencé avant d'avoir reçu la confirmation du serveur.

Le paramètre est consommé une fois : un rechargement ou un retour arrière ne relance pas la
voix. Relancer le raccourci ajoute de nouveau `voice=1` et produit une nouvelle intention.

## Bureau

Sur un navigateur de bureau, le lien peut démarrer l'enregistrement sans clic dès que le micro
est autorisé. Si le navigateur retient encore la lecture audio faute de geste, la session
démarre quand même et la barre vocale propose **« Activer le son »** : un seul clic débloque
le son et le micro, sans écran d'avertissement. Autoriser le son du site dans le navigateur
(Chrome : Paramètres des sites → Son → Autoriser) supprime ce dernier clic aux visites
suivantes.

## Tests et limites

Le scheme `webapp://` n'est pas testable dans Playwright. Les parcours de bout en bout
utilisent l'URL HTTPS équivalente (`web/e2e/voiceLaunch.spec.ts`) ; la vérification depuis le
raccourci iPhone reste manuelle. Pendant l'Installation, le lien est ignoré et aucune voix ne
démarre.
