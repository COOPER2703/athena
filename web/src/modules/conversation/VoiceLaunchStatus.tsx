import { Notice } from "../../shared/ui/Notice";
import { VoiceLaunchBusy } from "./VoiceLaunchBusy";
import { VoiceLaunchFallback } from "./VoiceLaunchFallback";
import type { VoiceLaunchState } from "./useVoiceLaunch";

/**
 * Rendu du Lancement vocal.
 *
 * La préparation et l'occupation restent des bandeaux ; l'échec corrigeable
 * par un geste ouvre l'écran plein « Touchez pour parler » (#229), et
 * l'occupation garde son rendu en attendant son écran dédié (#230). Un
 * navigateur incapable de voix ne passe jamais par le repli : le refus existant
 * du fournisseur reste seul à l'écran.
 */
export function VoiceLaunchStatus({
  state,
  onDismiss,
  onSpeak,
  onRetry,
}: {
  state: VoiceLaunchState;
  onDismiss: () => void;
  /** Démarrage manuel ordinaire, geste à l'appui. */
  onSpeak: () => void;
  /** Relit l'occupation puis démarre si Athena est libre. */
  onRetry: () => void;
}) {
  switch (state.phase) {
    case "preparing":
      return (
        <Notice tone="info" title="Lancement vocal">
          <p role="status">Préparation de la conversation vocale…</p>
        </Notice>
      );
    case "fallback":
      // Navigateur sans voix ou contexte non sûr : un tap ne peut pas
      // corriger la cause, donc l'avertissement de refus existant s'applique.
      if (state.failure === "unsupported") {
        return null;
      }
      return (
        <VoiceLaunchFallback
          failure={state.failure}
          onSpeak={onSpeak}
          onDismiss={onDismiss}
        />
      );
    case "busy":
      return <VoiceLaunchBusy onRetry={onRetry} onDismiss={onDismiss} />;
    default:
      return null;
  }
}
