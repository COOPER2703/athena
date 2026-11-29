# Function calling texte via une API compatible OpenAI

> Recherche pour le ticket #201, enfant de la carte #200. Sources primaires consultées le
> **2026-11-29** ; versions des SDK relevées sur PyPI le même jour.

## 1. Recommandation

**Retenir le SDK officiel `openai`** (version 3.60.0, publiée le 2026-11-26, Python ≥ 3.10)
et parler **Chat Completions** (`client.chat.completions.create`) avec `AsyncOpenAI`.

C'est le dénominateur commun le plus uniforme entre OpenAI, vLLM, Ollama, LM Studio et
OpenRouter : même forme `tools` / `tool_calls`, même boucle, même SDK, un simple `base_url`
à changer.
Le SDK est généré depuis la spécification OpenAPI d'OpenAI, fournit les types des appels de
Tools, les erreurs typées, les retries et les timeouts, et s'appuie sur HTTPX2 — déjà une
dépendance d'Athena (`httpx2>=2.16`).

À écarter pour le transport :

- **`google-genai`** (3.6.1) parle le protocole Gemini, pas le schéma Chat Completions ; il
  reste le SDK de la Connexion Live et de Gemini, pas celui d'un endpoint générique.
- **`litellm`** normalise les fournisseurs mais ajoute une grosse dépendance et masque
  précisément les différences de capacités qu'il faut sonder. À garder comme plan B si un
  fournisseur précis dévie trop.

Épingler `openai>=3.60,<4` : le SDK suit SemVer mais autorise des ruptures de types en
mineure ; une borne majeure évite une surprise de mise à jour.

**Chat Completions plutôt que Responses pour la v1.** Responses est désormais l'API
principale d'OpenAI et est aussi servi par vLLM, Ollama, LM Studio et OpenRouter, mais avec
des profondeurs différentes (Ollama ne sert que le mode sans état, par exemple). Chat
Completions reste la surface la plus uniforme pour un sous-agent de fond qui tient lui-même
sa boucle et son état. Limite à assumer : les modèles OpenAI les plus récents (GPT-6 Astra,
GPT-6.1 Sol) **exigent Responses pour le tool calling** ; un profil OpenAI-cloud devra soit
basculer sur Responses, soit choisir un modèle Chat Completions (GPT-5.6 Terra dans les
exemples officiels).

## 2. Matrice de compatibilité (au 2026-11-29)

| Surface | Chat Completions | `tools` | `tool_choice` | Appels parallèles | Streaming des tool calls | `response_format` JSON Schema |
| --- | --- | --- | --- | --- | --- | --- |
| **OpenAI** | ✅ | ✅ | `none` / `auto` / `required` / nommé | ✅ (`parallel_tool_calls`) | ✅ | ✅, sous-ensemble strict |
| **vLLM** | ✅ | ✅ avec `--enable-auto-tool-choice` **et** `--tool-call-parser` | `auto` / `required` / nommé / `none` | ⚠️ `parallel_tool_calls` honoré, qualité selon le modèle | ✅ selon le parser | ✅ (`response_format: json_schema`) |
| **Ollama** | ✅ | ✅ | ❌ non listé dans les champs supportés | ⚠️ documenté côté API native, dépend du modèle | ✅ (accumuler les deltas) | ✅ via `response_format` ; ❌ sur Ollama Cloud |
| **LM Studio** | ✅ | ✅ | ⚠️ non documenté | ⚠️ dépend du modèle | ✅ (accumuler les deltas) | ⚠️ selon le modèle ; < 7B souvent inapte |
| **OpenRouter** | ✅ | ✅ selon le modèle | ⚠️ accepté, selon le provider | ⚠️ selon le provider | ✅ | ✅ selon l'endpoint |

Précisions qui comptent pour le code :

- **vLLM** : sans parser chargé, un `tool_choice` nommé ou `required` renvoie **HTTP 400**,
  et `auto` ne peut alors pas extraire les appels. Le premier appel nommé compile un
  FSM de structured output : « several seconds of latency (or more) » avant cache.
- **Ollama** : `tool_choice` n'est pas dans la table des champs supportés ; ne jamais en
  dépendre pour prouver le function calling. L'API native documente les appels parallèles,
  mais le résultat reste dépendant du modèle.
- **LM Studio** : **tous** les modèles ont au moins un « default tool use » (prompt système
  imposé). Si le modèle produit un appel mal formé, LM Studio le laisse dans `content` au
  lieu de `tool_calls` : un `200` ne prouve donc rien.
- **OpenRouter** : la disponibilité des Tools est par modèle **et** par endpoint ; le routage
  par défaut fait un « best effort » vers les providers qui supportent les Tools. Filtrer
  avec `provider.require_parameters: true`.

## 3. La boucle Tool

Invariants à respecter, quel que soit l'endpoint :

1. Renvoyer au modèle le message `assistant` **avec ses `tool_calls` d'origine**, pas
   seulement son texte.
2. Ajouter **un message `role: "tool"` par `tool_call_id`**, dans le même ordre ; les appels
   parallèles en exigent un par appel.
3. `arguments` est une **chaîne JSON** : la parser, la valider contre le schéma, et refuser
   ou réparer avant d'exécuter. OpenAI documente explicitement qu'elle peut être invalide ou
   contenir des paramètres hallucinés.
4. Un Tool en erreur renvoie un résultat d'erreur structuré au modèle, pas une exception qui
   tue le run : le modèle peut se corriger.
5. Borner : nombre d'étapes, budget de tokens, date limite murale, annulation.
6. Se fier à `message.tool_calls`, pas seulement à `finish_reason` : certains serveurs
   laissent `finish_reason` à `stop` ou l'omettent.

```python
import json
from openai import AsyncOpenAI

client = AsyncOpenAI(
    base_url="http://127.0.0.1:8000/v1",
    api_key="dummy",              # ignoré par vLLM/Ollama/LM Studio, requis par le SDK
    timeout=120.0,
    max_retries=2,
)

TOOLS = [{
    "type": "function",
    "function": {
        "name": "web_search",
        "description": "Cherche sur le web et rend des résultats bruts.",
        "parameters": {
            "type": "object",
            "properties": {"query": {"type": "string"}},
            "required": ["query"],
            "additionalProperties": False,
        },
    },
}]

messages = [
    {"role": "system", "content": SYSTEM_PROMPT},
    {"role": "user", "content": event_block},   # contenu externe borné, non fiable
]

for step in range(MAX_STEPS):
    response = await client.chat.completions.create(
        model=model,
        messages=messages,
        tools=TOOLS,
        tool_choice="auto",
        parallel_tool_calls=True,
        max_tokens=1024,
        temperature=0.2,
    )
    message = response.choices[0].message

    messages.append({
        "role": "assistant",
        "content": message.content or "",
        "tool_calls": [
            {
                "id": call.id,
                "type": "function",
                "function": {
                    "name": call.function.name,
                    "arguments": call.function.arguments,
                },
            }
            for call in (message.tool_calls or [])
        ],
    })

    if not message.tool_calls:
        return message.content or ""

    for call in message.tool_calls:
        try:
            args = json.loads(call.function.arguments or "{}")
            result = await dispatch(call.function.name, args)
            payload = {"ok": True, "result": result}
        except Exception as exc:
            payload = {"ok": False, "error": str(exc)}
        messages.append({
            "role": "tool",
            "tool_call_id": call.id,
            "content": json.dumps(payload, ensure_ascii=False),
        })

raise BudgetExceeded("nombre d'étapes ou budget de tokens dépassé")
```

## 4. Streaming, appels parallèles, schémas JSON

**Streaming.** Les appels de Tools arrivent en deltas : `id` et `name` dans le premier
delta, `arguments` concaténés morceau par morceau, indexés par `delta.tool_calls[].index`.
Il faut accumuler par index puis exécuter à la fin. Pour un run de fond, le non-streaming
est plus simple ; le streaming sert surtout à détecter un blocage (timeout sur le premier
token) et à éviter les coupures de proxy sur les longues sorties. `stream_options:
{"include_usage": true}` donne l'usage final ; Ollama le supporte, les autres peuvent
l'ignorer. Le SDK **ne retente pas** un stream automatiquement.

**Appels parallèles.** Le modèle peut renvoyer 0, 1 ou N appels. `parallel_tool_calls` vaut
`true` par défaut ; le passer à `false` garantit zéro ou un appel, ce qui est préférable si
les Tools ont des effets de bord et que l'ordre compte. vLLM honore `false` ; Ollama et LM
Studio dépendent du modèle ; OpenRouter du provider.

**Schémas JSON.** Deux choses différentes :

- le schéma `parameters` de chaque Tool, qui décrit les arguments — c'est le contrat dont la
  boucle a besoin ;
- `response_format: {"type": "json_schema", ...}`, qui contraint la **réponse finale** —
  utile pour un rapport structuré, mais **non portable** : OpenAI n'accepte qu'un
  sous-ensemble strict (`additionalProperties: false`, tous les champs `required`, optionnel
  = type `null`), vLLM le sert via son backend de structured outputs, Ollama Cloud ne le
  supporte pas, LM Studio estime que les modèles < 7B échouent souvent, OpenRouter le
  supporte endpoint par endpoint.

Recommandation : ne pas mettre le schéma JSON de sortie dans le contrat du sous-agent.
Sonder la capacité, l'utiliser quand elle existe, et sinon valider la sortie en Python
(Pydantic).

## 5. Limites de tokens, timeouts, erreurs

**Tokens.**

- Les définitions de Tools sont injectées dans le message système et **facturées comme des
  tokens d'entrée**. Elles comptent donc dans la fenêtre. Garder un jeu initial petit
  (l'OpenAI recommande moins de 20 Tools au départ) et charger le reste par lot ou par
  événement.
- La fenêtre est celle du modèle **et** du serveur : Ollama ne permet pas de la régler par
  l'API OpenAI (il faut un Modelfile avec `PARAMETER num_ctx`), vLLM sert la fenêtre
  configurée au lancement, OpenRouter renvoie `400 context_length_exceeded` quand
  l'ensemble entrée + sortie dépasse.
- Ne pas compter sur `tiktoken` pour un modèle local : le tokenizer n'est pas le même.
  Utiliser `usage` quand il est présent, sinon estimer large.
- `max_tokens` est le champ portable ; `max_completion_tokens` est la forme OpenAI récente
  (et les tokens de raisonnement comptent dedans). Un profil OpenAI de raisonnement devra
  utiliser le second ; les serveurs auto-hébergés documentent surtout le premier.
- Un modèle de raisonnement peut consommer tout `max_tokens` en raisonnement et rendre un
  `content` vide avec `finish_reason: "length"` : retenter ne sert à rien, il faut augmenter
  le budget ou brider le raisonnement.

**Timeouts.** Le SDK `openai` a un timeout par défaut de **10 minutes** et **2 retries**
automatiques sur erreur de connexion, 408, 409, 429 et ≥ 500. Pour un sous-agent :

- timeout par requête de 60–180 s (`connect` court, `read` plus long) ;
- date limite globale du run (par exemple 5 min) via `asyncio.timeout` ;
- `max_retries=2` suffit ; les retries du SDK ne couvrent pas les streams.

**Erreurs.** Distinguer quatre familles :

| Famille | Exemples | Conduite |
| --- | --- | --- |
| Configuration | `401`, `403`, `404` (modèle inconnu chez vLLM), `400` paramètre non supporté | Ne pas retenter ; message français, configuration à corriger |
| Capacité | `429`, `402` (crédits OpenRouter), `5xx`, timeout | Retenter avec backoff et jitter, respecter `Retry-After` ; plafonner |
| Contenu | `context_length_exceeded`, refus, `content_filter` | Réduire le contexte ou changer de modèle ; tracer |
| Protocole | `200` avec un corps `error`, erreur mi-stream, `tool_calls` vides alors qu'on attendait un appel | Traiter comme un échec du run, pas comme un succès |

OpenRouter est un cas à part : une erreur du provider peut arriver dans un **HTTP 200**
(corps ou événement SSE), après que les en-têtes ont été envoyés. Vérifier le corps même
sur un `200`, et lire `error.metadata.error_type` plutôt que le seul statut.

Après un effet de bord (un Tool qui a déjà agi), ne pas rejouer aveuglément : soit le Tool
est idempotent, soit le run est repris à partir d'un journal, soit il est marqué en échec et
signalé. Un retry de chat completion est sûr tant qu'aucun Tool n'a été exécuté.

## 6. Coût et latence d'un run de fond typique

Ordre de grandeur, pas une mesure. Hypothèses : 3 appels au modèle (analyse → 1–2 Tools →
rapport), contexte cumulé ~15 000 tokens d'entrée, ~2 200 tokens de sortie, aucun
raisonnement long.

`coût = Σ (tokens_entrée × prix_entrée + tokens_sortie × prix_sortie) + coût des Tools`

| Profil | Prix (entrée / sortie, par 1M) | Coût du run |
| --- | --- | --- |
| Cloud économique, ex. Gemini 3.5 Flash-Lite | 0,30 $ / 2,50 $ | ~0,010 $ |
| Cloud milieu de gamme, ex. 3 $ / 15 $ | 3,00 $ / 15,00 $ | ~0,078 $ |
| Auto-hébergé (vLLM/Ollama/LM Studio) | 0 $ marginal | 0 $ + matériel et occupation |

Le vrai risque n'est pas le run unitaire, c'est **volume × fan-out** : un pool de N
sous-agents multiplie le coût, et un modèle local sature vite (Ollama sérialise souvent ; un
seul GPU vLLM batche mais finit par faire la queue). D'où : sémaphore par endpoint, budget
par run, quota par Source. Le Tool de recherche a en plus son propre coût (API Tavily) et sa
propre latence, hors tokens : compter 1 à 3 appels par run.

Latence : `TTFT + tokens_sortie / débit`, par appel. Avec 3 appels, un TTFT de 0,5–2 s et
50–100 tokens/s en sortie, on obtient ~25–50 s dans le cloud, hors Tools. En local, compter
30 s à plusieurs minutes selon le modèle et le matériel ; sur les gros contextes,
OpenRouter documente 5–10 s de préfill en plus par étape sans cache. Le parallélisme
augmente le débit, pas la latence d'un run donné.

## 7. Valider un endpoint à l'enregistrement

Le précédent d'Athena est la clé Gemini : un appel réel, bon marché, avant enregistrement
(`server/adapters/gemini/validation.py`, ADR-0025). Pour un endpoint compatible OpenAI, un
`GET /v1/models` ou un simple « ping » ne suffit pas : il faut **provoquer un vrai
`tool_calls`**.

Sonde proposée :

```python
PROBE = [{
    "type": "function",
    "function": {
        "name": "athena_probe",
        "description": "Sonde de protocole. Appelle cette fonction avec le nonce fourni.",
        "parameters": {
            "type": "object",
            "properties": {"nonce": {"type": "string"}},
            "required": ["nonce"],
            "additionalProperties": False,
        },
    },
}]

async def probe(client, model, nonce):
    request = dict(
        model=model,
        messages=[
            {"role": "system", "content":
             "Tu es une sonde de protocole. Tu dois appeler athena_probe avec le nonce exact. "
             "Ne réponds jamais en texte."},
            {"role": "user", "content": f"nonce={nonce}"},
        ],
        tools=PROBE,
        tool_choice={"type": "function", "function": {"name": "athena_probe"}},
        max_tokens=64,
        temperature=0,
    )
    try:
        response = await client.chat.completions.create(**request)
    except openai.BadRequestError:
        # tool_choice nommé non supporté (Ollama) : repli explicite
        request["tool_choice"] = "auto"
        response = await client.chat.completions.create(**request)

    calls = response.choices[0].message.tool_calls or []
    assert len(calls) == 1, "aucun tool_calls : function calling non prouvé"
    call = calls[0]
    assert call.function.name == "athena_probe"
    args = json.loads(call.function.arguments or "{}")
    assert args.get("nonce") == nonce, "le modèle n'a pas lu le nonce"
```

Points de conception :

- **Nonce aléatoire** : un « ok » fixe pourrait être halluciné ou mis en cache ; le nonce
  prouve que le modèle a lu la consigne et l'a recopiée dans les arguments.
- **`tool_choice` nommé d'abord**, repli `auto` si l'endpoint le refuse : Ollama ne liste
  pas `tool_choice` ; vLLM exige un parser pour le nommé. Deux appels au maximum.
- **Timeout 30–60 s** : le premier appel nommé de vLLM compile un FSM et peut prendre
  plusieurs secondes, voire plus.
- **Zéro retry** sur la sonde : on veut un diagnostic net, pas une attente.
- **Coût** : ~150 tokens d'entrée et ~20 de sortie, négligeable.
- **Ce que la sonde prouve** : le schéma, l'authentification, le modèle, la capacité à
  émettre un `tool_calls` valide. **Ce qu'elle ne prouve pas** : la qualité du modèle, le
  parallel calling, le JSON Schema de sortie, la tenue en charge.
- **Sonder en plus, sans bloquer** : `parallel_tool_calls`, `response_format: json_schema`,
  la présence de `usage` en streaming. Enregistrer le profil de capacités (nom du modèle,
  URL, horodatage, version de sonde) pour que l'adaptateur sache quoi envoyer.
- **Échec = pas d'enregistrement** (faute fermée), avec un message français qui ne contient
  ni la clé, ni l'URL complète, ni le corps de la réponse distante.
- **URL** : n'accepter que `http(s)`, refuser `userinfo`, query et fragment ; HTTPS exigé
  hors boucle locale. Le serveur va émettre une requête vers cette URL : traiter le risque
  SSRF (pas de `file://`, pas d'adresse de métadonnées cloud).
- **Secret** : réutiliser `SecretStore` (écriture seule), un nom par endpoint, jamais
  réaffiché. Un changement d'URL ou de modèle invalide le profil et rejoue la sonde.

## 8. Pièges de compatibilité

**vLLM**

- Oublier `--enable-auto-tool-choice` ou `--tool-call-parser` : l'endpoint répond, mais ne
  produit pas de `tool_calls`. C'est le piège n° 1.
- Parser inadapté au modèle : appels mal parsés, arguments incorrects, appels perdus.
- `tool_choice` nommé/`required` sans parser : `400`.
- Premier appel nommé lent (compilation du FSM).
- `user` est ignoré ; `parallel_tool_calls=false` garantit 0 ou 1, `true` ne garantit pas
  plus d'un appel.

**Ollama**

- `tool_choice` absent des champs supportés : ne pas concevoir la boucle autour de
  `required`.
- Ollama Cloud ne supporte ni les sorties structurées, ni le Responses avec état, ni le
  rejeu d'appels de Tools libres.
- La taille de contexte ne se règle pas par l'API OpenAI : Modelfile + `PARAMETER num_ctx`.
- L'API native rend `arguments` comme un objet ; la peau OpenAI rend une chaîne JSON. Le
  code doit gérer la seconde.

**LM Studio**

- Tous les modèles « supportent » les Tools via un format par défaut ; un appel mal formé
  atterrit dans `content`, pas dans `tool_calls`.
- Les petits modèles et les modèles non entraînés aux Tools échouent souvent.
- Le JSON Schema est souvent inexploitable en dessous de 7B, et pas garanti au-dessus.

**OpenRouter**

- Support des Tools par modèle **et** par endpoint ; utiliser
  `provider.require_parameters: true`.
- Erreur dans un `200`, ou en cours de stream : inspecter le corps et les événements.
- Le routage peut changer de provider en cours de conversation (`:nitro`, `:floor`,
  Auto Exacto) : la stabilité du cache et des Tools n'est pas garantie.
- `402` crédits, `429` avec `Retry-After`, `503` si aucun provider ne satisfait les
  préférences.

**OpenAI**

- Les modèles les plus récents (GPT-6 Astra, GPT-6.1 Sol) exigent Responses pour le tool
  calling ; Chat Completions ne suffit pas pour eux.
- Chat Completions est **non strict par défaut** ; `strict: true` impose le sous-ensemble
  (`additionalProperties: false`, tous les champs requis, optionnel = `null`).
- `max_tokens` est déprécié pour les modèles de raisonnement ; `developer` remplace
  `system` sur les modèles récents.

**Transverse**

- `system` vs `developer` : les serveurs auto-hébergés comprennent `system` ; envoyer
  `developer` peut être rejeté ou ignoré. Utiliser `system`, avec un profil OpenAI-cloud
  séparé si besoin.
- Nom de Tool : `a-zA-Z0-9_-`, 64 caractères maximum. Les noms de plugins avec `.` ou `:`
  doivent être normalisés.
- `arguments` vide (`""`) pour un Tool sans paramètre : parser comme `{}`.
- `content` nul dans le message assistant avec `tool_calls` : certains serveurs préfèrent
  `""` ; normaliser.
- `finish_reason` non fiable ; `usage` parfois absent ; tokenizer non portable.
- Un modèle peut « répondre » qu'il appelle un Tool sans émettre de `tool_calls` : traiter
  comme un échec de protocole, pas comme une réponse.
- Les résultats de Tools sont du contenu non fiable : les garder dans le bloc borné et ne
  jamais exécuter un argument sans validation ni liste blanche.

## 9. Conséquences pour la carte #200

La décision « modèle texte configurable via une API compatible OpenAI, function calling
exigé » est **réalisable** avec le SDK `openai` et Chat Completions. Le pool de sous-agents
l'est aussi, à condition de le borner par endpoint.

Points à préciser dans la spec, sans contredire la carte :

1. **« Function calling exigé » doit signifier « `tools` supportés »**, pas
   « `tool_choice=required` » : Ollama ne supporte pas `tool_choice` et serait exclu pour
   une mauvaise raison.
2. **« API compatible OpenAI » doit être précisé en Chat Completions + `tools`**. Si
   OpenAI-cloud avec les modèles les plus récents est dans le périmètre, il faut un profil
   Responses (ou un modèle Chat Completions), sinon le function calling échouera.
3. **Le pool doit porter une concurrence par endpoint et un budget par run** (étapes,
   tokens, durée). Sinon le coût et la file d'attente explosent, surtout en local.
4. **La sonde d'enregistrement est obligatoire** : un `200` ou un `/v1/models` ne prouve
   pas le function calling. C'est le pendant exact de la validation de la clé Gemini.
5. **Le JSON Schema de sortie est une capacité optionnelle**, pas le contrat central : il
   n'est pas portable (Ollama Cloud, petits modèles LM Studio, endpoints OpenRouter).

Aucune de ces lignes ne contredit le cadrage de #200 ; les points 1 et 2 sont des
clarifications à inscrire dans la spec avant de coder.

## 10. Sources

Consultées le 2026-11-29.

**SDK et OpenAI**

- Dépôt et README du SDK Python officiel : <https://github.com/openai/openai-python>
  (version 3.60.0, publiée le 2026-11-26, Python ≥ 3.10 ; timeouts 10 min, 2 retries,
  streams non retentés).
- PyPI `openai` : <https://pypi.org/project/openai/>.
- Guide Function calling : <https://platform.openai.com/docs/guides/function-calling>
  (boucle en 5 étapes, mode strict, appels parallèles, streaming, coût des définitions en
  tokens d'entrée, GPT-6 Astra/Sol → Responses).
- Référence Chat Completions : <https://platform.openai.com/docs/api-reference/chat/create>
  (`tools`, `tool_choice`, `parallel_tool_calls`, `max_tokens` vs
  `max_completion_tokens`, `stream_options`).
- Guide Structured Outputs : <https://platform.openai.com/docs/guides/structured-outputs>
  (sous-ensemble JSON Schema, `strict`, refus).

**vLLM**

- Tool Calling : <https://docs.vllm.ai/en/latest/features/tool_calling.html> (page datée du
  2026-11-25 ; flags, parsers, `tool_choice`, premier appel nommé lent, limites par modèle).
- Serveur compatible OpenAI :
  <https://docs.vllm.ai/en/latest/serving/online_serving/openai_compatible_server.html>
  (page datée du 2026-11-27 ; `parallel_tool_calls`, `user` ignoré, `response_format`,
  `structured_outputs`, 404 modèle inconnu).

**Ollama**

- Compatibilité OpenAI : <https://docs.ollama.com/api/openai-compatibility> (champs
  supportés, `tool_choice` absent, `max_tokens`, `stream_options.include_usage`, contexte
  via Modelfile, limites du cloud).
- Tool calling : <https://docs.ollama.com/capabilities/tool-calling> (appels simples,
  parallèles, streaming, boucle).
- Structured Outputs : <https://docs.ollama.com/capabilities/structured-outputs> (schéma
  via `format`, `response_format`, cloud non supporté).

**LM Studio**

- Endpoints OpenAI : <https://lmstudio.ai/docs/developer/openai-compat>.
- Tool Use : <https://lmstudio.ai/docs/developer/openai-compat/tools> (« native » vs
  « default », échec de parsing → `content`, streaming des deltas).
- Structured Output : <https://lmstudio.ai/docs/developer/openai-compat/structured-output>
  (grammar sampling, limites des petits modèles).

**OpenRouter**

- Tool Calling : <https://openrouter.ai/docs/guides/features/tool-calling> (interface
  normalisée, Chat Completions et Responses, `tools` à chaque requête).
- Routage provider : <https://openrouter.ai/docs/guides/routing/provider-selection>
  (`require_parameters`, best effort pour les Tools, tri, bascule de provider).
- Structured Outputs : <https://openrouter.ai/docs/guides/features/structured-outputs>
  (support par endpoint, `strict` variable).
- Erreurs : <https://openrouter.ai/docs/api_reference/errors-and-debugging> (200 avec
  erreur, erreurs mi-stream, `error_type`, `context_length_exceeded`, `Retry-After`, 402).
- Latence : <https://openrouter.ai/docs/guides/best-practices/latency-and-performance>
  (formule TTFT + streaming, préfill 5–10 s sur gros contextes, cache).

**Prix**

- Gemini Developer API pricing : <https://ai.google.dev/gemini-api/docs/pricing>
  (Gemini 3.5 Flash-Lite : 0,30 $ / 2,50 $ par 1M tokens, consulté le 2026-11-29).
