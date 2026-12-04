/**
 * Reprise bornée d'un `AudioContext` (lecture ou capture).
 *
 * Un navigateur qui exige un geste peut laisser `resume()` en suspens sans
 * jamais rejeter. La borne rend la main pour que la session démarre quand même ;
 * le premier geste réessaiera. `timeoutMs` à zéro attend sans borne.
 */
export async function resumeAudioContext(
  context: AudioContext,
  timeoutMs: number,
): Promise<boolean> {
  if (context.state !== "suspended") {
    return context.state === "running";
  }

  let timer: ReturnType<typeof setTimeout> | null = null;
  try {
    if (timeoutMs <= 0) {
      await context.resume();
    } else {
      await Promise.race([
        context.resume(),
        new Promise<void>((resolve) => {
          timer = setTimeout(resolve, timeoutMs);
        }),
      ]);
    }
  } catch {
    // Un refus laisse le contexte suspendu : l'appelant le constate.
  } finally {
    if (timer !== null) {
      clearTimeout(timer);
    }
  }
  // Le type est relu après l'attente : le contexte a pu changer d'état.
  return audioState(context) === "running";
}

/** Lit l'état sans que le contrôle de flux ne le fige avant l'attente. */
function audioState(context: AudioContext): AudioContextState {
  return context.state;
}
