import { useEffect, useRef, type KeyboardEvent, type RefObject } from "react";

/**
 * Comportement commun des écrans pleins du **Lancement vocal** (#229, #230).
 *
 * Un dialogue modal : le focus part sur le contrôle principal à l'ouverture,
 * Échap referme, Tab et Maj+Tab bouclent à l'intérieur, et le focus revient à
 * l'élément qui avait ouvert l'écran. Le repli gestuel et l'occupation
 * partagent ces règles pour rester utilisables au clavier comme au lecteur
 * d'écran.
 */
export function useLaunchDialog(onDismiss: () => void): {
  panelRef: RefObject<HTMLElement | null>;
  onKeyDown: (event: KeyboardEvent<HTMLElement>) => void;
} {
  const panelRef = useRef<HTMLElement>(null);

  useEffect(() => {
    const previous =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;
    focusPrimary(panelRef.current);
    return () => {
      previous?.focus();
    };
  }, []);

  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (event.key === "Escape") {
      event.preventDefault();
      onDismiss();
      return;
    }
    if (event.key === "Tab") {
      trapFocus(event, panelRef.current);
    }
  };

  return { panelRef, onKeyDown };
}

/** Le premier contrôle du dialogue reçoit le focus à l'ouverture. */
function focusPrimary(panel: HTMLElement | null): void {
  panel
    ?.querySelector<HTMLButtonElement>("[data-voice-launch-primary]")
    ?.focus();
}

/**
 * Garde le focus dans le dialogue : Tab et Maj+Tab bouclent entre ses
 * contrôles au lieu de rejoindre la page laissée derrière.
 */
function trapFocus(
  event: KeyboardEvent<HTMLElement>,
  panel: HTMLElement | null,
): void {
  if (panel === null) {
    return;
  }
  const focusable = Array.from(
    panel.querySelectorAll<HTMLElement>(
      'button:not([disabled]), a[href], input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])',
    ),
  ).filter((element) => element.offsetParent !== null);
  if (focusable.length === 0) {
    return;
  }
  const first = focusable[0];
  const last = focusable[focusable.length - 1];
  if (first === undefined || last === undefined) {
    return;
  }
  const active = document.activeElement;
  if (event.shiftKey && (active === first || active === panel)) {
    event.preventDefault();
    last.focus();
    return;
  }
  if (!event.shiftKey && active === last) {
    event.preventDefault();
    first.focus();
  }
}
