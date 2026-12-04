import { RefreshIcon } from "../../shared/icons";
import { VoiceLaunchDialog } from "./VoiceLaunchDialog";

/**
 * Écran plein « Athena est occupée ».
 *
 * Quand un **Lancement vocal** arrive alors qu'un autre Client tient la
 * Session ou qu'un Tour texte répond, la Console ne demande ni micro ni
 * WebSocket : elle explique l'occupation. « Réessayer » relit l'occupation
 * réelle ; si Athena est libre, il emprunte le démarrage gestuel ordinaire,
 * sinon l'écran reste en place. La Session d'un autre Client n'est jamais
 * préemptée.
 *
 * Comme le repli gestuel, l'écran est un dialogue modal fourni par
 * `VoiceLaunchDialog` : le focus part sur « Réessayer », Échap et « Continuer
 * en texte » referment, et le mouvement suit les tokens (donc
 * `prefers-reduced-motion`).
 */
export function VoiceLaunchBusy({
  onRetry,
  onDismiss,
}: {
  onRetry: () => void;
  onDismiss: () => void;
}) {
  return (
    <VoiceLaunchDialog
      title="Athena est occupée"
      description="Une Session vocale avec un autre appareil ou une réponse en cours occupe Athena. Votre conversation vocale n'a pas démarré."
      status="Aucune conversation n'a démarré. Réessayez quand Athena est libre."
      primaryLabel="Réessayer"
      primaryIcon={<RefreshIcon className="h-5 w-5" />}
      onPrimary={onRetry}
      onDismiss={onDismiss}
    />
  );
}
