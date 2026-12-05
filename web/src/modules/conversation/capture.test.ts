import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import {
  acquireMicrophone,
  CONTEXT_RESUME_TIMEOUT_MS,
  MICROPHONE_TIMEOUT_MS,
  startCapture,
} from "./capture";

/** Piste micro factice : `stop` est la seule observation qui compte. */
class FakeTrack {
  readonly stop = vi.fn();
}

class FakeStream {
  readonly tracks = [new FakeTrack()];
  getTracks(): FakeTrack[] {
    return this.tracks;
  }
}

class FakeSourceNode {
  readonly connect = vi.fn();
  readonly disconnect = vi.fn();
}

class FakeGainNode {
  gain = { value: 1 };
  readonly connect = vi.fn();
  readonly disconnect = vi.fn();
}

class FakeAnalyserNode {
  fftSize = 0;
  smoothingTimeConstant = 0;
  readonly connect = vi.fn();
  readonly disconnect = vi.fn();
  getFloatTimeDomainData(): void {}
}

class FakeAudioContext {
  state: AudioContextState = "running";
  destination = {};
  readonly addModule = vi.fn(async () => undefined);
  audioWorklet = { addModule: this.addModule };
  readonly resume = vi.fn(async () => undefined);
  readonly close = vi.fn(async () => undefined);
  readonly source = new FakeSourceNode();
  readonly analyser = new FakeAnalyserNode();
  readonly gain = new FakeGainNode();
  createMediaStreamSource = vi.fn(() => this.source);
  createAnalyser = vi.fn(() => this.analyser);
  createGain = vi.fn(() => this.gain);
}

class FakeWorkletNode {
  readonly port = { onmessage: null as ((event: MessageEvent) => void) | null };
  readonly connect = vi.fn();
  readonly disconnect = vi.fn();
}

let getUserMedia: ReturnType<typeof vi.fn>;

beforeEach(() => {
  getUserMedia = vi.fn(async () => new FakeStream());
  vi.stubGlobal("window", {
    isSecureContext: true,
    AudioContext: FakeAudioContext,
  });
  vi.stubGlobal("navigator", {
    mediaDevices: { getUserMedia },
  });
  vi.stubGlobal("AudioWorkletNode", FakeWorkletNode);
  vi.stubGlobal("URL", {
    createObjectURL: vi.fn(() => "blob:worklet"),
    revokeObjectURL: vi.fn(),
  });
});

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("startCapture", () => {
  it("réutilise un flux déjà acquis sans redemander la permission", async () => {
    const stream = new FakeStream();
    const context = new FakeAudioContext();

    const capture = await startCapture({
      stream: stream as unknown as MediaStream,
      context: context as unknown as AudioContext,
      onFrame: vi.fn(),
    });

    expect(getUserMedia).not.toHaveBeenCalled();
    expect(capture.stream).toBe(stream);
    capture.stop();
    // La capture possède le flux reçu : elle coupe ses pistes et ferme le
    // contexte préparé, sans seconde demande.
    expect(stream.tracks[0]?.stop).toHaveBeenCalledTimes(1);
    expect(context.close).toHaveBeenCalledTimes(1);
  });

  it("rend la capture quand un contexte suspendu ne répond pas", async () => {
    vi.useFakeTimers();
    const stream = new FakeStream();
    const context = new FakeAudioContext();
    context.state = "suspended";
    // Sans geste, la reprise peut rester en suspens indéfiniment.
    context.resume.mockImplementation(() => new Promise(() => undefined));

    const pending = startCapture({
      stream: stream as unknown as MediaStream,
      context: context as unknown as AudioContext,
      onFrame: vi.fn(),
    });
    await vi.advanceTimersByTimeAsync(CONTEXT_RESUME_TIMEOUT_MS + 1);
    const capture = await pending;

    // La session peut démarrer sans attendre : le contexte se reprendra au
    // premier geste, sans redemander le micro.
    expect(capture.ready()).toBe(false);
    capture.stop();
    vi.useRealTimers();
  });

  it("reprend un contexte suspendu à la demande et le signale", async () => {
    vi.useFakeTimers();
    const stream = new FakeStream();
    const context = new FakeAudioContext();
    context.state = "suspended";
    context.resume.mockImplementation(async () => undefined);

    const pending = startCapture({
      stream: stream as unknown as MediaStream,
      context: context as unknown as AudioContext,
      onFrame: vi.fn(),
    });
    await vi.advanceTimersByTimeAsync(CONTEXT_RESUME_TIMEOUT_MS + 1);
    const capture = await pending;
    expect(capture.ready()).toBe(false);

    context.resume.mockImplementation(async () => {
      context.state = "running";
    });
    await expect(capture.resume()).resolves.toBe(true);
    expect(capture.ready()).toBe(true);

    capture.stop();
    vi.useRealTimers();
  });

  it("borne la reprise demandée par un geste", async () => {
    vi.useFakeTimers();
    const stream = new FakeStream();
    const context = new FakeAudioContext();
    context.state = "suspended";
    context.resume.mockImplementation(() => new Promise(() => undefined));

    const pending = startCapture({
      stream: stream as unknown as MediaStream,
      context: context as unknown as AudioContext,
      onFrame: vi.fn(),
    });
    await vi.advanceTimersByTimeAsync(CONTEXT_RESUME_TIMEOUT_MS + 1);
    const capture = await pending;

    const resumed = capture.resume();
    await vi.advanceTimersByTimeAsync(CONTEXT_RESUME_TIMEOUT_MS + 1);
    await expect(resumed).resolves.toBe(false);

    capture.stop();
    vi.useRealTimers();
  });

  it("attend la permission manuelle sans borne de temps", async () => {
    vi.useFakeTimers();
    let resolveMicrophone: ((stream: FakeStream) => void) | null = null;
    getUserMedia.mockImplementationOnce(
      () =>
        new Promise<FakeStream>((resolve) => {
          resolveMicrophone = resolve;
        }),
    );

    const pending = startCapture({ onFrame: vi.fn() });
    let settled = false;
    void pending.then(
      () => {
        settled = true;
      },
      () => {
        settled = true;
      },
    );

    // Bien au-delà du délai de l'essai automatique : le geste manuel attend
    // toujours la réponse de l'utilisateur à la permission.
    await vi.advanceTimersByTimeAsync(MICROPHONE_TIMEOUT_MS + 1_000);
    expect(settled).toBe(false);

    if (resolveMicrophone !== null) {
      (resolveMicrophone as (stream: FakeStream) => void)(new FakeStream());
    }
    const capture = await pending;
    expect(getUserMedia).toHaveBeenCalledTimes(1);
    capture.stop();
    vi.useRealTimers();
  });

  it("libère le flux et le contexte fournis quand la préparation échoue", async () => {
    const stream = new FakeStream();
    const context = new FakeAudioContext();
    context.addModule.mockRejectedValueOnce(new Error("module illisible"));

    await expect(
      startCapture({
        stream: stream as unknown as MediaStream,
        context: context as unknown as AudioContext,
        onFrame: vi.fn(),
      }),
    ).rejects.toMatchObject({ code: "audio_worklet_failed" });

    expect(stream.tracks[0]?.stop).toHaveBeenCalledTimes(1);
    expect(context.close).toHaveBeenCalledTimes(1);
  });
});

describe("acquireMicrophone", () => {
  it("traduit un refus de permission en code stable", async () => {
    getUserMedia.mockRejectedValueOnce(
      Object.assign(new Error("refusé"), { name: "NotAllowedError" }),
    );

    await expect(acquireMicrophone()).rejects.toMatchObject({
      code: "microphone_denied",
    });
  });

  it("abandonne sur annulation et coupe un flux qui arrive ensuite", async () => {
    let resolveLate: ((stream: FakeStream) => void) | null = null;
    const late = new FakeStream();
    getUserMedia.mockImplementationOnce(
      () =>
        new Promise<FakeStream>((resolve) => {
          resolveLate = resolve;
        }),
    );
    const controller = new AbortController();

    const pending = acquireMicrophone(10_000, controller.signal);
    const expectation = expect(pending).rejects.toMatchObject({
      code: "microphone_unavailable",
    });
    controller.abort();
    await expectation;

    if (resolveLate !== null) {
      (resolveLate as (stream: FakeStream) => void)(late);
    }
    await Promise.resolve();
    await Promise.resolve();
    expect(late.tracks[0]?.stop).toHaveBeenCalledTimes(1);
  });

  it("borne l'attente et coupe un flux qui arrive après le délai", async () => {
    vi.useFakeTimers();
    let resolveLate: ((stream: FakeStream) => void) | null = null;
    const late = new FakeStream();
    getUserMedia.mockImplementationOnce(
      () =>
        new Promise<FakeStream>((resolve) => {
          resolveLate = resolve;
        }),
    );

    const pending = acquireMicrophone(50);
    const expectation = expect(pending).rejects.toMatchObject({
      code: "microphone_unavailable",
    });
    await vi.advanceTimersByTimeAsync(60);
    await expectation;

    // Le flux demandé trop tard ne reste pas ouvert en arrière-plan.
    if (resolveLate !== null) {
      (resolveLate as (stream: FakeStream) => void)(late);
    }
    await Promise.resolve();
    await Promise.resolve();
    expect(late.tracks[0]?.stop).toHaveBeenCalledTimes(1);
    vi.useRealTimers();
  });
});
