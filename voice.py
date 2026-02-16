#!/usr/bin/env python3
"""Voice assistant for OpenClaw — mic → VAD → STT → LLM → TTS → speaker."""

import asyncio
import io
import re
import subprocess
import sys
import time

import numpy as np
import onnxruntime as ort
import sounddevice as sd

# --- Constants ---
SAMPLE_RATE = 16000
TTS_SAMPLE_RATE = 24000
VAD_CHUNK = 512              # 32ms at 16kHz
SILENCE_TIMEOUT = 0.8        # seconds of silence to end recording
SPEECH_MIN_DURATION = 0.5    # ignore < 500ms (coughs, clicks)
VAD_THRESHOLD = 0.2
MIC_GAIN = 50                 # boost quiet mics (EDIFIER P180)
MIN_SPEECH_RATIO = 0.15       # at least 15% of frames must be speech
WHISPER_MODEL = "mlx-community/whisper-large-v3-turbo-q4"
TTS_VOICE = "pl-PL-MarekNeural"
TTS_RATE = "+50%"             # speaking speed: "-50%" to "+100%"
TTS_PITCH = "+200Hz"          # pitch shift: opos mode
OPENCLAW_URL = "http://localhost:18789/v1"
OPENCLAW_SESSION = "agent:main:main"
OPENCLAW_MODEL = "copilot-proxy/claude-opus-4.6"
OPENCLAW_TOKEN = "5bf664834f95c831e4ed288352db88a49c64844f956fc604"

VAD_MODEL_PATH = (
    "/Users/opos3000/Projects/macos-local-voice-agents/server/venv/lib/"
    "python3.12/site-packages/pipecat/audio/vad/data/silero_vad.onnx"
)

# --- VAD ---

def load_vad():
    """Load Silero ONNX model, return (session, initial_state)."""
    opts = ort.SessionOptions()
    opts.inter_op_num_threads = 1
    opts.intra_op_num_threads = 1
    session = ort.InferenceSession(VAD_MODEL_PATH, sess_options=opts)
    state = np.zeros((2, 1, 128), dtype=np.float32)
    return session, state


def vad_process(session, state, audio_chunk):
    """Run VAD on one 512-sample chunk. Returns (probability, new_state)."""
    input_data = audio_chunk.reshape(1, -1).astype(np.float32)
    ort_inputs = {
        "input": input_data,
        "state": state,
        "sr": np.array(SAMPLE_RATE, dtype=np.int64),
    }
    output, new_state = session.run(["output", "stateN"], ort_inputs)
    return float(output[0][0]), new_state


# --- Audio helpers ---

async def wait_for_speech(audio_queue, vad_session, vad_state):
    """
    Block until speech detected, record until silence, return audio buffer.
    Returns (audio_np_array, updated_vad_state) or (None, state) if too short.
    """
    from collections import deque
    pre_buffer_size = int(0.8 * SAMPLE_RATE / VAD_CHUNK)  # ~800ms
    pre_buffer = deque(maxlen=pre_buffer_size)
    recording = []
    is_speaking = False
    silence_start = None
    speech_chunks = 0

    while True:
        try:
            chunk = await asyncio.wait_for(audio_queue.get(), timeout=0.1)
        except asyncio.TimeoutError:
            continue

        boosted = np.clip(chunk * MIC_GAIN, -1.0, 1.0)
        prob, vad_state = vad_process(vad_session, vad_state, boosted)

        if not is_speaking:
            pre_buffer.append(chunk)
            if prob > VAD_THRESHOLD:
                is_speaking = True
                silence_start = None
                recording.extend(pre_buffer)
                pre_buffer.clear()
                speech_chunks += 1
        else:
            recording.append(chunk)
            if prob > VAD_THRESHOLD:
                silence_start = None
                speech_chunks += 1
            else:
                if silence_start is None:
                    silence_start = time.monotonic()
                elif time.monotonic() - silence_start > SILENCE_TIMEOUT:
                    break

    if not recording:
        return None, vad_state

    audio = np.concatenate(recording)
    duration = len(audio) / SAMPLE_RATE
    total_chunks = len(recording)
    speech_ratio = speech_chunks / total_chunks if total_chunks > 0 else 0

    if duration < SPEECH_MIN_DURATION or speech_ratio < MIN_SPEECH_RATIO:
        return None, vad_state

    return audio, vad_state


def drain_queue(queue):
    """Empty the queue to discard captured bot audio."""
    while not queue.empty():
        try:
            queue.get_nowait()
        except asyncio.QueueEmpty:
            break


# --- STT ---

WHISPER_HALLUCINATIONS = {
    "dziękuję za oglądanie", "dziekuje za ogladanie",
    "subskrybuj", "subscribe", "like and subscribe",
    "do zobaczenia", "napisy stworzone przez", "napisy wykonał",
    "tłumaczenie", "www.teletext.pl", "amara.org",
}


async def transcribe(audio):
    """Run MLX Whisper in thread, return text. Filters hallucinations."""
    import mlx_whisper

    def _run():
        # Prepend 500ms silence so Whisper doesn't trim first words
        pad = np.zeros(int(SAMPLE_RATE * 0.5), dtype=np.float32)
        padded = np.concatenate([pad, audio])
        result = mlx_whisper.transcribe(
            padded,
            path_or_hf_repo=WHISPER_MODEL,
            language="pl",
        )
        return result["text"].strip()

    text = await asyncio.to_thread(_run)
    if text.lower().rstrip(".!?,") in WHISPER_HALLUCINATIONS:
        return ""
    return text


# --- LLM ---

async def stream_response(text):
    """Send [VOICE] prefixed message to OpenClaw, yield text chunks."""
    from openai import AsyncOpenAI

    client = AsyncOpenAI(
        base_url=OPENCLAW_URL,
        api_key=OPENCLAW_TOKEN,
    )

    stream = await client.chat.completions.create(
        model=OPENCLAW_MODEL,
        messages=[{"role": "user", "content": f"[VOICE] {text}"}],
        stream=True,
        extra_headers={"x-openclaw-session-key": OPENCLAW_SESSION},
    )

    async for chunk in stream:
        delta = chunk.choices[0].delta if chunk.choices else None
        if delta and delta.content:
            yield delta.content


# --- TTS ---

SENTENCE_RE = re.compile(r'(?<=[.!?…])\s+|(?<=\n)')
# Strip emoji and other non-speakable unicode
EMOJI_RE = re.compile(
    "[\U00010000-\U0010ffff"  # supplementary planes (emoji, symbols)
    "\U0000200d"              # zero-width joiner
    "\U0000fe0f"              # variation selector
    "\U000020e3"              # combining enclosing keycap
    "]+", flags=re.UNICODE
)


def clean_for_tts(text):
    """Remove emoji and markdown artifacts before TTS."""
    text = EMOJI_RE.sub("", text)
    text = re.sub(r'\*+', '', text)       # bold/italic markdown
    text = re.sub(r'`+', '', text)        # code ticks
    text = re.sub(r'\s{2,}', ' ', text)   # collapse whitespace
    return text.strip()


async def tts_to_mp3(sentence):
    """edge_tts → MP3 bytes."""
    import edge_tts

    sentence = clean_for_tts(sentence)
    if not sentence:
        return b""

    communicate = edge_tts.Communicate(sentence, TTS_VOICE, rate=TTS_RATE, pitch=TTS_PITCH)
    mp3_buf = io.BytesIO()
    async for chunk_msg in communicate.stream():
        if chunk_msg["type"] == "audio":
            mp3_buf.write(chunk_msg["data"])

    return mp3_buf.getvalue()


async def play_mp3(mp3_bytes):
    """Play MP3 via ffplay (no sounddevice conflict)."""
    if not mp3_bytes:
        return
    proc = await asyncio.create_subprocess_exec(
        "ffplay", "-nodisp", "-autoexit", "-loglevel", "error", "-i", "pipe:0",
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    await proc.communicate(input=mp3_bytes)


async def speak_streaming(text_stream):
    """
    Collect full response, then TTS + play in one shot.
    Uses ffplay for playback to avoid sounddevice conflicts.
    Returns full response text.
    """
    full_response = ""
    async for chunk in text_stream:
        full_response += chunk

    text = full_response.strip()
    if text:
        mp3 = await tts_to_mp3(text)
        await play_mp3(mp3)

    return full_response


# --- UI ---

def status(msg):
    """Print colored status line."""
    print(f"\r\033[90m  [{msg}]\033[0m", end="", flush=True)


def clear_status():
    print("\r\033[K", end="", flush=True)


# --- Main ---

async def main():
    vad_session, vad_state = load_vad()
    audio_queue = asyncio.Queue(maxsize=200)
    loop = asyncio.get_event_loop()

    def audio_callback(indata, frames, time_info, cb_status):
        loop.call_soon_threadsafe(audio_queue.put_nowait, indata[:, 0].copy())

    print("Voice assistant ready. Speak to start. Ctrl+C to quit.\n")

    with sd.InputStream(
        samplerate=SAMPLE_RATE,
        channels=1,
        dtype="float32",
        blocksize=VAD_CHUNK,
        callback=audio_callback,
    ):
        while True:
            status("Listening...")
            audio, vad_state = await wait_for_speech(audio_queue, vad_session, vad_state)
            if audio is None:
                continue

            clear_status()
            status("Transcribing...")
            text = await transcribe(audio)
            if not text or text.strip() == "":
                continue

            clear_status()
            print(f"  You: {text}")

            status("Thinking...")
            text_gen = stream_response(text)

            clear_status()
            status("Speaking...")
            full_response = await speak_streaming(text_gen)
            clear_status()
            print(f"  Bot: {full_response}\n")

            # Drain mic queue to avoid feedback loop
            drain_queue(audio_queue)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        print("\n\nBye!")
