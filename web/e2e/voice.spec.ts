import { audioStarts, installAudioProbe } from "./audio";
import {
  E2E_VOICE_BUSY,
  E2E_VOICE_HEARD,
  E2E_VOICE_REPLY,
} from "./constants";
import { expect, test } from "./fixtures";
import {
  expectVoiceReady,
  installVoiceProbe,
  signIn,
  traceReport,
  voiceProbe,
  watchVoice,
} from "./voiceHelpers";

test.use({ serverState: "installed", permissions: ["microphone"] });

test("refus sans préemption, puis conversation vocale simulée", async ({
  page,
  server,
}) => {
  await installAudioProbe(page);
  await installVoiceProbe(page);
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  const voiceBar = page.getByRole("region", {
    name: "Conversation vocale",
  });

  // --- Refus : un Client desktop tient déjà la Session -------------------
  await server.occupySession();
  await page.getByRole("button", { name: "Parler" }).click();

  const refused = page
    .getByRole("alert")
    .filter({ hasText: "Conversation vocale indisponible" });
  await expect(
    refused,
    "la Console doit refuser plutôt que préempter la Session du desktop",
  ).toBeVisible();
  await expect(refused).toContainText(E2E_VOICE_BUSY);
  expect(
    voiceTrace.refusals.some((line) => line.includes("session_busy")),
    `le serveur doit refuser en session_busy.\n${traceReport(voiceTrace)}`,
  ).toBe(true);
  await expect(page.getByLabel("Message")).toBeVisible();
  await expect(voiceBar).toHaveCount(0);
  // Le desktop n'a pas été préempté : la Session en cours n'est pas celle de
  // la Console (`session.console` reste faux).
  const during = (await (
    await page.request.get(`${server.url}/api/status`)
  ).json()) as { session: { state: string; console: boolean } };
  expect(during.session.state).not.toBe("Idle");
  expect(during.session.console).toBe(false);
  await refused.getByRole("button", { name: "Fermer" }).click();

  // Le desktop est libéré, et le noyau revient au Repos : le départ suivant
  // ne court pas après une Session en cours de fermeture.
  await server.releaseSession();

  // --- Départ : « Connexion… » avant « Parlez » --------------------------
  await page.getByRole("button", { name: "Parler" }).click();
  await expectVoiceReady(voiceBar, voiceTrace);

  const connected = await voiceProbe(page);
  expect(
    connected.statuses,
    "les états visibles doivent montrer la connexion puis l'écoute",
  ).toContain("Connexion…");
  expect(connected.statuses.indexOf("Connexion…")).toBeLessThan(
    connected.statuses.indexOf("Parlez"),
  );

  // --- Les mots de la personne apparaissent, en direct -------------------
  await expect(
    page.getByText(E2E_VOICE_HEARD, { exact: true }).first(),
    "le faux modèle doit avoir entendu l'audio du micro simulé",
  ).toBeVisible({ timeout: 20_000 });

  // --- Réponse d'Athena : texte, état et audio ---------------------------
  await expect(
    page.getByText(E2E_VOICE_REPLY, { exact: true }).first(),
    "la réponse du faux modèle doit arriver dans le fil",
  ).toBeVisible();
  await expect(voiceBar.getByText("Athena répond", { exact: true })).toBeVisible();
  await expect.poll(() => audioStarts(page)).toBeGreaterThan(0);

  const live = await voiceProbe(page);
  expect(
    live.liveLines.some(
      (line) => line.includes(E2E_VOICE_HEARD) && line.includes("en direct"),
    ),
    "la parole de la personne doit être passée par une ligne « en direct »",
  ).toBe(true);

  // --- Changer de zone ne coupe ni le micro ni la lecture ----------------
  // La voix vit au-dessus du routeur : quitter la Conversation puis y revenir
  // ne doit ni rouvrir de WebSocket, ni rendre la barre de saisie, ni la
  // sourdine. Le bandeau « en conversation » suit l'onglet dans toutes les
  // zones, et ramène à la Conversation.
  const socketsBefore = voiceTrace.sockets.length;
  await page.getByRole("link", { name: "Réglages" }).click();
  await expect(page).toHaveURL(/\/settings$/);
  await expect(
    page.getByRole("button", { name: /en conversation/i }),
    "l'indicateur de conversation doit rester visible hors de la Conversation",
  ).toBeVisible();

  await page.getByRole("button", { name: /en conversation/i }).click();
  await expect(page).toHaveURL(/\/conversation$/);
  await expect(voiceBar).toBeVisible();
  await expect(
    voiceBar.getByText("Athena répond", { exact: true }),
    "la conversation doit être intacte après un aller-retour de zone",
  ).toBeVisible();
  await expect(page.getByLabel("Message")).toHaveCount(0);
  await expect(page.getByRole("button", { name: "Couper le son" })).toHaveCount(0);
  expect(
    voiceTrace.sockets.length,
    `changer de zone ne doit pas rouvrir le WebSocket vocal.\n${traceReport(voiceTrace)}`,
  ).toBe(socketsBefore);

  // --- La croix termine et rend la barre de saisie -----------------------
  await voiceBar.getByRole("button", { name: "Terminer" }).click();
  await expect(page.getByLabel("Message")).toBeVisible();
  await expect(voiceBar).toHaveCount(0);
  await expect(
    page.getByText("Vous avez terminé la conversation."),
  ).toBeVisible();

  // Le Journal reprend les deux lignes, chacune une seule fois.
  await expect(page.getByText(E2E_VOICE_HEARD, { exact: true })).toHaveCount(1);
  await expect(page.getByText(E2E_VOICE_REPLY, { exact: true })).toHaveCount(1);
  await expect(page.getByText("Voix", { exact: true }).first()).toBeVisible();
});
