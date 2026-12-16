# deckcheck for Nextpad++ (macOS)

macOS port of the [deckcheck](https://github.com/chintan-dshel/deckcheck)
Notepad++ plugin (`editors/notepadpp`, Apache-2.0). Checks LS-DYNA keyword
decks (`.k`, `.key`, `.dyn`, `.inc`) for structural mistakes, inside
Nextpad++: dangling references, duplicate ids, bad values, include problems.
It checks the whole model a file belongs to, across its includes.

## Use

- **Plugins > deckcheck > Check model** (⌃⇧K) checks the model the current
  file belongs to. Saving a deck checks it again.
- Findings appear as red (error) and amber (warning) squiggles on the field;
  hover for the message. The **findings panel** lists them all; double-click
  a row to jump to the field, opening the include if needed.
- **Main decks...** names the main decks for a folder when they live elsewhere
  or the scan picks the wrong one. **Disable** stops all checking and clears
  the squiggles until you turn it back on.
- Checks read the files on disk; unsaved changes are noted in the panel.

## The engine

Unlike the Windows plugin, which bundles a frozen engine, this port runs the
deckcheck engine you install:

```
pip3 install deckcheck
```

It needs Python 3.11 or newer (macOS's bundled Python is older — use
python.org, Homebrew `brew install python`, or `pipx install deckcheck`).
The plugin finds `deckcheck` on PATH and in the usual install locations
(`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`, `/opt/local/bin`).
To point at a specific build, set `"engine"` in
`~/Library/Application Support/Nextpad++/plugins/Config/deckcheck/settings.json`:

```json
{ "engine": "/path/to/deckcheck" }
```

When the engine is missing, the panel says so and Nextpad++ works as before.

## Build

```
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --target deckcheck
```

Requires the Nextpad++ macOS source tree at `../../notepad-plus-plus-macos`
(headers only). Install: copy `build/deckcheck.dylib` to
`~/Library/Application Support/Nextpad++/plugins/deckcheck/`.

Logic tests: `cmake --build build --target core_test && ./build/core_test`.

Debug trace: set the environment variable `DECKCHECK_NPP_TRACE` to a file
path (e.g. `launchctl setenv DECKCHECK_NPP_TRACE /tmp/dc.log` before launch)
to log checks, paints, jumps and calltips.

## Port notes

- The source mirrors the upstream C# shim file by file (Plugin/Panel/
  EngineRun/Findings/PanelText/ColumnMap/Settings) so upstream changes are
  easy to track. Engine protocol, wording, colors and behavior are 1:1.
- Windows' Alt+Shift+K becomes ⌃⇧K (the host registers only chords with
  Ctrl or Cmd).
- `NPPM_GETBUFFERENCODING` is used for the disk-column → buffer-byte map;
  on hosts that don't dispatch it yet it reads 0 (ANSI), which is byte-exact
  for ASCII decks. BOM'd/UTF-16 column mapping lights up when the host
  implements the message.
