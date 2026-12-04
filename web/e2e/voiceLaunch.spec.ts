import type { Page } from "@playwright/test";

import { expect, test } from "./fixtures";
import {
  expectVoiceReady,
  installVoiceProbe,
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

test("un micro refusé ne crée ni WebSocket ni Client Console", async ({
  page,
  server,
}) => {
  await refuseFirstMicrophone(page);
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  await page.goto(`${server.url}/conversation?voice=1`);

  await expect(
    page.getByText(/n'a pas pu démarrer automatiquement/),
    'le lancement doit échouer sans promettre de Session',
  ).toBeVisible();
  await expect(page).toHaveURL(`${server.url}/conversation`);
  expect(
    voiceTrace.sockets.length,
    `une préparation échouée ne doit ouvrir aucune WebSocket.\n${traceReport(voiceTrace)}`,
  ).toBe(0);

  const status = (await (
    await page.request.get(`${server.url}/api/status`)
  ).json()) as { session?: { console?: unknown } };
  expect(
    status.session?.console ?? false,
    "aucun Client Console ne doit exister après un échec de préparation",
  ).toBe(false);
  await expect(page.getByLabel("Message")).toBeVisible();
});

test("une Session d'un autre Client bloque sans WebSocket", async ({
  page,
  server,
}) => {
  const voiceTrace = watchVoice(page);
  await signIn(page, server);
  await server.occupySession();

  await page.goto(`${server.url}/conversation?voice=1`);

  await expect(
    page.getByRole("alert").filter({ hasText: "Athena est occupée" }).first(),
  ).toBeVisible();
  await page.waitForTimeout(500);
  expect(
    voiceTrace.sockets.length,
    `une occupation ne doit pas ouvrir de WebSocket.\n${traceReport(voiceTrace)}`,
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
});
