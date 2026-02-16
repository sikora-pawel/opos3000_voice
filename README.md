# Opos 3000 Voice

Voice interface for [OpenClaw](https://openclaw.ai) AI agent on macOS Apple Silicon.

## Current system (`voice.py`)

Single Python file, sequential loop, no frameworks:

```
Mic (sounddevice) -> VAD (Silero ONNX) -> STT (MLX Whisper) -> OpenClaw API -> TTS (Edge TTS) -> Speaker (ffplay)
```

### Components

| Stage | Tech | Details |
|-------|------|---------|
| Input | sounddevice | 16kHz mono, EDIFIER P180 USB-C |
| VAD | Silero ONNX | 32ms chunks, 50x mic gain for quiet headset |
| STT | MLX Whisper | `whisper-large-v3-turbo-q4`, Polish |
| LLM | OpenClaw | Streaming via OpenAI-compatible API, session `agent:main:main` |
| TTS | Edge TTS | `pl-PL-MarekNeural`, +50% speed, +200Hz pitch |
| Output | ffplay | Separate process to avoid sounddevice conflicts |

### Run

```bash
cd ~/Projects/macos-local-voice-agents
./server/venv/bin/python voice.py
```

### Menu bar toggle

```bash
swiftc -o VoiceToggle VoiceToggle.swift -framework AppKit
./VoiceToggle
```

## Planned improvements

See [VOICE_IMPROVEMENTS.md](VOICE_IMPROVEMENTS.md) for research on:
- Wake word detection ("Hej Opos")
- Faster end-of-turn detection (Smart Turn v3.2)
- Barge-in (interrupting bot mid-speech)
- Better STT (Qwen3-ASR-1.7B, NVIDIA Canary)

## Legacy

`server/` and `OposVoice/` contain the old Pipecat + WebRTC + React stack. Superseded by `voice.py`.
