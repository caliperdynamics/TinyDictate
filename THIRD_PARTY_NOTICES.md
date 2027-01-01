# Third-party notices

Tiny Dictate is licensed under the Apache License, Version 2.0 (see `LICENSE`).
Source code: https://github.com/caliperdynamics/TinyDictate

## tinyasr

Tiny Dictate links [tinyasr](https://github.com/dkaraush/tinyasr) statically. The library,
speech recognition model (English subset of `en-ru-uk`) and paragraph model (`tinypar.tpar`) are
licensed under the Apache License, Version 2.0 (see `LICENSE`). The upstream Git revision is
recorded in `scripts/tinyasr.rev`, bundled as `Licenses/tinyasr.rev`.

Tiny Dictate modifies `src/session.rs` at build time for a 240 ms live refresh interval
and a provisional full stop after 720 ms of detected silence. The standard build uses
`scripts/english-model.py` to retain shared and English weights and tokens, omitting
the Russian and Ukrainian language entries, dedicated rows and tokens. Additional
TinyASR packs download unmodified from the same revision on request.

- The tinyasr models were trained primarily on YODAS v3 (ESPnet, CC BY 3.0):
  https://huggingface.co/datasets/espnet/yodas3

## Silero VAD

Voice activity detection uses [Silero VAD](https://github.com/snakers4/silero-vad) (`silero_vad.onnx`).

- License: MIT (`LICENSES/silero-vad-LICENSE.txt`).
- Copyright (c) 2020-present Silero Team.

## Apple frameworks

Tiny Dictate uses Apple system frameworks (AppKit, AVFoundation, ApplicationServices, CoreGraphics).

## Sparkle

Tiny Dictate embeds [Sparkle 2.11.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1)
for optional update checks and signed updates. The app includes the framework's license and
third-party notices in `Contents/Resources/Licenses/Sparkle.txt`.
