# Fixed-layout books for KOReader (`fixed-layout.koplugin`)

Makes fixed-layout ("pre-paginated") EPUBs display the way they were designed in KOReader. These include picture books, comics and InDesign exports.

**Status:** tested in KOReader v2026.07.1 (the Linux build, running headless), but not yet on a physical Kobo. Reports from real devices are welcome.

## Why these books break in KOReader

A fixed-layout EPUB places every word and picture with CSS `position: absolute` and `transform`. InDesign exports, for example, set text at 280px and then shrink it with `scale(0.05)`. KOReader's EPUB engines, crengine and MuPDF, reflow text and ignore both properties. The result is giant clipped words, stacked images, blank pages, and far too many pages (112 instead of 36 for the test book). Kobo's own reader supports fixed layout, which is why the same file looks fine there.

EPUBs with encrypted content can't be rendered and open reflowed: that means books with `META-INF/rights.xml`, or with encrypted content listed in `META-INF/encryption.xml`. Books whose `encryption.xml` only obfuscates fonts are rendered, with fallback fonts.

## What the plugin does

When you open a fixed-layout EPUB, the plugin shows it as designed, without asking: installing the plugin is the choice. KOReader opens the book in a page view instead of its reflowable view, and the plugin draws each page when you turn to it, with a small fixed-layout renderer that supports absolute positioning, 2D transforms, embedded fonts, images, backgrounds and SVG-wrapped images.

- **Nothing is converted ahead of time, and nothing is saved.** The book opens straight away, at the page you were on. KOReader draws the next page in advance, so turning pages stays quick.
- **Only temporary files.** The files a page needs (its text, images and fonts) are unpacked to `koreader/cache/fixed-layout/` as they are needed, and deleted when you close the book.
- **Original files are not changed.** Neither the EPUB nor KOReader's own code is modified.
- Pages are drawn at your screen's resolution, so you can zoom in and text stays sharp. They are drawn in colour on colour screens and in greyscale otherwise.
- Your reading position is kept with the book, like for any other book.

## Install

1. Download this repository: use **Code → Download ZIP** on GitHub, or run `git clone https://github.com/j0ntsang/koreader-fixed-layout-plugin.git`.
2. Copy the `fixed-layout.koplugin` folder from it into KOReader's `plugins/` folder. On a Kobo, that's `.adds/koreader/plugins/` on the USB drive. Copy only that folder: KOReader loads plugins only from folders ending in `.koplugin`, so the repository folder itself won't work.
3. Restart KOReader.

This version was tested with KOReader v2026.07.1. It needs the `ffi/archiver` module, which ships with current KOReader releases.

## Use

- **Open the EPUB.** Fixed-layout books open as designed; other EPUBs open as usual. The book KOReader reopens at startup is opened before plugins load, so it briefly appears reflowed and then switches.
- **Menu:** go to Tools (wrench) → More tools → Fixed-layout books. From there you can:
  - show the current book reflowed instead (remembered for that book), or as designed again
  - turn off "Show fixed-layout EPUBs as designed" for all books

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
- **No crash loop.** While a book is shown as designed, it is marked on disk. If KOReader is killed, for example by running out of memory, that book opens reflowed from then on, with a short notice saying why, and the leftover files are deleted at the next start.
- **Free space is checked first.** If the disk fills up anyway, the affected picture or font is left out of the page instead of stopping the book.
- **Encrypted books are refused.** Books with encrypted content are opened reflowed instead. Font obfuscation is tolerated.

**If anything goes wrong**, you have two options:
- In KOReader, go to Tools → More tools → Plugin management and untick "Fixed-layout books".
- Or connect the Kobo by USB and delete `.adds/koreader/plugins/fixed-layout.koplugin`. If KOReader was closed while showing a book, you can also delete `.adds/koreader/cache/fixed-layout`.

## Limitations

- Pages are images, so you can't select, search or look up text in a dictionary.
- There is no table of contents in the page view.
- The bottom settings bar (contrast, page crop, reflow) isn't available in the page view: those options need KOReader's PDF engine.
- Rotation is only supported in multiples of 90°.
- SVG image files, text in SVG, CSS borders, filters and blend modes are not drawn.
- Text is shaped glyph by glyph with basic kerning. This is fine for Latin scripts, but complex scripts such as Arabic or Indic need proper shaping, which this plugin doesn't do.
