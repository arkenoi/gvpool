# Third-party components

The MIT licence in `LICENSE` covers the files written for this project. These
three change code of others and have the licence of that code:

| Path | What | Licence |
|---|---|---|
| `proxy/patches/0001-mirage-xen-larger-grant-table.patch` | patch for [mirage-xen](https://github.com/mirage/mirage-xen) | ISC |
| `proxy/patches/0002-mirage-qubes-peer-and-versions.patch` | patch for [mirage-qubes](https://github.com/mirage/mirage-qubes) | BSD-2-Clause |
| `backend/gvisor/fewer-calls.patch` | patch for [gVisor](https://github.com/google/gvisor) | Apache-2.0 |

What `build.sh` packs contains much more, and each part keeps its own licence:

- `gvpool-backend.tar.gz`: gVisor (Apache-2.0, two of its programs
  changed by the patch above), Tor Browser and files of Debian
  packages from the image of
  [qtb](https://github.com/arkenoi/fata-morgana/blob/main/THIRD-PARTY.md), an X
  server with its libraries from the machine that built it, and the Rust crates
  in `backend/Cargo.lock`
- `gvpool-dom0.tar.gz`: Solo5, the OCaml runtime, the libraries in
  `proxy/gvp-proxy-xen.opam.locked`, and those of
  [qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor) if its image
  is packed too, and the Linux kernel (GPL-2.0) of the version that `build.sh`
  names, unchanged, with the settings in `kernel/config`

Whoever passes the bundles on has to pass on those licences, and for the parts
under the GPL and LGPL the source as well.

This is not a product of the Tor Project or the Qubes OS Project, and neither
endorses it.

## mirage-xen, `lib/bindings/gnttab.c`

    Copyright (c) 2020 Martin Lucina <martin@lucina.net>

    Permission to use, copy, modify, and distribute this software for any
    purpose with or without fee is hereby granted, provided that the above
    copyright notice and this permission notice appear in all copies.

    THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
    WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
    MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
    ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
    WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
    ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
    OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

## mirage-qubes

    Copyright (c) 2015 Thomas Leonard
    All rights reserved.

    Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

    1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.

    2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
