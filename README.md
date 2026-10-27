# folio

A DjVu reader for macOS in Zig 0.17: one window, continuous vertical scroll, and no dependencies beyond
the system frameworks (AppKit, QuartzCore, CoreGraphics, ImageIO). The decoder in `src/djvu.zig` is a
port of DjVuLibre 3.5.30 (the ZP coder, BZZ, JB2, IW44, the DIRM/NAVM directory, and the FGbz palette).
JPEG layers (BGjp/FGjp) go to ImageIO. Built in the same style as glance, mote and kiln: raw
`objc_msgSend` calls into AppKit and a single `.app` step.

```
zig build -Doptimize=ReleaseFast        # zig-out/bin/folio
zig build app -Doptimize=ReleaseFast    # zig-out/Folio.app, registers .djvu/.djv (image/vnd.djvu)
zig build test                          # decoder + native viewer tests; FOLIO_BOOK adds book checks
```

## Reading

`folio book.djvu`, or open the file from Finder with Folio.app. The window title shows `page / pages`,
and the reading position is saved per file in the user defaults and restored on the next open.

| Key | Action |
|---|---|
| Space / Shift-Space, PgDn / PgUp | one screen down or up |
| ↓ ↑, j k | scroll |
| ← → | previous or next page (pan instead when the page is wider than the window) |
| n p, ⌘] ⌘[ | next or previous page |
| Home End, g G | first or last page |
| digits, then Return | go to that page |
| w or 0, ⌘0 | fit width |
| f, ⌘9 | fit page |
| + −, pinch, ⌘-scroll | zoom |
| drag | pan |
| Esc, ⌘W | close |

The Contents menu lists the document's outline (NAVM) when it has one.

## How it renders

Each page within two pages of the viewport gets a `CALayer`. A GCD worker decodes the page and
composites it at exactly the layer's device-pixel width, then hands a `CGImage` to the main thread.
While a zoom is in progress, the existing images are stretched, and after 200 ms of quiet the pages are
re-rendered at the new size. The mask is area-averaged straight from the JB2 shapes into the target
grid, so no full-resolution bitmap is ever built, and text keeps its weight at any reduction. The
background and foreground layers are resampled bilinearly. All-gray pages become 8-bit gray images;
the rest are RGBX. Shared shape dictionaries (Djbz in an INCL'd component) are decoded once per
document.

## Checked against ddjvu

On *Марк Аврелий, Размышления* (Литературные памятники, 260 pages, 4000×5100 at 600 dpi, bundled DJVM
with a shared Djbz):

- JB2 masks are bit-identical to `ddjvu -mode=mask` on all 257 pages that have one, both for pages
  with their own shapes and for pages using the shared dictionary.
- IW44 colour backgrounds are byte-identical to `ddjvu -mode=background`. Page 1 (four BG44 chunks,
  1334×1700) matches at `-subsample=3` over the 1333 columns ddjvu emits, and page 260 (6337×2544,
  full resolution) matches exactly.
- The composite is not ddjvu-identical. Folio resamples straight to the target width (area-averaged
  mask, bilinear layers), so on a text page compared at ddjvu's `-subsample=3` the mean absolute
  error is about 5 levels, all of it on glyph edges.
- DIRM: 261 components and 260 pages. NAVM: 56 bookmarks.
- `folio book.djvu --bench 1800` (ReleaseFast, M-series) decodes and renders all 260 pages at
  1800 px wide in 2.8 s, 10.9 ms per page. The slowest page is the 6337×2544 colour dust jacket at
  215 ms.

`folio --help` lists the headless modes (`--png`, `--ppm`, `--mask`, `--bg`, `--text`, `--info`,
`--bench`) used for these checks.

## Not supported

Indirect (multi-file) documents, Smmr (G4) masks, and the INFO rotation flag.

## Licence

GPL-2.0-or-later, as a derivative of DjVuLibre (© 1999–2002 LizardTech, AT&T; Léon Bottou, Yann Le Cun).

Review findings and regression evidence: [QA_REVIEW.md](QA_REVIEW.md).
