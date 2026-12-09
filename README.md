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
- **Text works like in a PDF.** Long-press to select text, highlight it, add notes, look words up in the dictionary or Wikipedia, and search the whole book. Read-along picture books draw their words into the pictures and lay invisible text over them: that invisible text is what you select, and it is never drawn, so words aren't doubled.
- **Table of contents**, from the book's own (EPUB 3 navigation or EPUB 2 NCX).
- **Two-page spreads** when the device is held sideways: pages are paired as the book says (left and right pages, right-to-left books included), the cover is shown alone, and page turns go spread by spread. Highlights stay on their page when you turn the device back. To show spreads always or never for a book: Tools → More tools → Fixed-layout books → Two-page spreads.
- **Books that put two pages in one:** some books (InDesign exports "as spreads", for example) store both pages of a spread as a single wide page, so every reading app shows them side by side, tiny in portrait. The plugin finds such pages when the book opens (landscape pages made of a left and a right half) and shows each half as a page of its own, filling the screen; held sideways, the halves are shown side by side again. Your reading position, highlights and bookmarks follow when this changes. To show a book's wide pages as they are instead, untick Tools → More tools → Fixed-layout books → Split pages that hold two pages (available only in books that have such pages).
- **Languages and scripts:** Arabic, Hebrew and other right-to-left text, Indic scripts (Devanagari, Bengali...), Chinese, Japanese and Korean, including vertical Japanese text. Letters are joined and shaped by KOReader's text engine (HarfBuzz), words in mixed-direction lines are put in the right order, and characters a book's font lacks are drawn with KOReader's fallback fonts. Text selection follows the reading direction. The book's language is passed on to KOReader, for dictionary lookups.
- **Bottom settings bar** with the options that make sense for designed pages: rotation, fit (full page, width, height), zoom, page or continuous view, contrast and colour saturation, dithering. A book opens fitted to the whole page, one page at a time, the first time; after that your choices are kept for that book.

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

- Reflow, font size, page crop and OCR aren't in the settings bar: they need KOReader's PDF engine. For a reflowed view, use the menu (Tools → More tools → Fixed-layout books).
- Links inside the book can't be tapped.
- Pages made of two halves are recognised from the inline styles InDesign writes (`position: absolute`, `width`, `left` and `translate()` on the body's top-level boxes). Halves placed by class rules in a stylesheet aren't recognised, and a single picture across both pages isn't split.
- When a book's fonts can't be used (obfuscated fonts are replaced with KOReader's own), selection boxes can be slightly wider or narrower than the words in the picture.
- Rotation is only supported in multiples of 90°.
- SVG image files, text in SVG, CSS borders, filters and blend modes are not drawn.
- Right-to-left text is ordered word by word: a single word mixing directions (such as "ב-Kobo") is ordered within itself by the text engine, but full Unicode bidi rules for numbers next to punctuation are simplified.
- In vertical text, Latin words are turned sideways; pictures inside vertical lines and `text-combine-upright` (horizontal digits in a vertical line) are not supported.
- Thai, Lao and Khmer lines are only broken at spaces.
- Highlights on right-to-left lines are drawn over the selected words, but when a selection spans several lines its boxes cover whole words, not exact character ranges.
