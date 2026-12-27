# Third-Party Licenses

TailRemote is licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** (see [LICENSE](LICENSE)).

TailRemote links against the following third-party open-source libraries:

| Component | Platform | License | Source |
|---|---|---|---|
| **Mbed TLS** | macOS, Windows | Apache-2.0 OR GPL-2.0-or-later | https://github.com/Mbed-TLS/mbedtls |
| **WebRTC M158** | macOS builds that bundle WebRTC.framework | BSD-3-Clause, see the accompanying WebRTC-LICENSE.txt in those builds | https://github.com/stasel/WebRTC |
| **Monocypher 4.0.2** | Windows, Linux and the desktop viewer (`shared/monocypher*`) | BSD-2-Clause OR CC0-1.0 | https://monocypher.org |
| **x264** | Linux, optional system library with TAILREMOTE_ENABLE_X264=ON | GPL-2.0-or-later | https://www.videolan.org/developers/x264.html |

### Desktop viewer (`viewer-desktop/`, Windows / Linux)

| Component | Use | License | Source |
|---|---|---|---|
| **SDL 3.4.22** | statically linked | Zlib | https://github.com/libsdl-org/SDL |
| **Dear ImGui 1.93.1** | statically linked | MIT, Copyright (c) 2014-2026 Omar Cornut | https://github.com/ocornut/imgui |
| **FFmpeg 9.1** (libavcodec, libavutil, libswresample) | statically linked on Windows, system library on Linux | LGPL-2.1-or-later | https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz |
| **nlohmann/json 3.12.0** | header only | MIT, Copyright (c) 2013-2025 Niels Lohmann | https://github.com/nlohmann/json |
| **libcurl**, **OpenSSL** | system libraries on Linux | curl, Apache-2.0 | https://curl.se, https://openssl.org |

The Windows FFmpeg build contains only the H.264, H.265 and Opus decoders. Its exact configuration is in
`viewer-desktop/cmake/ffmpeg-win.sh`, and `viewer-desktop/build-win.sh` rebuilds and relinks the whole program.

### Optional Runtime Downloads (Not Bundled)

- **Virtual Display Driver** (Windows, MIT, https://github.com/VirtualDrivers/Virtual-Display-Driver): optionally downloaded and installed on demand when the user enables virtual displays.

### Test & Benchmark Dependencies (Not Bundled in Releases)

- **RTCAudioDeviceSupport** (macOS tests only, BSD-3-Clause): used solely by `MediaTransportTests` (see [macos/Sources/RTCAudioDeviceSupport/LICENSE](macos/Sources/RTCAudioDeviceSupport/LICENSE)).

---

### Opus / RFC 6716 BSD-3-Clause License Notice

`shared/TailOpus.c` incorporates CELT reference tables and range-coding / bit-allocation algorithms derived from Opus / RFC 6716:

```text
Copyright 2001-2011 Xiph.Org, Skype Limited, Octasic,
                    Jean-Marc Valin, Timothy B. Terriberry,
                    CSIRO, Gregory Maxwell, Mark Borgerding,
                    Erik de Castro Lopo

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of Internet Society, IETF or IETF Trust, nor the
names of specific contributors, may be used to endorse or promote
products derived from this software without specific prior written
permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

---

### Monocypher BSD-2-Clause License Notice

`shared/monocypher.c`, `shared/monocypher-ed25519.c` and their headers are unmodified copies from Monocypher 4.0.2:

```text
Copyright (c) 2017-2023, Loup Vaillant
Copyright (c) 2017-2019, Michael Savage
Copyright (c) 2017-2023, Fabio Scotoni
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the
   distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## BlackHole (macos/MicDriver/BlackHole.c)

The optional “CC 远程麦克风” audio driver is a modified build of BlackHole v0.7.3 (commit fd80bb03a7e64de91f95698acff67168d28ab195), Copyright (C) 2019–2026 Existential Audio Inc., licensed under GPL-3.0. The source file is unmodified; build options are in `macos/MicDriver/config.h` and the license is in `macos/MicDriver/LICENSE`. It is not affiliated with or endorsed by Existential Audio Inc. https://github.com/ExistentialAudio/BlackHole
