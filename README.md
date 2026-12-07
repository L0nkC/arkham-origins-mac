# Batman: Arkham Origins for Apple Silicon

Play the PC version of **Batman: Arkham Origins** natively on an Apple Silicon Mac: no Wine,
CrossOver, Rosetta or virtual machine. The game's x86 code is translated to native ARM64 code
on your Mac, and its Direct3D 11 graphics run on Metal, including tessellation and NVIDIA's
HBAO+ ambient occlusion and soft shadows (the game's "DX11 Enhanced" options). The original
Direct3D 9 renderer from version 1 is still there as an option.

No game files are included. You need your own copy of the game from **GOG** or **Steam**.

> [!WARNING]
> **This port is experimental.** It is a hobby project and not every part of the game has been
> tested. Expect occasional graphics glitches or crashes, and please
> [report problems](https://github.com/L0nkC/arkham-origins-mac/issues) with the log file (see
> [Troubleshooting](#troubleshooting)).
>
> **Performance varies a lot between Mac models.** The game leans heavily on single-core CPU
> speed, so chip generation matters more than GPU core count: a newer base chip can run it
> faster than an older Pro or Max. Tune the settings for your Mac (see [Playing](#playing)).

### Reference: Apple M5

[![Arkham Origins on an M5 MacBook Air: 2560 × 1440 upscaled to 4K with MetalFX, max settings, about 60 FPS](docs/m5-reference.jpg)](https://github.com/L0nkC/arkham-origins-mac/releases/download/v2.0.2/Arkham-Origins-M5-1440p-MetalFX-4K.mp4)

M5 MacBook Air, game at 2560 × 1440 with max settings, upscaled to 4K with MetalFX: about
60 FPS. The overlay is Apple's Metal Performance HUD. Click the picture for the 90-second video
(4K, 150 MB). Slower chips will need lower settings.

## What you need

- A Mac with Apple Silicon (M1 or newer), macOS 14 Sonoma or newer, 8 GB of memory or more
  (16 GB recommended)
- About 40 GB of free disk space if you start from the GOG installer, 20 GB if you already have
  the game installed
- Your own copy of Batman: Arkham Origins, one of:
  - the GOG offline installer: `setup_batman_arkham_origins_1.0_(37592).exe` and its `.bin` files,
  - an installed GOG game folder (from a Windows PC, for example), or
  - the Windows game folder of the **Steam** version (see [Steam version](#steam-version))
- Apple's Command Line Tools and [Homebrew](https://brew.sh). The installer checks for both and
  installs the rest of the build tools for you (Ghidra, OpenJDK, the Unicorn engine, innoextract).

## Install

1. Download `Arkham-Origins-Installer.zip` from the [latest release](https://github.com/L0nkC/arkham-origins-mac/releases/latest), unzip it and open **Arkham Origins Installer**. The first time, macOS may say it can't check the app:
   right-click it, choose **Open**, then **Open** again. If that's not offered, go to
   **System Settings → Privacy & Security** and click **Open Anyway**.
2. If the window asks for tools, click **Install** / **Install Tools** and wait until it says
   "Build tools are ready".
3. Drag the GOG installer `.exe` (keep its `.bin` files in the same folder) or your game folder
   (GOG or Steam) onto the window. If the Steam version is already on this Mac, click
   **Use Steam Copy** instead.
4. Wait. Analysing and translating the game takes roughly 50 to 100 minutes. Your Mac stays awake
   while it works.
5. Click **Play**. You'll find the game in `~/Applications/Batman Arkham Origins` (you can change
   this folder in the installer before you start).

If you drop an installed game folder, the game uses it where it is. Don't move or delete that
folder afterwards.

## Steam version

The Steam edition is supported from version 2.1. Steam itself only offers the game for Windows,
so you need its Windows files on your Mac. Either:

- copy the `Batman Arkham Origins` folder from `steamapps/common` on a Windows PC, or
- download it with Valve's [SteamCMD](https://developer.valvesoftware.com/wiki/SteamCMD)
  (`brew install --cask steamcmd`), logged in to your own Steam account:

  ```
  steamcmd +@sSteamCmdForcePlatformType windows +login <your Steam username> +app_update 209000 validate +quit
  ```

  This puts the game in `~/Library/Application Support/Steam/steamapps/common/Batman Arkham Origins`,
  where the installer finds it and offers **Use Steam Copy**.

The installer never changes the Steam folder. It works on a copy in the install folder (an instant
APFS clone when both are on the same disk, otherwise a full copy of about 15 GB) and converts that
copy's `BatmanOrigins.exe`. The port provides the Steam functions the game needs (saves,
achievements, DLC check) itself, so Steam doesn't have to run while you play. Saves stay on your
Mac (Steam Cloud isn't used; achievements are kept locally), and the Cold, Cold Heart DLC works when its files are in the folder.

## Playing

- **Options window**: it appears when the game starts. You can set the window mode, game resolution,
  graphics quality, renderer, upscaling, anti-aliasing, frame limit, VSync, the Metal performance overlay
  and the language.
  Choose "Don't show this window again" to skip it; hold ⌥ Option while opening the game to bring it back.
- **Renderer**: DirectX 11 (the default) has the full graphics: tessellated cape and snow, HBAO+
  ambient occlusion and soft shadows. DirectX 9 is the renderer from version 1, if you run into
  a problem with DirectX 11.
- **Graphics settings**: with DirectX 11, keep "Graphics quality" in the options window on "Use in-game
  settings" and set everything in the game's own menu. Depth of Field
  "DX11 Enhanced" isn't supported yet and runs as Normal. With DirectX 9, the game's menu stops at
  Medium; pick Low to Very High in the options window to go beyond it.
- **Performance**: for 60 FPS on a recent Mac, choose a game resolution below your display's
  (for example 2560 × 1440 on a 4K screen) with MetalFX upscaling. Shadows on "DX11 Enhanced"
  are the most demanding setting; "High" is much lighter.
- **Controllers**: DualSense, DualShock 4, Xbox and other Made-for-iPhone/Mac controllers work.
  On a DualSense, clicking the touchpad opens the map. On-screen prompts show Xbox buttons, because
  the PC game only has those. On a Nintendo Switch Pro Controller the buttons work by position, as on
  an Xbox pad (the button in the Xbox Y spot, labelled X on the Switch pad, does what the game shows as Y).
- **Language**: pick it in the options window. Menus and subtitles are available in English, German,
  French, Italian, Spanish (Spain and Latin America), Polish, Brazilian Portuguese, Russian and Korean.
  German, French, Italian, both Spanish versions and Brazilian Portuguese also have dubbed voices.
- **First play session**: shaders are compiled the first time each effect appears, so you may notice
  brief pop-in or stutter. They're cached afterwards (in `~/Library/Caches/ArkhamOrigins`), and
  later starts prepare them in the background.
- **Saves and settings**: stored in `~/Library/Application Support/ArkhamOrigins`.
- **Logs**: in `~/Library/Logs/ArkhamOrigins`.

Online features and the multiplayer mode aren't supported.

## Troubleshooting

- **"not a version this port supports"**: supported are the GOG release (build 37592) and the
  current Steam version. Check that the game folder is complete (SteamCMD: run it again with
  `validate`).
- **The build failed**: click **Show Details** in the installer. The full logs are in
  `~/Library/Caches/ArkhamOriginsInstaller`.
- **Building again**: drop the same files again; finished parts are reused where possible.

## Building from source

The installer is a small window around `engine/tools/install_game.py`, which you can also run
yourself:

```sh
python3 engine/tools/install_game.py "/path/to/setup_batman_arkham_origins_1.0_(37592).exe"
```

To rebuild the installer app: `installer/build_installer.sh <output folder>`.

How it works:

1. **Extract**: innoextract unpacks the GOG installer.
2. **Prepare**: the game's DLLs are placed at fixed addresses.
3. **Analyse**: Ghidra analyses the game and the DLLs and exports their P-code.
4. **Translate**: the P-code is turned into C (`engine/tools/translate`).
5. **Compile**: the C is compiled with clang, together with the runtime (`engine/recomp`: Windows API,
   Direct3D 11 and 9 → Metal, a DXBC → Metal shader translator, audio, input) and the macOS app
   (`engine/macos`).

## License

GPL-3.0. See `LICENSE` and `NOTICE.md` for credits and third-party licenses.
