import { MicrophoneIcon } from "../../shared/icons";
import { VoiceLaunchDialog } from "./VoiceLaunchDialog";
import type { VoiceLaunchFailure } from "./useVoiceLaunch";

/**
 * Écran plein du repli gestuel.
 *
 * Quand la préparation automatique échoue pour une raison que le navigateur
 * peut débloquer par un geste (micro refusé, lecture suspendue, repère du
 * Journal illisible), cet écran explique la situation et propose un grand
 * bouton « Parler ». Le tap emprunte ensuite le démarrage manuel ordinaire :
 * aucun Client Console ni aucune Session n'existe avant lui. Pour un Journal
 * illisible, il relit d'abord le fil afin de ne jamais partir d'un repère faux.
 *
 * L'écran est un dialogue modal fourni par `VoiceLaunchDialog` : le focus part
 * sur « Parler », Échap le referme, et le focus revient à l'élément qui l'avait
 * ouvert. Le mouvement reste celui des tokens, donc supprimé sous
 * `prefers-reduced-motion`.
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
  return (
    <VoiceLaunchDialog
      title="Touchez pour parler"
      description={explanation(failure)}
      status="Aucune conversation n'a démarré. Touchez « Parler » pour autoriser le micro et commencer."
      primaryLabel="Parler"
      primaryIcon={<MicrophoneIcon className="h-5 w-5" />}
      onPrimary={onSpeak}
      onDismiss={onDismiss}
    />
  );
}

/** Pourquoi le geste est nécessaire ; jamais un code brut à l'écran. */
function explanation(failure: VoiceLaunchFailure | null): string {
  switch (failure) {
    case "journal":
      return "Le fil de la Conversation n'a pas pu être lu pour fixer le point de départ. Touchez « Parler » : Athena relira le fil puis démarrera la conversation vocale.";
    case "visibility":
      return "La page a été mise en arrière-plan pendant la préparation. Touchez « Parler » pour démarrer la conversation vocale au premier plan.";
    default:
      return "Le navigateur n'a pas laissé Athena ouvrir le micro toute seule. Touchez « Parler » pour autoriser le micro et démarrer la conversation vocale.";
  }
}
