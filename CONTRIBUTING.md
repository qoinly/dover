# Contributing to Dover

Thanks for helping out. Bug reports, fixes, docs and features are all welcome.

## Before you start

- **Bugs:** open an issue with your Dover version, your platform, steps to reproduce, and what you
  expected versus what happened. A minimal reproduction (a small collection or a single request)
  helps a lot.
- **Security problems:** don't open a public issue. Follow [SECURITY.md](SECURITY.md).
- **Bigger changes:** open an issue first and say what you have in mind. It saves you from writing
  something we can't take, for example a feature that belongs in another layer or a new dependency.

## Building and testing

You need [Zig 0.17.1](https://ziglang.org/download/). The [README](README.md#building-from-source)
lists the build commands.

Before you open a pull request:

```sh
zig build test
zig build -Dtarget=x86_64-linux-gnu
zig build -Dtarget=x86_64-windows-gnu
```

The tests must pass, and the Linux and Windows builds must compile even if you only changed code
for one platform. Shared code runs on all of them.

If you change the UI, run the app, check your change on the platforms it touches and add
screenshots to the pull request. Dover follows each platform's own conventions, so a control
should look and behave the way it does in other apps on that system.

If you are working on [zigui](https://github.com/qoinly/zigui) or
[talas](https://github.com/qoinly/talas) at the same time, build against your local checkout with
`--fork`, for example `zig build --fork=../zigui` or `zig build --fork=../talas`. The pins in
`build.zig.zon` only change once the other project has tagged a release.

## Code

- Run `zig fmt` on the files you touched.
- Match the code around you. Name things for what they do, and keep functions short enough to read
  in one go.
- Write a comment only when the code can't say it, for example why something is done a certain
  way.
- Add a test for a bug fix that shows the bug, and tests for new behaviour.
- Don't add dependencies without asking in an issue first.

## Commits

- One concern per commit. A fix and an unrelated cleanup go in separate commits.
- The subject starts with the area, then says what is true once the commit is in, in lowercase:

  ```
  send: the send shortcut puts an open completion popup away, as escape does
  build: a macos build also installs zig-out/Dover.app with the channel's icon
  ```

- If the reason for a change isn't obvious from the diff, explain it in the body.
- Keep messages in plain ASCII.

## Pull requests

- Open them against `main` and keep each one to a single topic.
- Rebase on `main` to pick up new changes, rather than merging `main` into your branch.
- Describe what changed and how you tested it.

## Contributor License Agreement

Dover Community is open source under the AGPL-3.0, and our paid editions are built from the same
code. So that we can ship your contribution in both, we ask every contributor to sign the
[Contributor License Agreement](CLA.md) once. You keep the copyright in your work.

The first time you open a pull request, a bot comments with a link. Sign in with GitHub, read the
agreement and accept it; the check on your pull request then turns green. We can only merge pull
requests from contributors who have signed.

## License

By contributing, you agree that your contributions are licensed under the
[GNU Affero General Public License v3.0](LICENSE), and under the terms of the CLA.
