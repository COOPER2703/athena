import { describe, expect, it, vi } from "vitest";

import { createAudioPlayback } from "./playback";

/** Contexte audio factice : seule la surface utilisée par le lecteur existe. */
class FakeAudioContext {
  state: AudioContextState = "running";
  currentTime = 0;
  destination = {};
  readonly sources: FakeSource[] = [];
  readonly resume = vi.fn(async () => {
    this.state = "running";
  });
  readonly close = vi.fn(async () => undefined);
  readonly createBuffer = vi.fn((_channels: number, length: number) => ({
    duration: length / 24_000,
    copyToChannel: vi.fn(),
  }));
  readonly createBufferSource = vi.fn(() => {
    const source = new FakeSource();
    this.sources.push(source);
    return source;
  });
}

class FakeSource {
  buffer: unknown = null;
  readonly listeners = new Map<string, () => void>();
  readonly connect = vi.fn();
  readonly start = vi.fn();
  readonly stop = vi.fn(() => {
    this.listeners.get("ended")?.();
  });
  addEventListener(name: string, listener: () => void): void {
    this.listeners.set(name, listener);
  }
}

function playbackWith(context: FakeAudioContext) {
  return createAudioPlayback({
    createContext: () => context as unknown as AudioContext,
  });
}

describe("createAudioPlayback", () => {
  it("prépare la lecture et indique qu'elle est réellement active", async () => {
    const context = new FakeAudioContext();
    context.state = "suspended";
    const playback = playbackWith(context);

    await expect(playback.prepare()).resolves.toBe(true);

    expect(context.resume).toHaveBeenCalledTimes(1);
    // Préparer ne joue rien : aucune source n'est créée sans audio descendant.
    expect(context.createBufferSource).not.toHaveBeenCalled();
  });

  it("indique que la lecture reste bloquée quand le contexte n'est pas actif", async () => {
    const context = new FakeAudioContext();
    context.state = "suspended";
    // Un navigateur qui refuse la reprise sans geste laisse le contexte suspendu.
    context.resume.mockImplementation(async () => undefined);
    const playback = playbackWith(context);

    await expect(playback.prepare()).resolves.toBe(false);

    playback.push(Uint8Array.of(0, 0));
    expect(context.createBuffer).not.toHaveBeenCalled();
  });

  it("rend la main quand la reprise ne répond pas dans le délai", async () => {
    vi.useFakeTimers();
    const context = new FakeAudioContext();
    context.state = "suspended";
    // Un navigateur qui attend un geste peut laisser la promesse en suspens.
    context.resume.mockImplementation(() => new Promise(() => undefined));
    const playback = playbackWith(context);

    const pending = playback.prepare(50);
    await vi.advanceTimersByTimeAsync(60);

    await expect(pending).resolves.toBe(false);
    vi.useRealTimers();
  });

  it("garde le déblocage gestuel existant", async () => {
    const context = new FakeAudioContext();
    context.state = "suspended";
    const playback = playbackWith(context);

    playback.unlock();

    expect(context.resume).toHaveBeenCalledTimes(1);
    playback.push(Uint8Array.of(0, 0, 0, 1));
    expect(context.createBufferSource).toHaveBeenCalledTimes(1);
  });

  it("libère le contexte préparé sans condamner une reprise manuelle", async () => {
    const first = new FakeAudioContext();
    const second = new FakeAudioContext();
    const contexts = [first, second];
    const playback = createAudioPlayback({
      createContext: () =>
        (contexts.shift() ?? second) as unknown as AudioContext,
    });

    await expect(playback.prepare()).resolves.toBe(true);
    playback.release();
    expect(first.close).toHaveBeenCalledTimes(1);

    // Une préparation ultérieure recrée un contexte : le lecteur survit.
    await expect(playback.prepare()).resolves.toBe(true);
    expect(contexts).toHaveLength(0);
    expect(second.close).not.toHaveBeenCalled();
  });

  it("libère les sources et ferme le contexte au démontage", async () => {
    const context = new FakeAudioContext();
    const playback = playbackWith(context);

    await playback.prepare();
    playback.push(Uint8Array.of(0, 0));
    playback.dispose();

    expect(context.sources[0]?.stop).toHaveBeenCalled();
    expect(context.close).toHaveBeenCalledTimes(1);
  });
});
