import { E2E_PASSWORD, E2E_USERNAME } from "./constants";
import { expect, test } from "./fixtures";
import { signIn, traceReport, watchVoice } from "./voiceHelpers";

/**
 * Parcours 6 — le Lancement vocal survit à la connexion (ticket #231).
 *
 * L'intention `?voice=1` traverse l'écran de connexion par le `from` existant :
 * elle est conservée avec le chemin et la query, puis consommée une fois la
 * Console rouverte. Pendant l'Installation, le lien est ignoré : aucune voix,
 * aucun Client Console, aucune intention à retardement.
 *
 * Le repli est un ticket voisin (#229) : l'assertion porte sur le contrat
 * observable partagé (barre vocale **ou** écran « Touchez pour parler »), pas
 * sur ses détails internes.
 */

test.use({ serverState: "installed", permissions: ["microphone"] });

test("voice=1 traverse la connexion et démarre après reconnexion", async ({
  page,
  server,
}) => {
  const voiceTrace = watchVoice(page);
  await signIn(page, server);

  // --- Déconnexion -------------------------------------------------------
  await page.getByRole("button", { name: "Se déconnecter" }).click();
  await expect(page).toHaveURL(/\/login$/);

  // --- Lien ouvert sans Ticket : la connexion mémorise la route ----------
  await page.goto(`${server.url}/conversation?voice=1`);
  await expect(
    page.getByRole("heading", { name: "Connexion" }),
  ).toBeVisible();
  await expect(page).toHaveURL(/\/login$/);
  // La connexion ne doit rien lancer : l'intention attend le Ticket.
  expect(
    voiceTrace.sockets.length,
    `aucune WebSocket vocale ne doit s'ouvrir avant la connexion.\n${traceReport(voiceTrace)}`,
  ).toBe(0);

  await page.getByLabel("Nom du Compte").fill(E2E_USERNAME);
  await page.getByLabel("Mot de passe").fill(E2E_PASSWORD);
  await page.getByRole("button", { name: "Se connecter" }).click();

  // --- Après connexion : intention consommée, URL nettoyée, voix lancée --
  await expect(page).toHaveURL(`${server.url}/conversation`);
  const voiceBar = page.getByRole("region", {
    name: "Conversation vocale",
  });
  const fallback = page.getByText(
    /Touchez pour parler|n'a pas pu démarrer automatiquement/,
  );
  await expect
    .poll(
      async () =>
        (await voiceBar.count()) > 0 || (await fallback.count()) > 0,
      {
        message: `après connexion, la voix doit démarrer ou montrer le repli.\n${traceReport(voiceTrace)}`,
      },
    )
    .toBe(true);

  expect(new URL(page.url()).searchParams.get("voice")).toBeNull();
});

test.describe("pendant l'Installation", () => {
  test.use({ serverState: "fresh" });

  test("voice=1 est ignoré : Installation, aucune WebSocket vocale", async ({
    page,
    server,
  }) => {
    const voiceTrace = watchVoice(page);

    await page.goto(`${server.url}/conversation?voice=1`);

    await expect(
      page.getByRole("heading", { name: "Créer le Compte" }),
    ).toBeVisible();
    await expect(page).toHaveURL(/\/installation$/);
    expect(page.url()).not.toContain("voice=1");

    // Laisse le temps à une éventuelle intention retardée de se manifester :
    // la preuve est l'absence de WebSocket, pas une durée choisie.
    await page.waitForTimeout(1_000);
    expect(
      voiceTrace.sockets.length,
      `l'Installation ne doit ouvrir aucune WebSocket vocale.\n${traceReport(voiceTrace)}`,
    ).toBe(0);
    await expect(
      page.getByRole("heading", { name: "Créer le Compte" }),
    ).toBeVisible();
  });
});
