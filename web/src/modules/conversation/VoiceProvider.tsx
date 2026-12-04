import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";

import { describeCode } from "../../api/errors";
import { connectVoice, type VoiceConnection } from "../../api/voice";
import {
  acquireMicrophone,
  CaptureError,
  MICROPHONE_TIMEOUT_MS,
  prepareCaptureContext,
  releaseCaptureContext,
  startCapture,
  voiceSupport,
  type CaptureFailureCode,
  type VoiceCapture,
} from "./capture";
import { useAudioPlayer } from "./useAudioPlayer";
import {
  applyVoiceEvent,
  bargeInDetected,
  idleVoice,
  voiceBarVisible,
  type VoiceEvent,
  type VoiceState,
} from "./voice";

/** Résultat d'un démarrage automatique, sans geste de l'utilisateur. */
export type AutomaticVoiceStart =
  | { status: "started" }
  /** Lecture ou micro indisponible : rien n'a été créé, le repli peut agir. */
  | { status: "blocked" }
  /** Navigateur non supporté ou contexte non sûr : le refus existant est affiché. */
  | { status: "unsupported"; code: CaptureFailureCode };

/**
 * Délai maximal accordé à la reprise de la lecture avant d'ouvrir la session.
 *
 * Sans geste, un navigateur peut laisser `resume()` en suspens. Le lancement ne
 * doit pas rester bloqué : la session démarre et un geste débloquera le son.
 */
const PLAYBACK_PREPARE_TIMEOUT_MS = 1_200;

/** Ce que la coquille et la Conversation consomment de la voix. */
export interface VoiceConversation {
  state: VoiceState;
  /**
   * Un tap démarre la conversation (jamais de push-to-talk ni de Wake word).
   * `baselineId` est l'identifiant maximal du Journal déjà lu : le fil s'en
   * sert pour ne pas confondre une parole ancienne avec un mot en direct.
   */
  start(baselineId: number): void;
  /**
   * Démarre sans geste : vérifie la lecture, acquiert le micro et ouvre le
   * graphe de capture **avant** toute WebSocket. Un échec ne crée aucun Client
   * Console ni Session ; le repli gestuel garde la main.
   *
   * `signal` abandonne une préparation en cours — navigation hors de la
   * Conversation, démontage — en libérant flux, capture et lecture.
   */
  startAutomatically(
    baselineId: number,
    signal?: AbortSignal,
  ): Promise<AutomaticVoiceStart>;
  /** La croix termine et rend la barre de saisie. */
  stop(): void;
  /** « Reprendre » après une coupure, avec le micro déjà ouvert. */
  resume(): void;
  /** Ferme le bandeau d'une conversation terminée ou refusée. */
  dismiss(): void;
  /** Oublie les `drop` premières lignes, reprises par la relecture du fil. */
  settle(drop: number): void;
  /** Niveau RMS du micro pour l'onde, ou `null` si l'analyse est indisponible. */
  getLevel(): number | null;
  /**
   * Vrai quand le navigateur retient la lecture ou le micro faute de geste.
   * La session tourne quand même ; un tap débloque le son et la capture.
   */
  needsGesture: boolean;
  /** Depuis un geste : reprend la lecture et la capture suspendues. */
  enableAudio(): void;
}

const VoiceContext = createContext<VoiceConversation | null>(null);

/** Délai court avant la tentative automatique : le serveur a déjà refermé. */
const RECONNECT_DELAY_MS = 400;

/**
 * La conversation vocale vit **au-dessus du routeur**.
 *
 * Changer de zone ne démonte ni le socket, ni le micro, ni le lecteur audio :
 * seule cette coquille les possède. Elle ne démarre jamais toute seule et ne
 * demande le micro qu'après la trame `ready` ; une reprise réutilise le flux
 * déjà obtenu, sans nouvelle permission (ADR-0027).
 *
 * `active` suit le Ticket Console : hors application, le fournisseur reste
 * monté (le routeur ne se remonte pas) mais libère micro, socket et lecture.
 */
export function VoiceProvider({
  active,
  children,
}: {
  active: boolean;
  children: ReactNode;
}) {
  const [state, setState] = useState<VoiceState>(idleVoice);
  const [needsGesture, setNeedsGesture] = useState(false);
  const stateRef = useRef<VoiceState>(state);
  const socketRef = useRef<VoiceConnection | null>(null);
  const socketReadyRef = useRef(false);
  const captureRef = useRef<VoiceCapture | null>(null);
  const preparedContextRef = useRef<AudioContext | null>(null);
  const generationRef = useRef(0);
  const reconnectTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const bargeSamplesRef = useRef(0);
  const bargeStoppedRef = useRef(false);
  const openSocketRef = useRef<(mode: "start" | "reconnect") => void>(
    () => undefined,
  );
  const player = useAudioPlayer();

  const apply = useCallback((event: VoiceEvent): VoiceState => {
    const next = applyVoiceEvent(stateRef.current, event);
    if (next !== stateRef.current) {
      stateRef.current = next;
      setState(next);
    }
    return next;
  }, []);

  const clearReconnect = useCallback(() => {
    if (reconnectTimerRef.current !== null) {
      clearTimeout(reconnectTimerRef.current);
      reconnectTimerRef.current = null;
    }
  }, []);

  const stopCapture = useCallback(() => {
    const capture = captureRef.current;
    captureRef.current = null;
    capture?.stop();
  }, []);

  const releasePrepared = useCallback(() => {
    const context = preparedContextRef.current;
    preparedContextRef.current = null;
    releaseCaptureContext(context);
  }, []);

  const closeSocket = useCallback(() => {
    // Toute trame tardive du socket précédent est ignorée : une reprise crée
    // un nouveau numéro de génération.
    generationRef.current += 1;
    socketReadyRef.current = false;
    const socket = socketRef.current;
    socketRef.current = null;
    socket?.close();
  }, []);

  /** Fin annoncée, croix ou panne : plus de socket, plus de micro, plus d'audio. */
  const finish = useCallback(
    (event: VoiceEvent) => {
      clearReconnect();
      closeSocket();
      player.stop();
      stopCapture();
      releasePrepared();
      setNeedsGesture(false);
      apply(event);
    },
    [apply, clearReconnect, closeSocket, player, releasePrepared, stopCapture],
  );

  const beginCapture = useCallback(
    (generation: number) => {
      const context = preparedContextRef.current;
      void startCapture({
        context,
        onFrame: (pcm) => {
          if (generation !== generationRef.current || !socketReadyRef.current) {
            return;
          }
          socketRef.current?.send(pcm);
        },
      })
        .then((capture) => {
          if (preparedContextRef.current === context) {
            preparedContextRef.current = null;
          }
          if (generation !== generationRef.current) {
            capture.stop();
            return;
          }
          captureRef.current = capture;
          // « Parlez » ne s'affiche qu'une fois le micro réellement ouvert.
          apply({ type: "ready" });
        })
        .catch((reason: unknown) => {
          if (preparedContextRef.current === context) {
            preparedContextRef.current = null;
          }
          if (generation !== generationRef.current) {
            return;
          }
          const code =
            reason instanceof CaptureError
              ? reason.code
              : "audio_worklet_failed";
          finish({ type: "failed", code, message: describeCode(code) });
        });
    },
    [apply, finish],
  );

  const openSocket = useCallback(
    (mode: "start" | "reconnect", preparedGeneration?: number) => {
      clearReconnect();
      let generation: number;
      if (preparedGeneration === undefined) {
        closeSocket();
        generation = generationRef.current;
      } else {
        // Le Lancement vocal a déjà préparé micro et capture sous cette
        // génération : la conserver, sinon les trames seraient ignorées.
        if (preparedGeneration !== generationRef.current) {
          return;
        }
        generation = preparedGeneration;
      }

      const connection = connectVoice({
        onReady: () => {
          if (generation !== generationRef.current) {
            return;
          }
          const phase = stateRef.current.phase;
          if (phase !== "connecting" && phase !== "reconnecting") {
            return;
          }
          // À partir d'ici seulement, les trames du micro peuvent partir.
          socketReadyRef.current = true;
          if (captureRef.current !== null) {
            // Reprise : le flux existant repart tel quel, sans getUserMedia.
            apply({ type: "ready" });
            return;
          }
          if (mode === "reconnect") {
            finish({
              type: "failed",
              code: "microphone_lost",
              message: describeCode("microphone_lost"),
            });
            return;
          }
          beginCapture(generation);
        },
        onTranscript: (role, text) => {
          if (generation !== generationRef.current) {
            return;
          }
          if (role === "user") {
            // Barge-in local : le serveur gère l'interruption Gemini, la page
            // coupe seulement ce qui était déjà en file.
            player.stop();
            bargeSamplesRef.current = 0;
            bargeStoppedRef.current = true;
          }
          apply({ type: "transcript", role, text });
        },
        onAudio: (pcm) => {
          if (generation !== generationRef.current) {
            return;
          }
          bargeStoppedRef.current = false;
          player.push(pcm);
          apply({ type: "audio" });
        },
        onEnded: (reason) => {
          if (generation !== generationRef.current) {
            return;
          }
          finish({ type: "ended", reason });
        },
        onRefused: (code, message) => {
          if (generation !== generationRef.current) {
            return;
          }
          finish({ type: "refused", code, message });
        },
        onClose: () => {
          if (generation !== generationRef.current) {
            return;
          }
          player.stop();
          socketReadyRef.current = false;
          const next = apply({ type: "cut" });
          // Un éventuel getUserMedia encore en vol ne doit pas ouvrir le micro
          // pour un socket mort ; le contexte préparé n'a plus de preneur.
          generationRef.current += 1;
          releasePrepared();
          if (next.phase === "refused") {
            // Aucune conversation à reprendre : la capture éventuelle (reprise
            // manuelle) est libérée, la barre de saisie revient.
            clearReconnect();
            stopCapture();
            return;
          }
          if (next.phase !== "reconnecting") {
            return;
          }
          reconnectTimerRef.current = setTimeout(() => {
            reconnectTimerRef.current = null;
            if (stateRef.current.phase === "reconnecting") {
              openSocketRef.current("reconnect");
            }
          }, RECONNECT_DELAY_MS);
        },
      });

      socketRef.current = connection;
    },
    [
      apply,
      beginCapture,
      clearReconnect,
      closeSocket,
      finish,
      player,
      releasePrepared,
      stopCapture,
    ],
  );
  useEffect(() => {
    openSocketRef.current = openSocket;
  }, [openSocket]);

  const start = useCallback((baselineId: number) => {
    if (!active || voiceBarVisible(stateRef.current.phase)) {
      return;
    }
    // Un démarrage neuf repart d'un micro propre : une ancienne capture en
    // attente ou une interruption laissée ouverte ne doit pas survivre.
    clearReconnect();
    closeSocket();
    stopCapture();
    releasePrepared();
    setNeedsGesture(false);
    const support = voiceSupport();
    if (!support.ok) {
      // Une tentative qui échoue avant le socket laisse la barre de saisie et
      // un message : « Parler » n'est jamais inerte.
      apply({ type: "start", baselineId });
      finish({
        type: "refused",
        code: support.code,
        message: describeCode(support.code),
      });
      return;
    }
    // Le tap est le geste qui débloque la lecture **et** le contexte de
    // capture : celui-ci est créé maintenant, le micro n'ouvrira qu'après
    // `ready`.
    preparedContextRef.current = prepareCaptureContext();
    player.unlock();
    apply({ type: "start", baselineId });
    openSocket("start");
  }, [
    active,
    apply,
    clearReconnect,
    closeSocket,
    finish,
    openSocket,
    player,
    releasePrepared,
    stopCapture,
  ]);

  /**
   * Étapes 1 et 2 du démarrage automatique : lecture et capture, en parallèle.
   *
   * La lecture n'est plus un préalable : si le navigateur la retient faute de
   * geste, le micro s'ouvre quand même et la session démarre. L'appelant sait
   * alors proposer un geste discret au lieu du repli. Un échec du micro rend
   * `null` après avoir libéré flux, contexte et capture ; la WebSocket n'est
   * jamais touchée ici, donc aucun Client Console ni Session n'est créé.
   */
  const prepareAutomaticAudio = useCallback(
    async (
      generation: number,
      signal: AbortSignal | undefined,
      abandoned: () => boolean,
    ): Promise<{ capture: VoiceCapture; playbackReady: boolean } | null> => {
      const playback = player.prepare(PLAYBACK_PREPARE_TIMEOUT_MS);
      const context = prepareCaptureContext();
      let stream: MediaStream;
      try {
        stream = await acquireMicrophone(MICROPHONE_TIMEOUT_MS, signal);
      } catch {
        releaseCaptureContext(context);
        return null;
      }
      if (abandoned()) {
        stopTracks(stream);
        releaseCaptureContext(context);
        return null;
      }

      try {
        const capture = await startCapture({
          stream,
          context,
          onFrame: (pcm) => {
            if (
              generation !== generationRef.current ||
              !socketReadyRef.current
            ) {
              return;
            }
            socketRef.current?.send(pcm);
          },
        });
        if (abandoned()) {
          capture.stop();
          return null;
        }
        const playbackReady = await playback;
        if (abandoned()) {
          capture.stop();
          return null;
        }
        return { capture, playbackReady };
      } catch {
        // `startCapture` a déjà coupé le flux et fermé le contexte fournis.
        return null;
      }
    },
    [player],
  );

  const startAutomatically = useCallback(
    async (
      baselineId: number,
      signal?: AbortSignal,
    ): Promise<AutomaticVoiceStart> => {
      if (!active || voiceBarVisible(stateRef.current.phase)) {
        return { status: "blocked" };
      }
      if (signal?.aborted === true) {
        return { status: "blocked" };
      }
      if (typeof document !== "undefined" && document.visibilityState !== "visible") {
        return { status: "blocked" };
      }
      // Un départ neuf repart d'un micro propre, exactement comme le tap.
      clearReconnect();
      closeSocket();
      stopCapture();
      releasePrepared();
      setNeedsGesture(false);
      const support = voiceSupport();
      if (!support.ok) {
        // Un navigateur incapable de voix garde l'avertissement existant : le
        // repli gestuel ne pourrait pas le corriger.
        apply({ type: "start", baselineId });
        finish({
          type: "refused",
          code: support.code,
          message: describeCode(support.code),
        });
        return { status: "unsupported", code: support.code };
      }

      // Cette génération couvre la préparation **et** la WebSocket qui suivra :
      // une trame du micro n'est envoyée qu'après `ready`.
      const generation = generationRef.current;
      // Le signal d'abandon et la génération disent la même chose : quitter la
      // Conversation ou passer en arrière-plan doit faire échouer chaque étape.
      const abandoned = () =>
        signal?.aborted === true ||
        !active ||
        generation !== generationRef.current;

      // Passer en arrière-plan pendant la préparation abandonne le lancement :
      // aucune ressource ne doit rester ouverte pour un onglet masqué.
      const abandonWhenHidden = () => {
        if (document.visibilityState === "hidden") {
          generationRef.current += 1;
        }
      };
      document.addEventListener("visibilitychange", abandonWhenHidden);
      let preparationStarted = false;
      let started = false;
      try {
        preparationStarted = true;
        const prepared = await prepareAutomaticAudio(
          generation,
          signal,
          abandoned,
        );
        if (prepared === null || abandoned()) {
          prepared?.capture.stop();
          return { status: "blocked" };
        }
        const { capture, playbackReady } = prepared;
        if (!capture.ready() && isIOSLike()) {
          // iOS n'accorde pas le micro sans geste : un contexte suspendu là-bas
          // n'est pas un simple manque de son, c'est un lancement impossible.
          capture.stop();
          return { status: "blocked" };
        }
        captureRef.current = capture;

        // La session part même si la lecture est retenue : c'est le geste qui
        // la débloquera, sans redemander le micro ni rouvrir de WebSocket.
        player.unlock();
        setNeedsGesture(!playbackReady || !capture.ready());
        apply({ type: "start", baselineId });
        openSocket("start", generation);
        started = true;
        return { status: "started" };
      } finally {
        document.removeEventListener("visibilitychange", abandonWhenHidden);
        // Un abandon ne doit pas condamner la lecture : `release` ferme le
        // contexte préparé, une reprise manuelle en recréera un.
        if (preparationStarted && !started) {
          player.release();
        }
      }
    },
    [
      active,
      apply,
      clearReconnect,
      closeSocket,
      finish,
      openSocket,
      player,
      prepareAutomaticAudio,
      releasePrepared,
      stopCapture,
    ],
  );

  const resume = useCallback(() => {
    if (!active || stateRef.current.phase !== "interrupted") {
      return;
    }
    if (captureRef.current === null) {
      // On ne redemande jamais la permission en reprise : sans flux vivant, la
      // conversation se termine et un nouveau départ repassera par le micro.
      finish({
        type: "failed",
        code: "microphone_lost",
        message: describeCode("microphone_lost"),
      });
      return;
    }
    player.unlock();
    apply({ type: "resume" });
    openSocket("reconnect");
  }, [active, apply, finish, openSocket, player]);

  const stop = useCallback(() => {
    if (!voiceBarVisible(stateRef.current.phase)) {
      return;
    }
    finish({ type: "stop" });
  }, [finish]);

  const dismiss = useCallback(() => {
    const phase = stateRef.current.phase;
    if (phase === "interrupted") {
      finish({ type: "dismiss" });
      return;
    }
    apply({ type: "dismiss" });
  }, [apply, finish]);

  const settle = useCallback(
    (drop: number) => {
      apply({ type: "settle", drop });
    },
    [apply],
  );

  const getLevel = useCallback((): number | null => {
    return captureRef.current?.readLevel() ?? null;
  }, []);

  /**
   * Reprise depuis un geste : la lecture et la capture suspendues repartent.
   *
   * `prepare` et `resume` sont bornés : un navigateur qui refuse encore laisse
   * le bandeau en place plutôt que de bloquer la promesse.
   */
  const enableAudio = useCallback(() => {
    const capture = captureRef.current;
    const generation = generationRef.current;
    void Promise.all([
      player.prepare(PLAYBACK_PREPARE_TIMEOUT_MS),
      capture?.resume() ?? Promise.resolve(true),
    ]).then(([playbackReady, captureReady]) => {
      // Une conversation terminée entre-temps ne doit pas rallumer l'invite.
      if (generation === generationRef.current) {
        setNeedsGesture(!playbackReady || !captureReady);
      }
    });
  }, [player]);

  // Le premier geste n'importe où sur la page suffit : l'utilisateur n'a pas à
  // viser le bouton. Les écouteurs restent actifs tant que l'invite est là, pour
  // qu'un essai encore refusé ne consomme pas le seul geste. Le bouton reste le
  // chemin explicite et accessible.
  useEffect(() => {
    if (!needsGesture) {
      return;
    }
    const onGesture = () => {
      enableAudio();
    };
    window.addEventListener("pointerdown", onGesture);
    window.addEventListener("keydown", onGesture);
    return () => {
      window.removeEventListener("pointerdown", onGesture);
      window.removeEventListener("keydown", onGesture);
    };
  }, [enableAudio, needsGesture]);

  // Barge-in local : deux mesures hautes consécutives coupent la file de
  // lecture. Le serveur, lui, reçoit l'audio et laisse Gemini interrompre.
  useEffect(() => {
    if (state.phase !== "replying") {
      bargeSamplesRef.current = 0;
      return;
    }
    const timer = setInterval(() => {
      const level = captureRef.current?.readLevel();
      if (level === null || level === undefined) {
        return;
      }
      if (bargeInDetected(stateRef.current, level)) {
        bargeSamplesRef.current += 1;
        if (bargeSamplesRef.current >= 2 && !bargeStoppedRef.current) {
          player.stop();
          bargeStoppedRef.current = true;
        }
      } else {
        bargeSamplesRef.current = 0;
      }
    }, 80);
    return () => clearInterval(timer);
  }, [player, state.phase]);

  // Mobile : le système suspend le micro en arrière-plan. La conversation se
  // termine avec un message, au lieu de rester ouverte sans capter. Sur
  // bureau, l'onglet masqué ne change rien.
  useEffect(() => {
    const handleVisibility = () => {
      if (document.visibilityState !== "hidden" || !isMobileLike()) {
        return;
      }
      if (!voiceBarVisible(stateRef.current.phase)) {
        return;
      }
      finish({ type: "background" });
    };
    document.addEventListener("visibilitychange", handleVisibility);
    return () => {
      document.removeEventListener("visibilitychange", handleVisibility);
    };
  }, [finish]);

  // Démonter la coquille (déconnexion, changement de compte) libère tout.
  useEffect(
    () => () => {
      clearReconnect();
      closeSocket();
      stopCapture();
      releasePrepared();
    },
    [clearReconnect, closeSocket, releasePrepared, stopCapture],
  );

  // Le Ticket n'est plus valide (déconnexion, écran de connexion) : la
  // conversation ne survit pas à l'identité. Le fournisseur reste monté pour
  // ne pas remonter le routeur, mais tout est libéré et l'état revient au
  // repos.
  useEffect(() => {
    if (active) {
      return;
    }
    clearReconnect();
    closeSocket();
    player.stop();
    stopCapture();
    releasePrepared();
    bargeSamplesRef.current = 0;
    bargeStoppedRef.current = false;
    setNeedsGesture(false);
    const reset = idleVoice();
    stateRef.current = reset;
    setState(reset);
  }, [
    active,
    clearReconnect,
    closeSocket,
    player,
    releasePrepared,
    stopCapture,
  ]);

  const value = useMemo<VoiceConversation>(
    () => ({
      state,
      start,
      startAutomatically,
      stop,
      resume,
      dismiss,
      settle,
      getLevel,
      needsGesture,
      enableAudio,
    }),
    [
      dismiss,
      enableAudio,
      getLevel,
      resume,
      settle,
      needsGesture,
      start,
      startAutomatically,
      state,
      stop,
    ],
  );

  return (
    <VoiceContext.Provider value={value}>{children}</VoiceContext.Provider>
  );
}

/** Accès à la conversation vocale ; exige le fournisseur au-dessus du routeur. */
export function useVoiceConversation(): VoiceConversation {
  const value = useContext(VoiceContext);
  if (value === null) {
    throw new Error(
      "useVoiceConversation doit être utilisé sous VoiceProvider.",
    );
  }
  return value;
}

/** Coupe un flux pas encore confié à une capture, sans supposer ses pistes. */
function stopTracks(stream: MediaStream): void {
  for (const track of stream.getTracks()) {
    track.stop();
  }
}

/**
 * iOS et iPadOS, où un contexte suspendu faute de geste ne se reprendra pas
 * depuis le lancement automatique. iPadOS se présente comme un Mac tactile.
 */
function isIOSLike(): boolean {
  if (typeof navigator === "undefined") {
    return false;
  }
  if (/iPad|iPhone|iPod/.test(navigator.userAgent)) {
    return true;
  }
  return navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1;
}

/**
 * Mobile ou tablette : appareil **sans survol**.
 *
 * `(hover: none)` est le signal honnête du mobile — un ordinateur tactile garde
 * un survol et sa page continue donc en arrière-plan. Le pointeur grossier seul
 * classerait ce bureau tactile comme mobile et couperait la conversation pour
 * rien ; il ne sert que de repli aux navigateurs qui ignorent `hover`.
 */
function isMobileLike(): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false;
  }
  const query = window.matchMedia;
  if (query("(hover: none)").matches) {
    return true;
  }
  if (query("(hover: hover)").matches) {
    return false;
  }
  return query("(pointer: coarse)").matches;
}
