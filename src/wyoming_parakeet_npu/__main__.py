"""Wyoming server for Parakeet TDT 0.6B v3 multilingual on Intel NPU.

Loads the model via onnx_asr, then replaces its encoder + decoder/joint
ORT InferenceSessions with OpenVINO NPU-compiled shims. The encoder uses
multi-bucket dispatch (one compiled blob per audio length, picked at request
time) with optional lazy loading for large buckets.

Designed for one specific use case: smart-home / dictation STT on Intel
Core Ultra CPUs with the AI Boost NPU. No model selection, no quantization
selection — just Parakeet TDT 0.6B v3.
"""
from __future__ import annotations

import argparse
import asyncio
import logging
import os
import sys
from functools import partial

import onnx_asr
import onnxruntime
import openvino as ov
from wyoming.info import AsrModel, AsrProgram, Attribution, Info
from wyoming.server import AsyncServer

from . import __version__
from .handler import ParakeetEventHandler
from .shims import OpenVinoDecoderShim, OpenVinoEncoderShim

_LOGGER = logging.getLogger(__name__)

MODEL_REPO = os.environ.get("MODEL_REPO", "OpenVoiceOS/primeline-parakeet-onnx")
MODEL_NAME = MODEL_REPO.rsplit("/", 1)[-1]
# The primeLine fine-tune is German-only; the NVIDIA original is multilingual.
MODEL_LANGUAGES = ["de"] if "primeline" in MODEL_REPO.lower() else None
SUPPORTED_LANGUAGES = (
    "en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "uk",
    "bg", "hr", "cs", "da", "et", "fi", "el", "hu", "lv", "lt",
    "mt", "ro", "sk", "sl", "sv",
)


def _parse_buckets(s: str | None) -> list[float]:
    return [float(x) for x in s.split(",") if x.strip()] if s else []


def _build_wyoming_info(default_language: str) -> Info:
    return Info(asr=[AsrProgram(
        name="parakeet-npu",
        description=f"{MODEL_NAME} (Parakeet TDT) on Intel NPU (OpenVINO)",
        attribution=Attribution(
            name="dannerph/wyoming-parakeet-on-intel-npu",
            url="https://github.com/dannerph/wyoming-parakeet-on-intel-npu",
        ),
        installed=True,
        version=__version__,
        models=[AsrModel(
            name=MODEL_NAME,
            description=f"ASR (default language: {default_language})",
            attribution=Attribution(
                name="NVIDIA NeMo (model) + onnx-asr (pipeline)",
                url=f"https://huggingface.co/{MODEL_REPO}",
            ),
            installed=True,
            languages=MODEL_LANGUAGES or list(SUPPORTED_LANGUAGES),
            version="0.1",
        )],
    )])


async def main() -> None:
    parser = argparse.ArgumentParser(
        prog="wyoming-parakeet-npu",
        description="Wyoming STT server for Parakeet TDT on Intel NPU",
    )
    parser.add_argument(
        "--uri",
        default=os.environ.get("WYOMING_URI", "tcp://0.0.0.0:10300"),
        help="Wyoming server URI (default: tcp://0.0.0.0:10300)",
    )
    parser.add_argument(
        "--data-dir",
        default=os.environ.get("DATA_DIR", "/data"),
        help="Directory holding the model files and OpenVINO cache (default: /data)",
    )
    parser.add_argument(
        "--language",
        default=os.environ.get("LANGUAGE", "en"),
        choices=SUPPORTED_LANGUAGES,
        help="Default transcription language when the client does not specify one",
    )
    parser.add_argument(
        "--encoder-buckets",
        default=os.environ.get("ENCODER_BUCKETS", "5"),
        help="Comma-separated EAGER bucket sizes in seconds (default: 5)",
    )
    parser.add_argument(
        "--encoder-lazy-buckets",
        default=os.environ.get("ENCODER_LAZY_BUCKETS", "20"),
        help="Comma-separated LAZY bucket sizes in seconds (default: 20)",
    )
    parser.add_argument(
        "--device",
        default=os.environ.get("DEVICE", "NPU"),
        choices=["CPU", "GPU", "NPU"],
        help="OpenVINO device for both encoder and decoder (default: NPU)",
    )
    parser.add_argument("--debug", action="store_true",
                        help="Enable DEBUG-level logging")
    parser.add_argument("--version", action="version", version=__version__)
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.DEBUG if args.debug else logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )

    _LOGGER.info("wyoming-parakeet-on-intel-npu v%s", __version__)
    # Probe only the requested device: Core.available_devices instantiates every
    # plugin, and the CPU plugin can crash (heap corruption) in some LXC setups.
    try:
        device_name = ov.Core().get_property(args.device, "FULL_DEVICE_NAME")
    except Exception as exc:
        _LOGGER.error(
            "Requested device %s not available (%s). "
            "Make sure the NPU device is passed through to the container.",
            args.device, exc,
        )
        sys.exit(1)
    _LOGGER.info("OpenVINO device %s: %s", args.device, device_name)

    model_dir = os.path.join(args.data_dir, MODEL_NAME)
    encoder_onnx = os.path.join(model_dir, "encoder-model.onnx")
    decoder_ir = os.path.join(args.data_dir, "static_decoder", MODEL_NAME, "decoder-static.xml")
    cache_dir = os.path.join(args.data_dir, "ov_cache")

    for required, label in [(encoder_onnx, "FP32 encoder ONNX"),
                            (decoder_ir, "static decoder IR")]:
        if not os.path.exists(required):
            _LOGGER.error(
                "%s not found at %s. The entrypoint should fetch it on first run; "
                "if you bypassed the entrypoint, run scripts/bootstrap.py manually.",
                label, required,
            )
            sys.exit(1)

    # 1. Load the onnx_asr pipeline (uses INT8 ORT sessions internally — we'll
    #    immediately replace them).
    _LOGGER.info("Loading onnx_asr pipeline (model=%s, quantization=int8) ...", MODEL_NAME)
    model = onnx_asr.load_model(
        model="nemo-conformer-tdt",
        path=model_dir,
        providers=["CPUExecutionProvider"],
        sess_options=onnxruntime.SessionOptions(),
        quantization="int8",
    )

    # 2. Replace the encoder + decoder with OpenVINO shims.
    #    IMPORTANT: assign on `model.asr.*`, not on `model.*` — the adapter
    #    wrapper does not proxy attribute writes.
    eager = _parse_buckets(args.encoder_buckets)
    lazy = _parse_buckets(args.encoder_lazy_buckets)
    _LOGGER.info("Encoder buckets: eager=%s lazy=%s on %s", eager, lazy, args.device)
    model.asr._encoder = OpenVinoEncoderShim(
        onnx_path=encoder_onnx,
        device=args.device,
        cache_dir=cache_dir,
        eager_seconds=eager,
        lazy_seconds=lazy,
    )
    model.asr._decoder_joint = OpenVinoDecoderShim(
        ir_path=decoder_ir,
        device=args.device,
        cache_dir=cache_dir,
    )

    # 3. Run the wyoming server.
    server = AsyncServer.from_uri(args.uri)
    model_lock = asyncio.Lock()
    info = _build_wyoming_info(args.language)
    _LOGGER.info("Ready. Listening on %s", args.uri)
    await server.run(partial(
        ParakeetEventHandler, info, model, model_lock,
        default_language=args.language,
    ))


def run() -> None:
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    run()
