import { Button } from "../../shared/ui/Button";
import { Notice } from "../../shared/ui/Notice";
import type { VoiceLaunchState } from "./useVoiceLaunch";

/**
 * Placeholder local du Lancement vocal.
 *
 * Ce rendu minimal dit la vérité sans promettre de Session : préparation en
 * cours, échec sans Client Console, ou Athena occupée. Les écrans pleins de
 * repli (#229) et d'occupation (#230) le remplaceront ; les phases et le
 * `dismiss` restent les mêmes.
 */
export function VoiceLaunchStatus({
  state,
  onDismiss,
}: {
  state: VoiceLaunchState;
  onDismiss: () => void;
}) {
  switch (state.phase) {
    case "preparing":
      return (
        <Notice tone="info" title="Lancement vocal">
          <p role="status">Préparation de la conversation vocale…</p>
        </Notice>
      );
    case "fallback":
      return (
        <Notice tone="warning" title="Lancement vocal">
          <p role="status">
            La conversation vocale n'a pas pu démarrer automatiquement. La
            Conversation en texte reste disponible.
          </p>
          <div className="mt-3">
            <Button variant="ghost" size="sm" onClick={onDismiss}>
              Fermer
            </Button>
          </div>
        </Notice>
      );
    case "busy":
      return (
        <Notice tone="warning" title="Athena est occupée">
          <p role="status">
            Une Session ou un Tour est déjà en cours. La Conversation en texte
            reste disponible.
          </p>
          <div className="mt-3">
            <Button variant="ghost" size="sm" onClick={onDismiss}>
              Fermer
            </Button>
          </div>
        </Notice>
      );
    default:
      return null;
  }
}
