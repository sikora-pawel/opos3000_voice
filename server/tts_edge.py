import asyncio
import io
from typing import AsyncGenerator

from loguru import logger
import edge_tts

from pipecat.frames.frames import (
    ErrorFrame,
    Frame,
    TTSAudioRawFrame,
    TTSStartedFrame,
    TTSStoppedFrame,
)
from pipecat.services.tts_service import TTSService


class EdgeTTSService(TTSService):
    """Edge TTS service using Microsoft's free neural voices."""

    def __init__(
        self,
        *,
        voice: str = "pl-PL-MarekNeural",
        sample_rate: int = 24000,
        **kwargs,
    ):
        super().__init__(sample_rate=sample_rate, **kwargs)
        self._voice = voice

    def can_generate_metrics(self) -> bool:
        return True

    async def run_tts(self, text: str, context_id: str = "") -> AsyncGenerator[Frame, None]:
        logger.debug(f"{self}: Generating TTS [{text}]")

        try:
            await self.start_ttfb_metrics()
            await self.start_tts_usage_metrics(text)

            yield TTSStartedFrame()

            communicate = edge_tts.Communicate(
                text,
                self._voice,
                rate="+10%",
            )

            first_chunk = True
            audio_data = bytearray()

            async for chunk in communicate.stream():
                if chunk["type"] == "audio":
                    if first_chunk:
                        await self.stop_ttfb_metrics()
                        first_chunk = False
                    audio_data.extend(chunk["data"])

            # edge-tts returns mp3, need to decode to raw PCM
            raw_audio = await self._decode_mp3(bytes(audio_data))

            CHUNK_SIZE = self.chunk_size
            for i in range(0, len(raw_audio), CHUNK_SIZE):
                chunk = raw_audio[i : i + CHUNK_SIZE]
                if len(chunk) > 0:
                    yield TTSAudioRawFrame(chunk, self.sample_rate, 1)
                    await asyncio.sleep(0.001)

        except Exception as e:
            logger.error(f"Error in edge-tts: {e}")
            yield ErrorFrame(error=str(e))
        finally:
            await self.stop_ttfb_metrics()
            yield TTSStoppedFrame()

    async def _decode_mp3(self, mp3_data: bytes) -> bytes:
        """Decode MP3 to raw PCM using ffmpeg."""
        proc = await asyncio.create_subprocess_exec(
            "ffmpeg", "-i", "pipe:0",
            "-f", "s16le",
            "-acodec", "pcm_s16le",
            "-ar", str(self.sample_rate),
            "-ac", "1",
            "-loglevel", "error",
            "pipe:1",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        stdout, stderr = await proc.communicate(mp3_data)
        if proc.returncode != 0:
            raise RuntimeError(f"ffmpeg error: {stderr.decode()}")
        return stdout
