import { useEffect, useMemo, useRef } from "react";

import { createAudioPlayback, type AudioPlayback } from "./playback";

/** Lecture de l'audio d'un Tour, en file et interruptible immédiatement. */
export type AudioPlayer = AudioPlayback;

/**
 * Joue le PCM descendant du flux.
 *
 * Le module `playback` porte la logique, la préparation et la libération ; ce
 * hook ne fait que **posséder la durée de vie** de l'instance et la détruire
 * quand son propriétaire disparaît. Deux appelants le partagent : la
 * Conversation (audio d'un Tour) et le fournisseur vocal (audio d'une Session).
 */
export function useAudioPlayer(): AudioPlayer {
  const playbackRef = useRef<AudioPlayback | null>(null);

  useEffect(
    () => () => {
      playbackRef.current?.dispose();
      playbackRef.current = null;
    },
    [],
  );

  return useMemo(() => {
    if (playbackRef.current === null) {
      playbackRef.current = createAudioPlayback();
    }
    return playbackRef.current;
  }, []);
}
