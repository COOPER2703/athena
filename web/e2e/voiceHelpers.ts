import type { Locator, Page } from "@playwright/test";

import { E2E_PASSWORD, E2E_USERNAME } from "./constants";
import { expect, type E2EServer } from "./fixtures";

/**
 * Helpers partagés des parcours vocaux (tickets #187, #226).
 *
 * Ils observent le contrat public : ce qui est rendu, les trames réellement
 * reçues et les WebSockets réellement ouvertes. Le parcours existant et le
 * Lancement vocal s'appuient sur les mêmes sondes plutôt que d'en inventer.
 */

declare global {
  interface Window {
    __athenaVoiceProbe?: {
      statuses: string[];
      liveLines: string[];
    };
    __athenaMicProbe?: {
      calls: number;
      stopped: number;
    };
  }
}

/**
 * Sonde d'interface vocale : elle enregistre ce qui a été **réellement** rendu.
 *
 * « Connexion… » peut disparaître avant le premier contrôle Playwright ; une
 * sonde branchée avant le chargement de la page observe la séquence sans
 * ajouter de délai arbitraire. Elle retient aussi les lignes du fil marquées
 * « en direct », que la relecture du Journal remplace ensuite.
 */
export async function installVoiceProbe(page: Page): Promise<void> {
  await page.addInitScript(() => {
    const statuses: string[] = [];
    const liveLines = new Set<string>();
    const probe = { statuses, liveLines: [] as string[] };
    Object.defineProperty(window, "__athenaVoiceProbe", {
      value: probe,
      configurable: true,
    });

    const recordStatus = (): void => {
      const bar = document.querySelector(
        'section[aria-label="Conversation vocale"]',
      );
      const status = bar?.querySelector('[role="status"]');
      const text = status?.textContent?.trim() ?? "";
      if (text !== "" && statuses[statuses.length - 1] !== text) {
        statuses.push(text);
      }
    };

    const recordLiveArticles = (node: Node): void => {
      if (!(node instanceof Element)) {
        return;
      }
      const articles = node.matches("article")
        ? [node]
        : Array.from(node.querySelectorAll("article"));
      for (const article of articles) {
        const text = article.textContent?.trim() ?? "";
        if (text.includes("en direct")) {
          liveLines.add(text);
        }
      }
    };

    // On observe le document lui-même : à l'exécution du script d'init,
    // `document.documentElement` peut ne pas exister encore.
    new MutationObserver((records) => {
      recordStatus();
      for (const record of records) {
        for (const node of record.addedNodes) {
          recordLiveArticles(node);
        }
      }
      probe.liveLines = Array.from(liveLines);
    }).observe(document, {
      childList: true,
      subtree: true,
      characterData: true,
    });
  });
}

export async function voiceProbe(
  page: Page,
): Promise<{ statuses: string[]; liveLines: string[] }> {
  return page.evaluate(() => {
    return window.__athenaVoiceProbe ?? { statuses: [], liveLines: [] };
  });
}

/**
 * Compte les appels réels à `getUserMedia`, sans refuser ni modifier le flux.
 *
 * L'écran d'occupation promet qu'aucun micro n'est demandé : la preuve est le
 * compteur, pas l'absence d'un bouton. Il est branché avant le chargement de
 * la page pour couvrir la préparation préalable.
 */
export async function installMicrophoneProbe(page: Page): Promise<void> {
  await page.addInitScript(() => {
    const probe = { calls: 0, stopped: 0 };
    Object.defineProperty(window, "__athenaMicProbe", {
      value: probe,
      configurable: true,
    });
    const media = navigator.mediaDevices;
    if (media === undefined) {
      return;
    }
    const original = media.getUserMedia.bind(media);
    media.getUserMedia = async (constraints?: MediaStreamConstraints) => {
      probe.calls += 1;
      const stream = await original(constraints);
      // Compte les pistes réellement coupées : un abandon doit rendre le micro.
      for (const track of stream.getTracks()) {
        const stop = track.stop.bind(track);
        track.stop = () => {
          probe.stopped += 1;
          stop();
        };
      }
      return stream;
    };
  });
}

export async function microphoneCalls(page: Page): Promise<number> {
  return page.evaluate(() => window.__athenaMicProbe?.calls ?? 0);
}

/** Pistes micro réellement coupées, pour prouver qu'un abandon libère le flux. */
export async function microphoneStops(page: Page): Promise<number> {
  return page.evaluate(() => window.__athenaMicProbe?.stopped ?? 0);
}

export async function signIn(page: Page, server: E2EServer): Promise<void> {
  await page.goto(server.url);
  await page.getByLabel("Nom du Compte").fill(E2E_USERNAME);
  await page.getByLabel("Mot de passe").fill(E2E_PASSWORD);
  await page.getByRole("button", { name: "Se connecter" }).click();
  await expect(page).toHaveURL(/\/conversation$/);
}

/** Ce que le serveur a réellement envoyé sur les WebSockets vocaux. */
export interface VoiceTrace {
  /** Une entrée par ouverture de `/api/voice` : une reconnexion s'y voit. */
  sockets: string[];
  /** Trames descendantes, JSON telles quelles ou marqueur de binaire. */
  frames: string[];
  /** Refus décodés, pour expliquer une conversation qui n'a jamais démarré. */
  refusals: string[];
}

function frameType(payload: string): string {
  try {
    const parsed: unknown = JSON.parse(payload);
    if (
      typeof parsed === "object" &&
      parsed !== null &&
      "type" in parsed &&
      typeof (parsed as { type: unknown }).type === "string"
    ) {
      return (parsed as { type: string }).type;
    }
  } catch {
    // Trame binaire ou JSON illisible : le marqueur suffit au diagnostic.
  }
  return "binaire/illisible";
}

/**
 * Observe le contrat réel du WebSocket vocal.
 *
 * Le parcours n'attend pas « Parlez » dans le vide : si la trame `ready`
 * n'arrive jamais, l'échec liste les trames et les refus effectivement reçus,
 * sans pause arbitraire.
 */
export function watchVoice(page: Page): VoiceTrace {
  const trace: VoiceTrace = { sockets: [], frames: [], refusals: [] };
  page.on("websocket", (socket) => {
    if (!socket.url().includes("/api/voice")) {
      return;
    }
    trace.sockets.push(socket.url());
    socket.on("framereceived", (frame) => {
      const payload =
        typeof frame.payload === "string" ? frame.payload : "<binaire>";
      trace.frames.push(payload);
      try {
        const parsed = JSON.parse(payload) as {
          type?: unknown;
          data?: { code?: unknown; message?: unknown };
        };
        if (parsed.type === "refused") {
          trace.refusals.push(
            `${String(parsed.data?.code)} — ${String(parsed.data?.message)}`,
          );
        }
      } catch {
        // Une trame binaire n'explique pas un refus : rien à ajouter.
      }
    });
  });
  return trace;
}

export function traceReport(trace: VoiceTrace): string {
  const frames = trace.frames.map(frameType);
  return [
    `WebSockets vocaux ouverts : ${trace.sockets.length}`,
    `trames descendantes : ${frames.length === 0 ? "aucune" : frames.join(", ")}`,
    `refus : ${trace.refusals.length === 0 ? "aucun" : trace.refusals.join(" | ")}`,
  ].join("\n");
}

/** « Parlez » n'apparaît qu'après `ready` : l'échec doit le prouver. */
export async function expectVoiceReady(
  voiceBar: Locator,
  trace: VoiceTrace,
): Promise<void> {
  try {
    await expect(voiceBar.getByText("Parlez", { exact: true })).toBeVisible({
      timeout: 20_000,
    });
  } catch (error) {
    throw new Error(
      `la trame ready n'est jamais arrivée.\n${traceReport(trace)}\n${String(error)}`,
    );
  }
  // « Parlez » dérive de `ready` : la trame est forcément déjà enregistrée.
  expect(trace.frames.map(frameType), traceReport(trace)).toContain("ready");
}
