# Acknowledgements

- **[FX3 Director](https://github.com/saadsells/fx3-director)** by Saad Sells. This fork builds on the original [MIT-licensed app](LICENSE).
- **[amaran-light-cli](https://github.com/theontho/amaran-cli)** by Mahyar McDonald (MIT). The way to talk to amaran Desktop was learned from this project.
- **[libgphoto2](https://github.com/gphoto/libgphoto2)** by the [gPhoto project and contributors](https://github.com/gphoto/libgphoto2/blob/v2.5.34/AUTHORS). Its PTP definitions informed the USB drivers. The [optional read-only helper](docs/GPHOTO.md) links to the locally installed library and uses its camera and port modules. The library carries its own [GNU LGPL notice](https://github.com/gphoto/libgphoto2/blob/v2.5.34/COPYING).
- **[CineRemote](https://github.com/jimmyvegas29/cineremote/tree/v1.1.12)** by jimmyvegas29 and CineRemote contributors. The [Blackmagic Camera helper](docs/BLACKMAGIC.md) uses its pairing, WebRTC and message modules. The [MIT license](Helpers/Blackmagic/vendor/cineremote/LICENSE) accompanies the modules in source and in phone-enabled builds.
- **[OBS Studio](https://obsproject.com)** and its websocket, which do the recording. OBS is not included.
- **[Claude](https://claude.com)** by Anthropic, an optional provider for directing, scripting and review. Claude Code also helped write the original app.
- **[Codex](https://developers.openai.com/codex/cli/)** by OpenAI, an optional provider for directing, scripting and review.
- **[Gemma 4](https://ai.google.dev/gemma)** by Google. The optional hybrid prompter downloads the selected [E2B](https://huggingface.co/google/gemma-4-E2B-it-qat-q4_0-gguf) or [E4B](https://huggingface.co/google/gemma-4-E4B-it-qat-q4_0-gguf) weights separately.
- **[llama.cpp](https://github.com/ggml-org/llama.cpp/tree/v1.2.0)** and **[ggml](https://github.com/ggml-org/ggml/tree/v1.3.0)** by the ggml authors (MIT), **[LLVM OpenMP](https://openmp.llvm.org/)** (Apache 2.0 with LLVM exceptions) and **[OpenSSL](https://www.openssl.org/)** (Apache 2.0). Gemma-enabled builds include copies relocated for the app bundle and their license notices in `Contents/Resources/Gemma`.
