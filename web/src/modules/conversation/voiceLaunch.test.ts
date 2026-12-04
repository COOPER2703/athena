import { describe, expect, it } from "vitest";

import {
  consumeVoiceLaunch,
  journalBaseline,
  voiceLaunchRequested,
} from "./voiceLaunch";

describe("Lancement vocal : contrat d'URL", () => {
  it("reconnaît la valeur one-shot exacte", () => {
    expect(voiceLaunchRequested("?voice=1")).toBe(true);
    expect(voiceLaunchRequested("?other=page&voice=1")).toBe(true);
  });

  it("ignore les autres valeurs ou le paramètre absent", () => {
    expect(voiceLaunchRequested("")).toBe(false);
    expect(voiceLaunchRequested("?voice=0")).toBe(false);
    expect(voiceLaunchRequested("?voice=oui")).toBe(false);
    expect(voiceLaunchRequested("?voice")).toBe(false);
    expect(voiceLaunchRequested("?voices=1")).toBe(false);
  });

  it("retire le paramètre sans toucher aux autres", () => {
    expect(consumeVoiceLaunch("?voice=1")).toBe("");
    expect(consumeVoiceLaunch("?other=page&voice=1")).toBe("?other=page");
    expect(consumeVoiceLaunch("?voice=1&other=page")).toBe("?other=page");
    expect(consumeVoiceLaunch("?a=1&voice=1&b=2")).toBe("?a=1&b=2");
  });

  it("laisse une query sans intention intacte", () => {
    expect(consumeVoiceLaunch("?other=page")).toBe("?other=page");
    expect(consumeVoiceLaunch("")).toBe("");
  });
});

describe("Lancement vocal : repère du Journal", () => {
  it("prend l'identifiant maximal déjà lu", () => {
    expect(journalBaseline([{ id: 5 }, { id: 12 }, { id: 9 }])).toBe(12);
  });

  it("vaut zéro sur un Journal vide", () => {
    expect(journalBaseline([])).toBe(0);
  });
});
