/**
 * Occupations d'Athena vues par `GET /api/status`.
 *
 * Module **pur** : il ne lit qu'un instantané brut. Une Session vocale se
 * reconnaît à son `session_id` ; un Tour texte ne crée aucune Session, même
 * quand l'état du noyau est `LiveActive` (ADR-0024). La Conversation s'en sert
 * pour prévenir qu'un message risque d'être refusé, jamais pour bloquer
 * l'envoi : le refus `busy` reste la seule autorité.
 *
 * La Session portée par le **Client Console** ne compte pas : la Console
 * s'avertirait elle-même de sa propre conversation. Le champ `session.console`
 * le dit, sans comparer un nom affiché (ADR-0027) ; il vaut vrai dès
 * l'acceptation de la WebSocket, d'où l'exigence d'un `session_id` visible.
 */

/** L'état du noyau au Repos, seul moment où un Lancement vocal peut partir. */
const IDLE_SESSION_STATE = "Idle";

/** Vue typée et minimale d'un instantané de Session, sans cast répété. */
interface SessionSnapshot {
  state?: unknown;
  session_id?: unknown;
  console?: unknown;
}

function sessionSnapshot(status: unknown): SessionSnapshot | null {
  if (typeof status !== "object" || status === null) {
    return null;
  }
  const session = (status as { session?: unknown }).session;
  if (typeof session !== "object" || session === null) {
    return null;
  }
  return session as SessionSnapshot;
}

function isIdle(snapshot: SessionSnapshot): boolean {
  return snapshot.state === IDLE_SESSION_STATE;
}

export function voiceSessionActive(status: unknown): boolean {
  const session = sessionSnapshot(status);
  if (session === null) {
    return false;
  }
  const sessionId = session.session_id;
  if (typeof sessionId !== "string" || sessionId === "") {
    return false;
  }
  return session.console !== true;
}

/**
 * Vrai dès que le noyau n'est plus au Repos, même avant qu'une Session n'ait
 * un identifiant.
 *
 * Au **Lancement vocal**, un Tour en cours et une Session en cours occupent
 * tous deux la place : le serveur refuserait de toute façon. La règle est donc
 * plus large que `voiceSessionActive`, qui sert seulement à avertir du texte
 * pendant une Session vocale et doit ignorer le Tour local (ADR-0024).
 */
export function sessionOccupied(status: unknown): boolean {
  const session = sessionSnapshot(status);
  if (session === null) {
    return false;
  }
  const state = session.state;
  return typeof state === "string" && state !== "" && !isIdle(session);
}
