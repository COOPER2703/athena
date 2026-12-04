/**
 * Lancement vocal : le contrat du lien one-shot `?voice=1`.
 *
 * Module **pur** : il lit et réécrit une query, et calcule le repère du
 * Journal. Il ne touche ni au routeur, ni au micro, ni au serveur. Le lien
 * n'exprime qu'une intention (ADR-0027) ; la Session, elle, n'existe qu'après
 * une vérification préalable réussie.
 */

/** Paramètre porteur de l'intention ; la valeur doit valoir exactement `1`. */
export const VOICE_LAUNCH_PARAM = "voice";

/** Vrai si cette query exprime une intention de Lancement vocal. */
export function voiceLaunchRequested(search: string): boolean {
  return new URLSearchParams(search).get(VOICE_LAUNCH_PARAM) === "1";
}

/**
 * Query sans le paramètre d'intention, les autres conservés tels quels.
 *
 * `URLSearchParams` réordonne rarement, mais une query déjà propre garde sa
 * forme d'origine : l'appel n'est pas une normalisation générale de l'URL.
 */
export function consumeVoiceLaunch(search: string): string {
  const params = new URLSearchParams(search);
  if (!params.has(VOICE_LAUNCH_PARAM)) {
    return search;
  }
  params.delete(VOICE_LAUNCH_PARAM);
  const rest = params.toString();
  return rest === "" ? "" : `?${rest}`;
}

/** Identifiant maximal du Journal déjà lu, ou zéro pour un fil vide. */
export function journalBaseline(entries: readonly { id: number }[]): number {
  return entries.reduce((max, entry) => Math.max(max, entry.id), 0);
}
