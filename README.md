# labelle-pixelkit

Snap high-res or AI-generated mockups onto a **true pixel grid** at your
game's density, and onto your game's **palette**.

AI generators produce a *painting of* pixel art: the implied grid drifts
off-integer, edges are smeared by anti-aliasing, and there are thousands of
near-duplicate colors. Naive nearest-neighbor downscaling samples the smears
and produces mush. pixelkit does three deliberate steps instead:

1. **Grid snap** — searches the cell-lattice phase that best aligns with the
   source's implied grid (minimum intra-cell impurity).
2. **Dominant-bin sampling** — each cell's color is the average of its
   *dominant* quantized color bin, so anti-aliasing halos lose the vote
   instead of tinting the result.
3. **Palette remap** — nearest-color (redmean) snap onto your game's actual
   palette, so imported panels sit beside hand-authored sprites.

## Usage

```bash
# Extract your game's palette once (any PNG's opaque pixels serve — an
# atlas works as-is):
pixelkit palette assets/characters.png assets/rooms.png -o game_pal.png --max 64

# Snap a mockup to 120x90 logical pixels on that palette; --scale 8 writes
# it enlarged for eyeballing (ship the --scale 1 version):
pixelkit pixelize mockup.png --size 120x90 --palette game_pal.png -o panel.png
pixelkit pixelize mockup.png --size 120x90 --palette game_pal.png -o preview.png --scale 8
```

Choosing `--size`: measure the mockup against art you already have. If your
sprites make a door ~16 px tall and the mockup's door is ~128 px, the mockup
is 8× your density — divide its dimensions by 8.

`--no-offset-search` skips the phase search (useful when the input is a
clean integer upscale that is already aligned).

## Building

```bash
zig build          # zig-out/bin/pixelkit
zig build test     # pure-core tests (no I/O)
```

Zig 0.17.1. PNG codec via vendored stb headers; everything algorithmic lives
in `src/core.zig` as a dependency-free module (`pixelkit`) usable without
the CLI.

## Non-goals (for now)

- Automatic density detection — you know your game's density; stating it
  beats guessing it.
- General image → pixel-art stylization. This tool *recovers* pixel art
  that an image is already pretending to be; it does not invent style.
- Text reconstruction — grid-snapped mockup text is never quite readable;
  re-set text with your game font (labelle-gui ui_kit renders it anyway).
