# Static Linux SDK: what the release binaries link in

`make release` builds with Swift's Static Linux SDK (0.1.0 for Swift 6.4.3),
which links these libraries into `lnxbenchd` itself. The SDK carries no licence
files, so these are each project's own, fetched on 2026-11-26. Checked
against the x86_64 binary's contents (version strings and symbols).

| Library | In lnxbenchd for | Licence | File | From |
|---|---|---|---|---|
| Swift standard library, Foundation, Dispatch | the runtime | Apache-2.0 with the Runtime Library Exception | `swift.txt` | https://raw.githubusercontent.com/swiftlang/swift/main/LICENSE.txt |
| swift-foundation-icu (ICU 76 data and code) | dates, text | Apache-2.0 (the package); Unicode License v3 (ICU) | `swift-foundation-icu.txt`, `icu.txt` | https://raw.githubusercontent.com/swiftlang/swift-foundation-icu/main/LICENSE.md, https://raw.githubusercontent.com/unicode-org/icu/main/LICENSE |
| libc++, libc++abi, libunwind, compiler-rt builtins | C++ and low-level runtime | Apache-2.0 with LLVM Exceptions | `llvm.txt` | https://raw.githubusercontent.com/llvm/llvm-project/main/LICENSE.TXT |
| musl 1.2.5 | the C library | MIT | `musl.txt` | https://git.musl-libc.org/cgit/musl/plain/COPYRIGHT?h=v1.2.5 |
| libcurl 8.15 | Foundation's URLSession (the push relay) | curl (MIT-style) | `curl.txt` | https://raw.githubusercontent.com/curl/curl/master/COPYING |
| BoringSSL (libssl, libcrypto) | TLS for libcurl | Apache-2.0, older parts under the OpenSSL/ISC terms in the file | `boringssl.txt` | https://raw.githubusercontent.com/google/boringssl/main/LICENSE |
| zlib | libcurl | zlib | `zlib.txt` | https://raw.githubusercontent.com/madler/zlib/master/LICENSE |
| mimalloc | the memory allocator | MIT | `mimalloc.txt` | https://raw.githubusercontent.com/microsoft/mimalloc/master/LICENSE |

A glibc build on a host (`make install`) links the system's own libraries
instead, dynamically.
