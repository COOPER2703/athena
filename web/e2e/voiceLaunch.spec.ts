import type { Page } from "@playwright/test";

import { E2E_SLOW_MESSAGE } from "./constants";
import { expect, test } from "./fixtures";
import {
  expectVoiceReady,
  installMicrophoneProbe,
  installVoiceProbe,
  microphoneCalls,
  signIn,
  traceReport,
  voiceProbe,
  watchVoice,
} from "./voiceHelpers";

/**
 * Parcours 5 — Lancement vocal depuis un lien (`/conversation?voice=1`).
 *
 * Le lien n'est pas un secret : c'est une intention one-shot que la Console
 * retire de l'URL, puis tente de consommer après le premier Journal et une
 * relecture de l'occupation. Aucune WebSocket, aucun Client Console et aucune
 * Session ne doivent exister avant que la préparation ait réussi.
 */

test.use({ serverState: "installed", permissions: ["microphone"] });

/** Refuse le premier `getUserMedia`, puis laisse le second aboutir. */
async function refuseFirstMicrophone(page: Page): Promise<void> {
  await page.addInitScript(() => {
    const media = navigator.mediaDevices;
    if (media === undefined) {
      return;
    }
    const original = media.getUserMedia.bind(media);
    let calls = 0;
    media.getUserMedia = (constraints?: MediaStreamConstraints) => {
      calls += 1;
      if (calls === 1) {
        return Promise.reject(
          new DOMException("Permission refusée pour le test", "NotAllowedError"),
        );
      }
      return original(constraints);
    };
  });
}

test("voice=1 démarre sans clic, nettoie l'URL et ne rejoue pas au rechargement", async ({
  page,
  server,
}) => {
  await installVoiceProbe(page);
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  await page.goto(`${server.url}/conversation?voice=1&other=page`);

  // Le paramètre est consommé tout de suite, les autres restent intacts.
  await expect(page).toHaveURL(`${server.url}/conversation?other=page`);

  const voiceBar = page.getByRole("region", {
    name: "Conversation vocale",
  });
  await expectVoiceReady(voiceBar, voiceTrace);

  const connected = await voiceProbe(page);
  expect(connected.statuses).toContain("Connexion…");
  expect(connected.statuses.indexOf("Connexion…")).toBeLessThan(
    connected.statuses.indexOf("Parlez"),
  );
  expect(
    voiceTrace.sockets.length,
    `un seul démarrage automatique doit ouvrir une WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(1);
  expect(new URL(page.url()).searchParams.get("voice")).toBeNull();

  // --- One-shot : un rechargement ne relance pas la voix -----------------
  const socketsBeforeReload = voiceTrace.sockets.length;
  await page.reload();
  await expect(page.getByRole("button", { name: "Parler" })).toBeVisible();
  // Laisse le journal et un éventuel effet de lancement se produire : la
  // preuve est l'absence de nouvelle WebSocket, pas une durée choisie.
  await page.waitForTimeout(1_000);
  expect(
    voiceTrace.sockets.length,
    `le rechargement ne doit pas rouvrir de WebSocket vocale.\n${traceReport(voiceTrace)}`,
  ).toBe(socketsBeforeReload);
  await expect(voiceBar).toHaveCount(0);
  await expect(page.getByLabel("Message")).toBeVisible();
});

test("un micro refusé affiche le repli sans rien créer, puis le tap démarre la voix", async ({
  page,
  server,
}) => {
  await refuseFirstMicrophone(page);
  await installVoiceProbe(page);
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  await page.goto(`${server.url}/conversation?voice=1`);

  const fallback = page.getByRole("dialog", { name: "Touchez pour parler" });
  await expect(
    fallback,
    "une préparation bloquée par le navigateur doit proposer le repli gestuel",
  ).toBeVisible();
  await expect(
    fallback.getByRole("status"),
    "le repli doit dire qu'aucune conversation n'a démarré",
  ).toContainText(/aucune conversation/i);
  await expect(
    fallback.getByRole("button", { name: "Parler" }),
    "le geste principal doit recevoir le focus",
  ).toBeFocused();
  await expect(page).toHaveURL(`${server.url}/conversation`);
  expect(
    voiceTrace.sockets.length,
    `une préparation échouée ne doit ouvrir aucune WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);

  const status = (await (
    await page.request.get(`${server.url}/api/status`)
  ).json()) as {
    session?: { state?: string; console?: unknown; session_id?: unknown };
  };
  expect(
    status.session?.console ?? false,
    "aucun Client Console ne doit exister après un échec de préparation",
  ).toBe(false);
  expect(
    status.session?.state ?? "Idle",
    "aucune Session ne doit exister avant le tap",
  ).toBe("Idle");

  // --- Le tap lance le flux vocal ordinaire ------------------------------
  const voiceBar = page.getByRole("region", {
    name: "Conversation vocale",
  });
  await fallback.getByRole("button", { name: "Parler" }).click();
  await expect(fallback).toHaveCount(0);
  await expectVoiceReady(voiceBar, voiceTrace);
  expect(
    voiceTrace.sockets.length,
    `le tap doit ouvrir exactement une WebSocket vocale.\n${traceReport(voiceTrace)}`,
  ).toBe(1);
  await expect(page).toHaveURL(`${server.url}/conversation`);
});

test("le repli se referme au clavier et rend la Conversation en texte", async ({
  page,
  server,
}) => {
  await refuseFirstMicrophone(page);
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  await page.goto(`${server.url}/conversation?voice=1`);

  const fallback = page.getByRole("dialog", { name: "Touchez pour parler" });
  await expect(fallback).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(fallback).toHaveCount(0);
  await expect(page.getByLabel("Message")).toBeVisible();
  expect(
    voiceTrace.sockets.length,
    `refermer le repli ne doit ouvrir aucune WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);
});

test("un navigateur sans voix affiche le refus existant, pas le repli", async ({
  page,
  server,
}) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, "mediaDevices", {
      value: undefined,
      configurable: true,
    });
  });
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  await page.goto(`${server.url}/conversation?voice=1`);

  await expect(
    page.getByRole("dialog", { name: "Touchez pour parler" }),
    "un cas que le geste ne peut pas corriger ne doit pas proposer le repli",
  ).toHaveCount(0);
  await expect(
    page
      .getByRole("alert")
      .filter({ hasText: "Conversation vocale indisponible" }),
  ).toBeVisible();
  expect(
    voiceTrace.sockets.length,
    `un navigateur sans voix ne doit ouvrir aucune WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);
});

test("une Session d'un autre Client affiche l'occupation, puis Réessayer démarre la voix", async ({
  page,
  server,
}) => {
  await installMicrophoneProbe(page);
  const voiceTrace = watchVoice(page);
  await signIn(page, server);
  await server.occupySession();

  await page.goto(`${server.url}/conversation?voice=1`);

  const busy = page.getByRole("dialog", { name: "Athena est occupée" });
  await expect(
    busy,
    "une Session tenue par un autre Client doit ouvrir l'écran d'occupation",
  ).toBeVisible();
  await expect(
    busy.getByRole("button", { name: "Réessayer" }),
    "« Réessayer » doit recevoir le focus",
  ).toBeFocused();
  await expect(page).toHaveURL(`${server.url}/conversation`);
  expect(
    voiceTrace.sockets.length,
    `une occupation ne doit pas ouvrir de WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);
  expect(
    await microphoneCalls(page),
    "l'écran d'occupation ne doit pas demander le micro",
  ).toBe(0);

  const status = (await (
    await page.request.get(`${server.url}/api/status`)
  ).json()) as {
    session?: { state?: string; session_id?: string; console?: boolean };
  };
  expect(status.session?.state).not.toBe("Idle");
  expect(
    status.session?.console,
    "la Session du Client desktop ne doit pas être préemptée",
  ).toBe(false);

  // --- Toujours occupée : « Réessayer » relit et laisse l'écran en place --
  await busy.getByRole("button", { name: "Réessayer" }).click();
  await page.waitForTimeout(300);
  await expect(busy).toBeVisible();
  expect(
    voiceTrace.sockets.length,
    `un réessai encore occupé ne doit pas ouvrir de WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);
  expect(await microphoneCalls(page)).toBe(0);

  // --- Libération : « Réessayer » lance le flux gestuel ------------------
  await server.releaseSession();
  await busy.getByRole("button", { name: "Réessayer" }).click();
  await expect(busy).toHaveCount(0);

  const voiceBar = page.getByRole("region", {
    name: "Conversation vocale",
  });
  await expectVoiceReady(voiceBar, voiceTrace);
  expect(
    voiceTrace.sockets.length,
    `un réessai libre doit ouvrir exactement une WebSocket vocale.\n${traceReport(voiceTrace)}`,
  ).toBe(1);
});

test("l'écran d'occupation se referme et rend la Conversation en texte", async ({
  page,
  server,
}) => {
  const voiceTrace = watchVoice(page);
  await signIn(page, server);
  await server.occupySession();

  await page.goto(`${server.url}/conversation?voice=1`);

  const busy = page.getByRole("dialog", { name: "Athena est occupée" });
  await expect(busy).toBeVisible();
  await busy.getByRole("button", { name: "Continuer en texte" }).click();
  await expect(busy).toHaveCount(0);
  await expect(page.getByLabel("Message")).toBeVisible();
  expect(
    voiceTrace.sockets.length,
    `revenir au texte ne doit ouvrir aucune WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);
});

test("un Tour texte en cours bloque le lancement, puis Réessayer démarre la voix", async ({
  page,
  server,
}) => {
  await signIn(page, server);

  // Le Tour lent vit dans son onglet : l'ouverture du lien dans un second
  // onglet n'interrompt pas la réponse en cours.
  await page.getByLabel("Message").fill(E2E_SLOW_MESSAGE);
  await page.getByRole("button", { name: "Envoyer" }).click();
  await expect(page.getByRole("button", { name: "Interrompre" })).toBeVisible();

  const other = await page.context().newPage();
  await installMicrophoneProbe(other);
  const voiceTrace = watchVoice(other);
  await other.goto(`${server.url}/conversation?voice=1`);

  const busy = other.getByRole("dialog", { name: "Athena est occupée" });
  await expect(
    busy,
    "un Tour en cours doit ouvrir l'écran d'occupation",
  ).toBeVisible();
  expect(
    voiceTrace.sockets.length,
    `un Tour en cours ne doit pas ouvrir de WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);
  expect(
    await microphoneCalls(other),
    "un Tour en cours ne doit pas demander le micro",
  ).toBe(0);

  const during = (await (
    await other.request.get(`${server.url}/api/status`)
  ).json()) as { session?: { state?: string; console?: boolean } };
  expect(during.session?.state).not.toBe("Idle");
  expect(during.session?.console).toBe(false);

  // --- Le Tour se termine, l'occupation disparaît -----------------------
  await page.getByRole("button", { name: "Interrompre" }).click();
  await expect(page.getByText("Tour interrompu")).toBeVisible();
  await expect
    .poll(async () => {
      const response = await other.request.get(`${server.url}/api/status`);
      const snapshot = (await response.json()) as {
        session: { state: string };
      };
      return snapshot.session.state;
    })
    .toBe("Idle");

  await busy.getByRole("button", { name: "Réessayer" }).click();
  await expect(busy).toHaveCount(0);

  const voiceBar = other.getByRole("region", {
    name: "Conversation vocale",
  });
  await expectVoiceReady(voiceBar, voiceTrace);
  expect(
    voiceTrace.sockets.length,
    `un réessai après le Tour doit ouvrir une WebSocket vocale.\n${traceReport(voiceTrace)}`,
  ).toBe(1);
  expect(await microphoneCalls(other)).toBeGreaterThan(0);
});
