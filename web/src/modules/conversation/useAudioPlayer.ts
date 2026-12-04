import { useEffect, useMemo, useRef } from "react";

import { createAudioPlayback, type AudioPlayback } from "./playback";

/** Lecture de l'audio d'un Tour, en file et interruptible immédiatement. */
export type AudioPlayer = AudioPlayback;

/**
 * Joue le PCM descendant du flux.
 *
 * Le module `playback` porte la logique et la préparation ; ce hook ne fait que
 * posséder l'instance et la libérer quand la Conversation disparaît.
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
