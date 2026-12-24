<p align="center">
  <a href="https://usedover.app">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="assets/logo/lockup-on-dark.svg">
      <img src="assets/logo/lockup-on-light.svg" alt="Dover" height="72">
    </picture>
  </a>
</p>

<p align="center">An API client with no browser inside.</p>

<p align="center">
  <a href="https://github.com/qoinly/dover/tags"><img src="https://img.shields.io/github/v/tag/qoinly/dover?sort=semver&label=release" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="License: AGPL-3.0"></a>
  <a href="https://ziglang.org/download/"><img src="https://img.shields.io/badge/zig-0.17.1-f7a41d" alt="Zig 0.17.1"></a>
</p>

<p align="center">
  <a href="https://usedover.app/download">Download</a> ·
  <a href="https://usedover.app/docs">Docs</a> ·
  <a href="https://usedover.app/changelog">Changelog</a>
</p>

Dover is an API client for HTTP, gRPC, GraphQL, WebSocket and Server-Sent Events. It is a native
app written in Zig: a few MB to download, quick to start, and light on memory and battery. Your
collections are plain files on your machine, and Dover works offline.

Download it from [usedover.app](https://usedover.app) for macOS, Windows and Linux. Android is in
beta, and iOS is coming soon.

## What it does

- Requests over HTTP/1.1, gRPC (with server reflection and `.proto` files), GraphQL (with
  introspection and subscriptions), WebSocket and Server-Sent Events. HTTP/2 works over cleartext
  (h2c) today; HTTP/2 over TLS is next.
- Collections, folders, environments and variables, stored as plain files you can keep in git.
- Pre-request and post-response scripts, with assertions.
- Imports Postman, Insomnia and Bruno collections, and OpenAPI specs.
- Generates code for curl, JavaScript, Node.js, Python, Go, Java, Kotlin, Swift, PHP, Rust,
  grpcurl and wscat.
- `dov`, a command-line collection runner for CI, with JUnit, JSON and HTML reports. There is
  also a [GitHub Action](https://github.com/qoinly/dov-action) for it.
- Themes: Dover Dark and Light, Tokyo Night and Tokyo Night Day, Rose Pine and Rose Pine Dawn,
  Catppuccin Mocha, or your own.

## Editions

This repository is Dover Community, open source under the AGPL-3.0. Paid plans are described at
[usedover.app](https://usedover.app).

## Building from source

You need [Zig 0.17.1](https://ziglang.org/download/).

```sh
zig build run          # build and run the desktop app (on macOS, from zig-out/Dover.app)
zig build test         # run the tests
zig build runner -- --help   # the dov CLI
zig build dist -Dtarget=x86_64-linux-gnu   # a release package for one platform
```

- **Version and build:** every platform shows and packages one version and one build number.
  The version comes from `build.zig.zon` (`-Dversion` overrides it); `-Dbuild=<n>` sets the
  build number, which becomes Android's versionCode and Apple's CFBundleVersion. A dev version
  (`0.0.0-dev`) needs none; packaging a release (`zig build dist -Dversion=2.0.0`) refuses to run
  without one. A release's build number is its date and the day's count, YYYYMMDDNN (2026121501).
  `scripts/release.sh <version>` works the next one out, builds every artifact and writes
  `dist/v1/stable/version.json` to upload next to the update feed's manifest.
- **Android:** `zig build android-run` needs the Android SDK and NDK.
- **iOS:** `zig build ios-run` needs Xcode.
- **Dependencies:** Dover's UI toolkit is [zigui](https://github.com/qoinly/zigui), and its
  JavaScript engine is [talas](https://github.com/qoinly/talas). `zig build` fetches both, at the
  versions pinned in `build.zig.zon`. To build against a local checkout of either instead, pass
  `--fork`, for example `zig build --fork=../zigui`.

## Repository layout

| Path | What's there |
| --- | --- |
| `src/core` | App shell, widgets, theme |
| `src/modules` | Features: requests, responses, collections, environments, code generation, settings, sync |
| `src/net` | Protocol clients: HTTP, HTTP/2, gRPC, GraphQL, WebSocket, SSE, TLS |
| `src/store` | On-disk workspace format and storage |
| `src/scripting` | Request scripts on the talas JS engine |
| `src/mobile` | iOS and Android shell |
| `src/platform` | Per-OS paths, keychain and integration |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Contributors sign a [CLA](CLA.md) once.

## Security

Please report vulnerabilities privately; see [SECURITY.md](SECURITY.md).

## License

Dover Community is licensed under the [GNU Affero General Public License v3.0](LICENSE). The bundled
fonts, icons, palettes and adapted code keep their own licenses; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
