# Notices

Batman: Arkham Origins for Apple Silicon is free software, licensed under the
GNU General Public License version 3 (see `LICENSE`).

It is a modified version of the macOS static-recompilation port by **pedroh77**
(github.com/pedroh77/Fallout-ElderScrolls-macOS-Port, GPL-3.0). This version was
changed to target Batman: Arkham Origins only: other games' code was removed, and
it adds Unreal Engine 3 / Windows API support, a Metal shader cache, the launcher
and the installer.

The recompiler runtime in `engine/recomp` and the translator in `engine/tools/translate`
derive from MIT-licensed code, Copyright (c) 2026 thetheoryofR; its license text is in
`engine/recomp/LICENSE-MIT`.

At install time the build uses third-party tools that you install yourself through
Homebrew: Ghidra (Apache-2.0), the Unicorn engine (GPL-2.0, statically linked into
the app you build), innoextract (zlib) and OpenJDK (GPL-2.0 with Classpath Exception).

No game code or game data is included. Batman: Arkham Origins is © Warner Bros.
Entertainment Inc.; this project is not affiliated with or endorsed by Warner Bros.,
DC or GOG. You need your own copy of the game from GOG.
