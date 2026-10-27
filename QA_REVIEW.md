Review of `5eba0c2`, performed on macOS on 2026-10-27. All nine confirmed findings below were reproduced with failing unit tests before their fixes. The malformed DIRM and Intel bridge tests crashed before the fixes.

| Severity | Finding and reproduction | Fix and regression coverage |
|---|---|---|
| P1 | Intel Objective-C structure returns crash. Calling `NSValue.rectValue` through the bridge segfaulted under Rosetta; window and screen geometry use the same return convention. | Use `objc_msgSend_stret` for large structure results on x86_64. `Objective-C bridge returns NSRect using the platform ABI` passes on arm64 and x86_64. |
| P1 | Failed page rendering retries immediately and indefinitely, consuming CPU on unsupported or damaged pages. | Remember the failed width, cancel superseded requests, and distinguish failures from cancelled jobs. `failed page rendering does not immediately retry forever` covers completion; two cancellation tests ensure zoom changes still request replacement renders. |
| P1 | A version-zero DIRM validates only offsets, then reads past the input while skipping uncompressed sizes. A two-entry, 11-byte fixture caused an out-of-bounds panic. | Validate all seven bytes per component before reading. `version-zero DIRM checks the uncompressed component sizes`. |
| P2 | IFF truncation is silently accepted: a chunk declaring ten payload bytes returned a partial four-byte payload. | Reject partial chunks and propagate malformed child iteration to document opening. `IFF rejects a truncated chunk instead of decoding its partial payload`; `valid legacy INFO and corrupt trailing page chunks`. |
| P2 | Missing, short, or zero-sized INFO is accepted, leaving invalid page geometry for layout and rendering. | Validate page forms, INFO presence and minimum length, positive dimensions, and nonempty documents. `document rejects missing, incomplete, and zero-sized INFO`; valid five-byte legacy INFO remains supported. |
| P2 | Saved positions combine page index and fraction into one number. A fraction greater than one in a page gap is interpreted as the following page, moving the tested reading position from 118 to 172 points. | Store page and fraction separately, retain compatibility with old numeric preferences, and ignore non-finite values. `saved position round-trips in the gap between differently sized pages`. |
| P2 | Overlapping JB2 shapes count the same black source pixel multiple times. Two identical dots covering half an output pixel produced black instead of gray. | Union source coverage using scanline generations without a full-page bitmap. `mask reduction counts overlapping JB2 ink only once`. |
| P2 | Coverage saturates at 65,535 source pixels. Reducing a solid 512×512 black shape to one pixel produced intensity 191 instead of 0. | Use 32-bit coverage and 64-bit blending arithmetic. `mask reduction keeps solid ink below one pixel at extreme zoom out`. |
| P2 | Reduced palette images use only the last shape's color per output pixel. Equal red and blue source pixels produced pure blue instead of purple. | Accumulate actual source colors, preserving painting order at overlaps. `palette reduction averages the colors of all covered source pixels`. |

Verification:

- `zig build test --summary all` and `zig build test -Doptimize=ReleaseSafe --summary all`: decoder and native viewer suites. Four existing tests require the unavailable Meditations book via `FOLIO_BOOK` and are skipped.
- The compositor also matches an independent full-resolution reference for clipping, overlaps, painting order, grayscale and RGB output, across 126 reduction cases.
- Six native viewer tests pass as x86_64 executables under Rosetta, including the Intel ABI regression. Cross-compilation requires explicitly supplying the installed SDK framework and library paths; native builds discover these automatically.
- All 219 pages across six installed DjVuLibre sample documents decode and render at 900 pixels wide with zero failures: `djvu2spec`, `djvu3spec`, `djvulibre-book-en`, `djvulibre-book-ru`, `lizard2002`, and `lizard2007`.
- A separate `jo.fg.folio.qa` app instance was checked visually: rendered text, next/last page, typed page selection, Command menu shortcuts, fit width/page, Contents bookmarks, scrolling, zoom, and close/reopen position restoration. The user's running Folio instance was left untouched.
- Physical Intel hardware, multiple displays, and physical pinch gestures were not exercised.

Reproduce the Intel native suite on an Apple Silicon Mac with Rosetta:

```sh
sdk=$(xcrun --show-sdk-path)
zig test src/main.zig -target x86_64-macos \
  -F "$sdk/System/Library/Frameworks" -L "$sdk/usr/lib" \
  -lobjc -framework AppKit -framework QuartzCore -framework CoreGraphics \
  -framework CoreFoundation -framework ImageIO
```
