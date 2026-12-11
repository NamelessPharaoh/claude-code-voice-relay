"""Spike: does the Realtime API return input-audio transcription events?

Sends src/voice_relay/sample.wav (resampled to 24 kHz PCM16 mono) over one
Mini session and prints every event type. Spends credits: run once.
Key is read from the voice-relay .env, never printed.
"""
import asyncio, base64, json, os, time, wave
import numpy as np
import websockets
from dotenv import dotenv_values

KEY = dotenv_values(os.path.expanduser("~/.config/voice-relay/.env"))["ELEVENLABS_API_KEY"]
MODEL = "eleven_realtime_v1_mini"
WAV = os.path.join(os.path.dirname(__file__), "..", "..", "src", "voice_relay", "sample.wav")
T0 = time.monotonic()


def pcm24k():
    with wave.open(WAV) as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2
        rate, raw = w.getframerate(), w.readframes(w.getnframes())
    x = np.frombuffer(raw, dtype="<i2").astype(np.float64)
    n = int(len(x) * 24000 / rate)
    y = np.interp(np.linspace(0, len(x) - 1, n), np.arange(len(x)), x)
    return np.clip(y, -32768, 32767).astype("<i2").tobytes()


def show(ev):
    k = ev["type"]
    extra = ""
    if "transcript" in ev:
        extra = f" transcript={ev['transcript']!r}"
    elif k == "error":
        extra = " " + json.dumps(ev.get("error"))[:400]
    elif k in ("session.created", "session.updated"):
        s = ev.get("session", {})
        extra = " input=" + json.dumps(s.get("audio", {}).get("input", {}))[:300]
    print(f"[{time.monotonic()-T0:5.1f}s] {k}{extra}", flush=True)


async def main():
    url = f"wss://api.elevenlabs.io/v1/convai/realtime?model={MODEL}"
    async with websockets.connect(url, additional_headers={"xi-api-key": KEY}) as ws:
        show(json.loads(await ws.recv()))  # session.created
        # Field value for the transcription model is not documented; try in order
        # while the session stays open, printing each rejection verbatim.
        for tr in ({"model": "scribe_v2_realtime"}, {"model": "scribe_v1"}, {}):
            print("trying transcription config", json.dumps(tr), flush=True)
            await ws.send(json.dumps({"type": "session.update", "session": {
                "type": "realtime", "model": MODEL, "output_modalities": ["text"],
                "instructions": "Reply with one short word.",
                "audio": {"input": {"transcription": tr}}}}))
            ev = json.loads(await ws.recv()); show(ev)
            while ev["type"] not in ("session.updated", "error"):
                ev = json.loads(await ws.recv()); show(ev)
            if ev["type"] == "session.updated":
                break
        data = pcm24k()
        for i in range(0, len(data), 9600):  # 200 ms chunks
            await ws.send(json.dumps({"type": "input_audio_buffer.append",
                                      "audio": base64.b64encode(data[i:i + 9600]).decode()}))
        await ws.send(json.dumps({"type": "input_audio_buffer.commit"}))
        print(f"[{time.monotonic()-T0:5.1f}s] sent {len(data)} bytes + commit", flush=True)
        while True:
            show(json.loads(await ws.recv()))


try:
    asyncio.run(asyncio.wait_for(main(), 10))
except Exception as e:
    print("stopped:", type(e).__name__, e, f"after {time.monotonic()-T0:.1f}s")
