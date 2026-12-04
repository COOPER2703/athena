/**
 * Lecture de l'audio descendant de la Conversation (ADR-0024, ADR-0027).
 *
 * Module sans React : le hook `useAudioPlayer` ne fait que posséder une
 * instance et la libérer au démontage. La préparation explicite sert au
 * **Lancement vocal** : elle dit si la lecture est réellement active avant
 * qu'une WebSocket vocale ne soit ouverte, sans jouer aucun son.
 */

import { AUDIO_SAMPLE_RATE, pcm16ToFloat32 } from "./audio";

/** Contrat public du lecteur, identique pour le Tour et la Session vocale. */
export interface AudioPlayback {
  /** Met un morceau PCM 16 bits 24 kHz en file ; sans contexte actif, ignore. */
  push(pcm: Uint8Array): void;
  /** Coupe le son : les sources en cours et la file sont arrêtées. */
  stop(): void;
  /** Crée ou reprend le contexte sur un geste de l'utilisateur. */
  unlock(): void;
  /**
   * Crée ou reprend le contexte **sans geste** et indique si la lecture peut
   * réellement tourner. Aucun audio n'est joué ni mis en file.
   *
   * `timeoutMs` borne la reprise : un navigateur qui attend un geste peut
   * laisser la promesse en suspens, et le Lancement vocal ne doit pas rester
   * bloqué pour autant. Zéro (défaut) attend sans borne.
   */
  prepare(timeoutMs?: number): Promise<boolean>;
  /**
   * Coupe le son et ferme le contexte **sans** rendre le lecteur inutilisable :
   * une préparation suivante recrée un contexte. Sert à abandonner un Lancement
   * vocal sans condamner la lecture de la Conversation.
   */
  release(): void;
  /** Coupe le son et ferme définitivement le lecteur ; idempotent. */
  dispose(): void;
}

export interface AudioPlaybackOptions {
  /** Fabrique injectable : les tests fournissent un faux contexte. */
  createContext?: () => AudioContext | null;
}

type AudioContextConstructor = typeof AudioContext;

/**
 * Joue le PCM descendant.
 *
 * Le navigateur ne laisse démarrer l'audio qu'après un geste : `unlock()` est
 * appelé par le bouton de son et par l'envoi d'un message. Tant que le contexte
 * n'est pas actif, les morceaux sont ignorés plutôt que mis en attente : couper
 * le son ne doit jamais laisser une file prête à repartir.
 */
export function createAudioPlayback(
  options: AudioPlaybackOptions = {},
): AudioPlayback {
  const factory = options.createContext ?? defaultContextFactory;
  let context: AudioContext | null = null;
  let disposed = false;
  const sources = new Set<AudioBufferSourceNode>();
  let nextStart = 0;

  const ensureContext = (): AudioContext | null => {
    if (disposed) {
      return null;
    }
    if (context !== null) {
      return context;
    }
    context = factory();
    return context;
  };

  const unlock = () => {
    const current = ensureContext();
    if (current !== null && current.state === "suspended") {
      void current.resume();
    }
  };

  const prepare = async (timeoutMs = 0): Promise<boolean> => {
    const current = ensureContext();
    if (current === null) {
      return false;
    }
    if (current.state === "suspended") {
      try {
        await resumeWithin(current, timeoutMs);
      } catch {
        return false;
      }
    }
    return current.state === "running";
  };

  const push = (pcm: Uint8Array) => {
    if (context === null || context.state !== "running") {
      return;
    }
    const samples = pcm16ToFloat32(pcm);
    if (samples.length === 0) {
      return;
    }
    const buffer = context.createBuffer(1, samples.length, AUDIO_SAMPLE_RATE);
    buffer.copyToChannel(samples, 0);

    const source = context.createBufferSource();
    source.buffer = buffer;
    source.connect(context.destination);
    const start = Math.max(context.currentTime + 0.01, nextStart);
    source.start(start);
    nextStart = start + buffer.duration;
    sources.add(source);
    source.addEventListener("ended", () => {
      sources.delete(source);
    });
  };

  const stop = () => {
    for (const source of sources) {
      try {
        source.stop();
      } catch {
        // Une source déjà terminée refuse d'être arrêtée : rien à faire.
      }
    }
    sources.clear();
    nextStart = 0;
  };

  const release = () => {
    stop();
    const current = context;
    context = null;
    if (current !== null) {
      void current.close();
    }
  };

  const dispose = () => {
    if (disposed) {
      return;
    }
    disposed = true;
    release();
  };

  return { push, stop, unlock, prepare, release, dispose };
}

/** Constructeur standard ou préfixé, sans jamais supposer sa présence. */
function defaultContextFactory(): AudioContext | null {
  const Constructor: AudioContextConstructor | undefined =
    window.AudioContext ??
    (window as Window & { webkitAudioContext?: AudioContextConstructor })
      .webkitAudioContext;
  if (Constructor === undefined) {
    return null;
  }
  return new Constructor();
}

/**
 * Reprend un contexte, avec une borne facultative.
 *
 * Un navigateur qui exige un geste peut laisser `resume()` en suspens sans
 * jamais rejeter. La borne rend la main pour que l'appelant décide de
 * poursuivre ; le contexte reste alors suspendu et se reprendra plus tard.
 */
function resumeWithin(context: AudioContext, timeoutMs: number): Promise<void> {
  if (timeoutMs <= 0) {
    return context.resume();
  }
  return new Promise<void>((resolve, reject) => {
    const timer = setTimeout(resolve, timeoutMs);
    context.resume().then(
      () => {
        clearTimeout(timer);
        resolve();
      },
      (reason: unknown) => {
        clearTimeout(timer);
        reject(reason);
      },
    );
  });
}
