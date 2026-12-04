import { useId } from "react";

import { MicrophoneIcon } from "../../shared/icons";
import { Button } from "../../shared/ui/Button";
import { useLaunchDialog } from "./useLaunchDialog";
import type { VoiceLaunchFailure } from "./useVoiceLaunch";

/**
 * Écran plein du repli gestuel (ticket #229).
 *
 * Quand la préparation automatique échoue pour une raison que le navigateur
 * peut débloquer par un geste (micro refusé, lecture suspendue, repère du
 * Journal illisible), cet écran explique la situation et propose un grand
 * bouton « Parler ». Le tap emprunte ensuite le démarrage manuel ordinaire :
 * aucun Client Console ni aucune Session n'existe avant lui.
 *
 * L'écran est un dialogue modal : le focus part sur « Parler », Échap le
 * referme, et le focus revient à l'élément qui l'avait ouvert. Le mouvement
 * reste celui des tokens, donc supprimé sous `prefers-reduced-motion`.
 */
export function VoiceLaunchFallback({
  failure,
  onSpeak,
  onDismiss,
}: {
  failure: VoiceLaunchFailure | null;
  onSpeak: () => void;
  onDismiss: () => void;
}) {
  const titleId = useId();
  const descriptionId = useId();
  const { panelRef, onKeyDown } = useLaunchDialog(onDismiss);

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center overflow-y-auto bg-canvas/95 p-5 backdrop-blur-sm">
      <section
        ref={panelRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        aria-describedby={descriptionId}
        onKeyDown={onKeyDown}
        className="w-full max-w-md rounded-md border border-border bg-surface p-6 shadow-2xl sm:p-8"
      >
        <p className="font-mono text-xs uppercase tracking-[0.18em] text-accent">
          Lancement vocal
        </p>
        <h2 id={titleId} className="mt-2 text-2xl font-semibold text-text">
          Touchez pour parler
        </h2>
        <p
          id={descriptionId}
          className="mt-3 text-sm leading-relaxed text-muted"
        >
          {explanation(failure)}
        </p>
        <p
          role="status"
          aria-live="polite"
          className="mt-4 rounded-sm border border-warning-line bg-warning-soft px-3 py-2 text-sm leading-relaxed text-warning"
        >
          Aucune conversation n'a démarré. Touchez « Parler » pour autoriser le
          micro et commencer.
        </p>

        <div className="mt-6 flex flex-col gap-3">
          <Button
            variant="primary"
            data-voice-launch-primary
            onClick={onSpeak}
            icon={<MicrophoneIcon className="h-5 w-5" />}
            className="h-14 w-full text-base"
          >
            Parler
          </Button>
          <Button variant="ghost" onClick={onDismiss} className="w-full">
            Continuer en texte
          </Button>
        </div>
      </section>
    </div>
  );
}

/** Pourquoi le geste est nécessaire ; jamais un code brut à l'écran. */
function explanation(failure: VoiceLaunchFailure | null): string {
  switch (failure) {
    case "journal":
      return "Le fil de la Conversation n'a pas pu être lu pour fixer le point de départ. Touchez « Parler » pour démarrer la conversation vocale.";
    case "visibility":
      return "La page a été mise en arrière-plan pendant la préparation. Touchez « Parler » pour démarrer la conversation vocale au premier plan.";
    default:
      return "Le navigateur n'a pas laissé Athena ouvrir le micro toute seule. Touchez « Parler » pour autoriser le micro et démarrer la conversation vocale.";
  }
}
