# Fixed-layout books for KOReader (`fixed-layout.koplugin`)

Makes fixed-layout ("pre-paginated") EPUBs display the way they were designed in KOReader. These include picture books, comics and InDesign exports.

**Status:** tested in KOReader v2026.07.1 (the Linux build, running headless), but not yet on a physical Kobo. Reports from real devices are welcome.

## Why these books break in KOReader

A fixed-layout EPUB places every word and picture with CSS `position: absolute` and `transform`. InDesign exports, for example, set text at 280px and then shrink it with `scale(0.05)`. KOReader's EPUB engines, crengine and MuPDF, reflow text and ignore both properties. The result is giant clipped words, stacked images, blank pages, and far too many pages (112 instead of 36 for the test book). Kobo's own reader supports fixed layout, which is why the same file looks fine there.

This problem has nothing to do with DRM. DRM-protected EPUBs can't be rendered and are refused: that means books with `META-INF/rights.xml`, or with encrypted content listed in `META-INF/encryption.xml`. Books whose `encryption.xml` only obfuscates fonts are not DRM-protected and are rendered, with fallback fonts.

## What the plugin does

When you open a fixed-layout EPUB, the plugin offers to render its pages. It lays out each page with a small fixed-layout renderer that supports absolute positioning, 2D transforms, embedded fonts, images, backgrounds and SVG-wrapped images. It then saves the pages as a CBZ (page-image) copy and opens that copy instead.

- **Original files are not changed.** Neither the EPUB nor KOReader's own code is modified.
- The copy is stored in `koreader/cache/fixed-layout/`, not in your library. You can delete it at any time from the menu, and it is rendered again when needed.
- The next time you open the EPUB, you can go straight to the existing copy.
- Pages are rendered at your screen's resolution. On black-and-white devices they are saved in greyscale, which makes the files smaller.

## Install

1. Download this repository: use **Code → Download ZIP** on GitHub, or run `git clone https://github.com/j0ntsang/koreader-fixed-layout-plugin.git`.
2. Copy the `fixed-layout.koplugin` folder from it into KOReader's `plugins/` folder. On a Kobo, that's `.adds/koreader/plugins/` on the USB drive. Copy only that folder: KOReader loads plugins only from folders ending in `.koplugin`, so the repository folder itself won't work.
3. Restart KOReader.

This version was tested with KOReader v2026.07.1. It needs the `ffi/archiver` module, which ships with current KOReader releases.

## Use

- **Open the EPUB.** You'll see "Render and open", "Not now" or "Don't ask for this book".
- **Menu:** go to Tools (wrench) → More tools → Fixed-layout books. From there you can:
  - render the current book
  - choose what happens when you open a fixed-layout EPUB: ask, open the rendered copy automatically, or do nothing
  - delete the rendered copies
- **File browser:** long-press an EPUB, then choose "Render fixed-layout pages".

## Safety

**What KOReader already provides.** These were checked in KOReader's source:
- A plugin that fails to load is skipped.
- Errors in plugin event handlers are caught and logged.
- On Kobo, if KOReader crashes, its launcher (`koreader.sh`) shows a crash screen and restarts it. After five crashes in a row it exits back to Kobo's own software.
- KOReader is a separate app. It doesn't modify Kobo's firmware or its own reader.

**What this plugin adds:**
- **Plugin errors don't crash KOReader.** Every button, menu item and background task runs inside an error trap, so an error in the plugin's code shows a message instead. Running out of memory is not an error the plugin can catch, which is why memory is bounded (below).
- **Writes only to its own folder.** It writes and deletes only inside `koreader/cache/fixed-layout/`. Before deleting anything, it checks the path is inside that folder. This matters because KOReader runs as root on Kobo.
- **Hostile archives can't escape.** EPUB contents are extracted with sanitised, flat file names, so `../` paths, absolute paths and symlinks in a malicious EPUB can't write anywhere else.
- **Memory is bounded.** There are limits on:
  - file count and uncompressed size (no decompression bombs)
  - image dimensions, checked from the file header before decoding
  - decoded image memory per page
  - output size, font size and nesting depth

  Peak memory, measured on a desktop with memory capped at 256 MB (the smallest Kobo): 42 MB for a 36-page picture book, and at most 76 MB for deliberately hostile files.
- **No crash loop.** A render is marked "in progress" on disk before it starts. If KOReader is killed, for example by running out of memory, that book is never re-rendered automatically. KOReader says so instead, and the leftover files are deleted at the next start.
- **Free space is checked first.** A full disk ends the render cleanly. Pages are written to a `.part` file, which only replaces the copy once it is complete.
- **Safe to close the book mid-render.** If you close the book while it is rendering, the render finishes in the background and the copy is not opened.
- **DRM is refused.** DRM-protected books are rejected. Font obfuscation, which is not DRM, is tolerated.

**If anything goes wrong**, you have two options:
- In KOReader, go to Tools → More tools → Plugin management and untick "Fixed-layout books".
- Or connect the Kobo by USB and delete `.adds/koreader/plugins/fixed-layout.koplugin`. To also free the space, delete `.adds/koreader/cache/fixed-layout`.

## Limitations

- Pages are images, so you can't select, search or look up text in a dictionary.
- The table of contents is not carried over to the CBZ.
- Rotation is only supported in multiples of 90°.
- SVG image files, text in SVG, CSS borders, filters and blend modes are not drawn.
- Rendering can't be interrupted part-way through a single page, only between pages.
- Text is shaped glyph by glyph with basic kerning. This is fine for Latin scripts, but complex scripts such as Arabic or Indic need proper shaping, which this plugin doesn't do.
