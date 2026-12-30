# 🧻 Roll

A tiny roll of paper attached to the side of your Mac's display. Pull it down for a scratchpad,
type whatever you need, then tear off the section to save or copy it.

![Writing on the paper, tearing it off, and the crumpled sheet](docs/roll.png)

Free and open source. The paper is simulated cloth, lit live in Metal, and the noises are
synthesized when the app starts.

## Get it

Download **Roll.zip** from the [latest release](https://github.com/fffabs/roll/releases/latest),
unzip it and move Roll to Applications. It needs macOS 15 or later on Apple silicon.

The app is signed and notarized by Apple.

## Use it

- **Pull** the roll down for paper. Click it for one more sheet, or scroll over it.
- **Write.** The paper feeds itself as you go, and your handwriting shrinks when it runs short.
- **Tear** by pulling the paper sideways, or press ⌘↩. Grab blank paper or the bottom edge; dragging over writing selects it.
- **Copy, Save or Toss** the loose sheet (⌘C, ⌘S, ⌫), or leave it lying on the desktop.
- **Esc** or a push upwards rolls it back up. ⌃⌥R opens and closes it from anywhere.
- Drag the metal post to move the roll up or down the display.
- **Delete** a loose sheet for good by dragging it onto the Trash in the Dock. The text goes there as
  a file, so you can still put it back until you empty the Trash.
- **Pull From the Notch** in the menu swaps the roll and its holder for paper hidden in the notch.
  Point at the notch and a tab slides out; pull it, and the notch widens to let the sheet through.
  This paper never runs out. On a display without a notch, Roll draws a small one.

![Paper coming out of the notch](docs/notch.png)

Everything else you tear off is kept under *Torn Sheets* in the menu bar (last 30), in
`~/Library/Application Support/Roll/torn-sheets.json`. Nothing leaves your Mac.

## Build

You need Xcode with its Metal toolchain.

    scripts/build.sh            # build/Roll.app
    scripts/release.sh          # signed and notarized zip, with your own Developer ID
    scripts/test.sh             # unit tests
    scripts/soak.sh             # random sessions without a window
    build/Roll.app/Contents/MacOS/Roll --selftest /tmp/roll   # drives a real window for ~20 s; add --notch

## Layout

- `Sources/RollKit`: paper dimensions, springs, cloth and tearing. No AppKit.
- `Sources/Roll/Stage.swift`, `Loose.swift`: everything on screen and how it moves.
- `Sources/Roll/Shaders.metal`, `Renderer.swift`: tissue, cardboard, nickel, shadows.
- `Sources/Roll/Ink.swift`: a real text view whose contents are printed onto the paper.
- `Sources/Roll/StageWindow.swift`, `App.swift`: window, input, menu.

## Who made this

I'm Fabio, based in the United Kingdom and passionate about software development, design, business
and public speaking. More at [netherholt.com](https://netherholt.com).

## License

[MIT](LICENSE)
