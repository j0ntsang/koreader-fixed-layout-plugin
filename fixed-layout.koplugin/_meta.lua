local _ = require("gettext")
return {
    fullname = _("Fixed-layout books"),
    description = _([[Displays fixed-layout (pre-paginated) EPUBs such as picture books and comics, which KOReader's reflowable engine cannot lay out. Each page is rendered once to an image, exactly as designed, and the book opens as a page-image (CBZ) copy kept in KOReader's cache. The original EPUB is never modified.]]),
}
