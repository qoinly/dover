# App icons

The icons the operating system shows for Dover: the dock, the taskbar, the launcher, the
home screen, the app switcher. One folder per channel, one folder per platform inside it.

The logo drawn inside the app (`assets/logo/mark-on-*@*x.png` and `lockup-on-*@*x.png`) is not
an app icon and stays in `assets/logo`.

## Layout

```
assets/icon/
  release/
    macos/
    windows/
    linux/
    ios/
    android/
  dev/
    macos/
    windows/
    linux/
    ios/
    android/
```

Every channel holds the same platforms with the same file names. Nothing is shared between
channels: `dev/` is a full set of its own, not a badge laid over `release/`.

## Channels

A channel is which Dover a build is. The build already tells them apart by app id, so the two
can be installed side by side:

| Channel | App id | When |
|---|---|---|
| `release` | `app.usedover.dover` | a clean version (`1.0.1`), or `-Drelease` |
| `dev` | `app.usedover.dover.dev` | a version with a suffix (`1.0.1-dev`, `1.0.1-rc1`), which is every local build, or `-Drelease=false` |

The `dev` icon carries a visible mark (a badge or a changed colour) so the two are told apart
in a dock at a glance. A third channel would be a third folder with the same contents and an
app id of its own in `build.zig`.

## What each platform folder holds

File names below are the working names. They are settled after the first export is in the
repo and reviewed; the folders are fixed now.

### `macos/`

| File | What |
|---|---|
| `dover.icns` | one icon file with every size |

Sizes inside the `.icns`: 16, 32, 128, 256 and 512 points, each at 1x and 2x, so the pixel
sizes are 16, 32, 64, 128, 256, 512 and 1024. The artwork follows the macOS shape: a rounded
square inside a transparent margin, not a full-bleed square.

### `windows/`

| File | What |
|---|---|
| `dover.ico` | one icon file with every size |

Sizes inside the `.ico`: 16, 24, 32, 48, 64 and 256 pixels, each a 32-bit PNG entry. The small
sizes are drawn for their size where the tool can, not only scaled down.

### `linux/`

| File | What |
|---|---|
| `dover-16.png`, `-24`, `-32`, `-48`, `-64`, `-128`, `-256`, `-512` | every size of the hicolor icon theme; the tarball's `install.sh` puts each one in place |

PNG, 32-bit with alpha, square.

### `ios/`

| File | What |
|---|---|
| `AppIcon-1024.png` | the master, 1024 pixels |
| the per-size files the export tool makes from it | iPhone 120 and 180, iPad 152 and 167, plus the settings and spotlight sizes |

PNG, square, **no alpha** and no rounded corners: iOS masks the shape itself and rejects a
transparent icon.

### `android/`

```
android/res/
  mipmap-mdpi/ic_launcher.png        48
  mipmap-hdpi/ic_launcher.png        72
  mipmap-xhdpi/ic_launcher.png       96
  mipmap-xxhdpi/ic_launcher.png     144
  mipmap-xxxhdpi/ic_launcher.png    192
  mipmap-anydpi-v26/ic_launcher.xml  the adaptive icon: background + foreground
  mipmap-*/ic_launcher_foreground.png   108 dp per density: 108, 162, 216, 324, 432
  mipmap-*/ic_launcher_background.png   the same sizes, or a colour in values/
```

The folder is laid out as an Android `res/` tree, so the build can take it as a second
resource folder beside `android/res` without rearranging it.
In an adaptive icon the launcher crops the 108 dp layers to its own shape: keep the artwork
inside the centre 66 dp. A monochrome layer for themed icons is optional. The 512 pixel image
the Play listing asks for is a store asset, not part of the app, and does not live here.

## How a build takes them

The channel is the app id's: `build.zig` (`icon_channel`) and `scripts/dist.sh` pick `dev/`
for an id ending in `.dev` and `release/` otherwise.

| Platform | File | Where it is read |
|---|---|---|
| macOS | `macos/dover.icns` | `scripts/dist.sh` copies it into the app; `build/macos/Info.plist` names it (`CFBundleIconFile`). A local macOS build also installs `zig-out/Dover.app` with it (`build.zig`, `install_macos_bundle`), so the dev icon shows while developing |
| Windows | `windows/dover.ico` | `build.zig` writes the resource file (icon resource 1) beside a copy of it |
| Linux | `linux/dover-<size>.png` | `scripts/dist.sh` puts each size under the tarball's `share/icons/hicolor/<size>x<size>/apps/` as `<app id>.png`; the AppImage takes `dover-256.png` |
| iOS | `ios/AppIcon-120`, `-180`, `-152`, `-167` | `build.zig` (`ios_icons`) puts them at the bundle's root under the names `ios/Info.plist` lists (`CFBundleIcons`). The other sizes and the 1024 master are kept for a store build, which takes its icon from an asset catalog |
| Android | `android/res/` | `build.zig` (`app_res`) hands the folder to the build as a resource folder; `android/AndroidManifest.xml` names `@mipmap/ic_launcher` |

## Rules for whoever writes here

- Write only inside `assets/icon/<channel>/<platform>/`. Do not write to `build/` or
  `assets/logo/`.
- Keep the two channels complete and parallel: a file added to one is added to the other.
- Commit the exported files, not the source artwork or the tool's project files.
- No other names, no version numbers and no dates in file names: a new export replaces the
  old files in place.
