import { useId, type ReactNode } from "react";

import { Button } from "../../shared/ui/Button";
import { useLaunchDialog } from "./useLaunchDialog";

/**
 * Coquille commune des écrans pleins du **Lancement vocal**.
 *
 * Le repli gestuel et l'occupation partagent l'overlay, le dialogue modal, le
 * badge, le statut accessible et les deux boutons. Seuls le titre,
 * l'explication, le libellé du geste principal et son action changent. Le
 * focus, Échap et le piège de Tab restent dans `useLaunchDialog`.
 */
export function VoiceLaunchDialog({
  title,
  description,
  status,
  primaryLabel,
  primaryIcon,
  onPrimary,
  onDismiss,
}: {
  title: string;
  description: ReactNode;
  status: ReactNode;
  primaryLabel: string;
  primaryIcon: ReactNode;
  onPrimary: () => void;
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
          {title}
        </h2>
        <p
          id={descriptionId}
          className="mt-3 text-sm leading-relaxed text-muted"
        >
          {description}
        </p>
        <p
          role="status"
          aria-live="polite"
          className="mt-4 rounded-sm border border-warning-line bg-warning-soft px-3 py-2 text-sm leading-relaxed text-warning"
        >
          {status}
        </p>

        <div className="mt-6 flex flex-col gap-3">
          <Button
            variant="primary"
            data-voice-launch-primary
            onClick={onPrimary}
            icon={primaryIcon}
            className="h-14 w-full text-base"
          >
            {primaryLabel}
          </Button>
          <Button variant="ghost" onClick={onDismiss} className="w-full">
            Continuer en texte
          </Button>
        </div>
      </section>
    </div>
  );
}
