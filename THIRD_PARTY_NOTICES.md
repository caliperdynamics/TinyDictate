# Third-party notices

Tiny Dictate is licensed under the GNU General Public License, version 3 or later (see `LICENSE`).
Its corresponding source code is this repository: https://github.com/caliperdynamics/TinyDictate

## tinyasr

Tiny Dictate links [tinyasr](https://github.com/dkaraush/tinyasr) statically and bundles its model files
(`model.tzf` from `en-ru-uk`, `tinypar.tpar`).

- License: GNU GPL v3.0 or later (`LICENSE`), with an additional permission for app-store distribution
  (`LICENSES/tinyasr-LICENSE-EXCEPTION.md`).
- Source code: https://github.com/dkaraush/tinyasr
- The tinyasr models were trained primarily on YODAS v3 (ESPnet, CC BY 3.0):
  https://huggingface.co/datasets/espnet/yodas3

## Silero VAD

Voice activity detection uses [Silero VAD](https://github.com/snakers4/silero-vad) (`silero_vad.onnx`).

- License: MIT (`LICENSES/silero-vad-LICENSE.txt`).
- Copyright (c) 2020-present Silero Team.

## llama.cpp

Optional text cleanup runs on [llama.cpp](https://github.com/ggml-org/llama.cpp) (`llama.framework`, build b13876).

- License: MIT (`LICENSES/llama.cpp-LICENSE.txt`).
- Copyright (c) 2023-2026 The ggml authors.

## S1-mini

Text cleanup uses [S1-mini](https://huggingface.co/superwhisper/s1-mini-GGUF) by Superwhisper. The app downloads
it on request and does not bundle it.

- License: Apache 2.0 with an additional naming term: products must keep identifying the model as "S1-mini" by "Superwhisper".
- Derived from Qwen3-0.6B, Copyright 2024 Alibaba Cloud (Apache 2.0).

## Apple frameworks

Tiny Dictate uses Apple system frameworks (AppKit, AVFoundation, ApplicationServices, CoreGraphics).

## Sparkle

Tiny Dictate embeds [Sparkle 2.11.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1)
for optional update checks and signed updates. The app includes the framework's license and
third-party notices in `Contents/Resources/Licenses/Sparkle.txt`.
