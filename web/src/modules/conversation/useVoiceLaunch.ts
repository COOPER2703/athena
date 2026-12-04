import { useCallback, useEffect, useRef, useState } from "react";
import { useLocation, useNavigate } from "react-router-dom";

import { fetchStatus } from "../../api/client";
import type { AutomaticVoiceStart } from "./VoiceProvider";
import {
  consumeVoiceLaunch,
  journalBaseline,
  voiceLaunchRequested,
} from "./voiceLaunch";
import { sessionOccupied } from "./voiceSession";

/**
 * État local du **Lancement vocal** (ADR-0027, ticket #226).
 *
 * Il est distinct de la machine à états de la Session : `preparing` ne promet
 * rien, `fallback` dit qu'aucun Client Console n'a été créé, `busy` qu'un
 * autre Client ou un Tour tient déjà Athena. Les écrans pleins de repli et
 * d'occupation ne changent que le rendu, pas ces phases.
 */
export type VoiceLaunchPhase =
  | "idle"
  | "preparing"
  | "fallback"
  | "busy"
  | "started";

/** Pourquoi le lancement s'est arrêté avant d'ouvrir la WebSocket. */
export type VoiceLaunchFailure =
  | "journal"
  | "occupancy"
  | "visibility"
  | "preparation"
  | "unsupported";

export interface VoiceLaunchState {
  phase: VoiceLaunchPhase;
  /** Renseigné pour `fallback` ; `null` pour les autres phases. */
  failure: VoiceLaunchFailure | null;
}

export const IDLE_VOICE_LAUNCH: VoiceLaunchState = {
  phase: "idle",
  failure: null,
};

export interface VoiceLaunchOptions {
  /** Le premier chargement du Journal est terminé. */
  journalReady: boolean;
  /** Le Journal a échoué : pas de repère fiable, donc pas d'auto-démarrage. */
  journalFailed: boolean;
  /** Entrées déjà lues, pour fixer le repère du Journal. */
  entries: readonly { id: number }[];
  /** Un Tour texte local est en cours : la voix ne doit pas le chevaucher. */
  busy: boolean;
  startAutomatically: (
    baselineId: number,
    signal?: AbortSignal,
  ) => Promise<AutomaticVoiceStart>;
  /** Démarrage gestuel ordinaire, emprunté par « Réessayer » si Athena est libre. */
  startManually: () => void;
}

export interface VoiceLaunchController {
  state: VoiceLaunchState;
  /** Ferme l'écran plein ; la Conversation en texte reprend la main. */
  dismiss: () => void;
  /**
   * Depuis l'écran d'occupation : relit l'occupation réelle. Si Athena est
   * libre, efface l'écran et démarre le flux gestuel (jamais le préalable
   * automatique, qui vient d'être refusé par l'occupation). Sinon, ne fait
   * rien : l'écran reste en place et la Session d'un autre Client n'est
   * jamais préemptée.
   */
  retry: () => void;
}

/**
 * Consomme une intention `?voice=1`, une seule fois.
 *
 * L'URL est nettoyée immédiatement (autres paramètres et ancre conservés) ;
 * l'intention survit en mémoire à la navigation, jamais au rechargement. Le
 * démarrage attend ensuite le premier Journal, la visibilité de la page et une
 * relecture de l'occupation réelle avant d'appeler le fournisseur vocal.
 *
 * L'effet est idempotent : un verrou synchrone protège StrictMode et les
 * re-rendus, avant même la première attente.
 */
export function useVoiceLaunch({
  journalReady,
  journalFailed,
  entries,
  busy,
  startAutomatically,
  startManually,
}: VoiceLaunchOptions): VoiceLaunchController {
  const location = useLocation();
  const navigate = useNavigate();
  const [intent, setIntent] = useState(false);
  const [state, setState] = useState<VoiceLaunchState>(IDLE_VOICE_LAUNCH);
  const [visible, setVisible] = useState(pageVisible);
  const launchedRef = useRef(false);
  const retryingRef = useRef(false);
  const launchAbortRef = useRef<AbortController | null>(null);
  const mountedRef = useRef(true);

  const busyRef = useRef(busy);
  busyRef.current = busy;
  const entriesRef = useRef(entries);
  entriesRef.current = entries;

  const requested = voiceLaunchRequested(location.search);

  // Lire et retirer le paramètre avant tout démarrage : un rechargement ou un
  // retour arrière ne trouve plus l'intention.
  useEffect(() => {
    if (!requested) {
      return;
    }
    setIntent(true);
    navigate(
      {
        pathname: location.pathname,
        search: consumeVoiceLaunch(location.search),
        hash: location.hash,
      },
      { replace: true },
    );
  }, [
    location.hash,
    location.pathname,
    location.search,
    navigate,
    requested,
  ]);

  useEffect(() => {
    const update = () => {
      setVisible(pageVisible());
    };
    update();
    document.addEventListener("visibilitychange", update);
    return () => {
      document.removeEventListener("visibilitychange", update);
    };
  }, []);

  // Quitter la Conversation pendant la préparation doit abandonner le
  // Lancement vocal : sans cela, le flux micro s'ouvrirait et la WebSocket
  // vocale partirait hors écran. Le report d'une microtâche laisse StrictMode
  // rejouer son montage avant de conclure à une vraie disparition.
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      queueMicrotask(() => {
        if (mountedRef.current) {
          return;
        }
        launchAbortRef.current?.abort();
        launchAbortRef.current = null;
      });
    };
  }, []);

  useEffect(() => {
    if (!intent || !visible || launchedRef.current) {
      return;
    }
    if (journalFailed) {
      launchedRef.current = true;
      setState({ phase: "fallback", failure: "journal" });
      return;
    }
    if (!journalReady) {
      return;
    }
    // Verrou pris avant la moindre attente : StrictMode ne peut pas demander
    // deux micros ni ouvrir deux WebSockets.
    launchedRef.current = true;
    setState({ phase: "preparing", failure: null });

    const controller = new AbortController();
    launchAbortRef.current = controller;
    const cancelled = () => controller.signal.aborted;

    void (async () => {
      const occupied = await readOccupied(busyRef.current);
      if (cancelled()) {
        return;
      }
      if (occupied === null) {
        setState({ phase: "fallback", failure: "occupancy" });
        return;
      }
      if (occupied) {
        setState({ phase: "busy", failure: null });
        return;
      }
      if (!pageVisible()) {
        setState({ phase: "fallback", failure: "visibility" });
        return;
      }

      let result: AutomaticVoiceStart;
      try {
        result = await startAutomatically(
          journalBaseline(entriesRef.current),
          controller.signal,
        );
      } catch {
        if (!cancelled()) {
          setState({ phase: "fallback", failure: "preparation" });
        }
        return;
      } finally {
        if (launchAbortRef.current === controller) {
          launchAbortRef.current = null;
        }
      }
      if (cancelled()) {
        return;
      }
      if (result.status === "started") {
        setState({ phase: "started", failure: null });
        return;
      }
      setState({
        phase: "fallback",
        failure: result.status === "unsupported" ? "unsupported" : "preparation",
      });
    })();
  }, [
    intent,
    journalFailed,
    journalReady,
    startAutomatically,
    visible,
  ]);

  const dismiss = useCallback(() => {
    setState((current) =>
      current.phase === "fallback" || current.phase === "busy"
        ? IDLE_VOICE_LAUNCH
        : current,
    );
  }, []);

  const retry = useCallback(() => {
    if (state.phase !== "busy" || retryingRef.current) {
      return;
    }
    retryingRef.current = true;
    void (async () => {
      try {
        const occupied = await readOccupied(busyRef.current);
        if (!mountedRef.current || occupied === null || occupied) {
          // Occupation illisible ou toujours prise : l'écran reste, rien n'est
          // lancé au hasard. La Session d'un autre Client n'est jamais volée.
          return;
        }
        setState(IDLE_VOICE_LAUNCH);
        startManually();
      } finally {
        retryingRef.current = false;
      }
    })();
  }, [startManually, state.phase]);

  return { state, dismiss, retry };
}

/**
 * Lit l'occupation réelle, complétée par un Tour texte local.
 *
 * `null` dit que la lecture a échoué : ni le lancement ni « Réessayer » ne
 * doivent alors décider au hasard. Le lancement et le réessai partagent cette
 * unique règle.
 */
async function readOccupied(busy: boolean): Promise<boolean | null> {
  try {
    return sessionOccupied(await fetchStatus()) || busy;
  } catch {
    return null;
  }
}

/** Visibilité de la page, sans supposer `document` hors navigateur. */
function pageVisible(): boolean {
  return typeof document === "undefined" || document.visibilityState === "visible";
}
