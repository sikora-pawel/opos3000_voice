# Voice Assistant — Planned Improvements

Research done 2026-02-16. Come back when better mic is available.

## 1. Wake Word ("Hej Opos")

| Opcja | Jak dziala | Polski | Setup |
|-------|-----------|--------|-------|
| **local-wake** | Nagrywasz 3-4 sample glosem, DTW matching | Dowolny jezyk | `pip install local-wake`, zero treningu |
| **Porcupine** (Picovoice) | Wpisujesz "Opos" w konsoli, dostajesz .ppn | TAK (17 jezykow) | Free tier, wymaga API key |
| **openWakeWord** | TTS-generated training data | Tylko EN oficjalnie | Mozliwe PL via Piper TTS |

Rekomendacja: zacznij od **local-wake** (zero setup, single-user, language-agnostic). Fallback: Porcupine z polskim modelem.

## 2. Szybsza odpowiedz

| Zmiana | Zysk | Trudnosc |
|--------|------|----------|
| **SILENCE_TIMEOUT 0.8 -> 0.4s** | ~400ms mniej | 1 linia kodu |
| **Smart Turn v3.2** (pipecat-ai) | ~500ms mniej | Model ~8M params, wspiera PL, dziala na audio (intonacja) |
| **Spekulatywne LLM** | ~200-500ms | Wysylasz transcript po 200ms ciszy, anulujesz jesli user mowi dalej |

Smart Turn v3.2: open-source (BSD), [github.com/pipecat-ai/smart-turn](https://github.com/pipecat-ai/smart-turn), HuggingFace: `pipecat-ai/smart-turn-v3`. Dziala na surowym audio, wspiera polski.

## 3. Barge-in (przerywanie bota)

EDIFIER P180 to headset -> praktycznie zero bleedback -> nie potrzeba echo cancellation.

Dwa podejscia:
- **sd.play() + sd.stop()**: natychmiastowe zatrzymanie, ale mielismy problemy z jakoscia dzwieku przy jednoczesnym InputStream
- **ffplay subprocess + proc.terminate()**: prostsze, ale lekkie opoznienie na kill

Podczas odtwarzania monitorowac VAD z wyzszym thresholdem (0.4), wymagac >200ms ciaglej mowy przed barge-in.

## 4. Lepszy STT dla polskiego

| Model | WER (MLS, z PL) | Szybkosc na M4 | Uwagi |
|-------|-----------------|----------------|-------|
| **Whisper large-v3-turbo Q4** (obecny) | ~8.6 | bazowy | Solidny, sprawdzony |
| **Qwen3-ASR-1.7B** (mlx-audio) | **8.55** | 3.66x (8-bit) | [github.com/moona3k/mlx-qwen3-asr](https://github.com/moona3k/mlx-qwen3-asr) |
| **NVIDIA Canary-1b-v2** | 6.64 (FLEURS) | via parakeet-mlx | [github.com/senstella/parakeet-mlx](https://github.com/senstella/parakeet-mlx) |
| **Aspik101/distil-whisper-large-v3-pl** | ~8.6 (est.) | 3x szybszy | Polski distilled Whisper |
| **Lightning-SimulWhisper** | - | ~15x speedup | Streaming MLX/CoreML |

Najciekawsze: Qwen3-ASR-1.7B (bije Whisper, ma MLX port) i Canary-1b-v2 (najnizszy WER na PL).

## Kolejnosc wdrazania

1. SILENCE_TIMEOUT 0.8 -> 0.4s (instant win)
2. Barge-in (ffplay terminate)
3. Wake word (local-wake)
4. Przetestowac Qwen3-ASR via mlx-audio
5. Smart Turn v3.2 (inteligentny endpointing)
