import { useId } from "react";

import { RefreshIcon } from "../../shared/icons";
import { Button } from "../../shared/ui/Button";
import { useLaunchDialog } from "./useLaunchDialog";

/**
 * Écran plein « Athena est occupée » (ticket #230).
 *
 * Quand un **Lancement vocal** arrive alors qu'un autre Client tient la
 * Session ou qu'un Tour texte répond, la Console ne demande ni micro ni
 * WebSocket : elle explique l'occupation. « Réessayer » relit l'occupation
 * réelle ; si Athena est libre, il emprunte le démarrage gestuel ordinaire,
 * sinon l'écran reste en place. La Session d'un autre Client n'est jamais
 * préemptée.
 *
 * Comme le repli gestuel, l'écran est un dialogue modal : le focus part sur
 * « Réessayer », Échap et « Continuer en texte » referment, et le mouvement
 * suit les tokens (donc `prefers-reduced-motion`).
 */
export function VoiceLaunchBusy({
  onRetry,
  onDismiss,
}: {
  onRetry: () => void;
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
          Athena est occupée
        </h2>
        <p
          id={descriptionId}
          className="mt-3 text-sm leading-relaxed text-muted"
        >
          Une Session vocale avec un autre appareil ou une réponse en cours
          occupe Athena. Votre conversation vocale n'a pas démarré.
        </p>
        <p
          role="status"
          aria-live="polite"
          className="mt-4 rounded-sm border border-warning-line bg-warning-soft px-3 py-2 text-sm leading-relaxed text-warning"
        >
          Aucune conversation n'a démarré. Réessayez quand Athena est libre.
        </p>

        <div className="mt-6 flex flex-col gap-3">
          <Button
            variant="primary"
            data-voice-launch-primary
            onClick={onRetry}
            icon={<RefreshIcon className="h-5 w-5" />}
            className="h-14 w-full text-base"
          >
            Réessayer
          </Button>
          <Button variant="ghost" onClick={onDismiss} className="w-full">
            Continuer en texte
          </Button>
        </div>
      </section>
    </div>
  );
}
