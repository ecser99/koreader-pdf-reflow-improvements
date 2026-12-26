# KOReader PDF reflow improvements

These experimental patches make reading PDF books on e-readers with KOReader easier when **Reflow** is enabled. They aim to prevent text lines from being cut in half at the top or bottom of the screen and reduce or eliminate duplicated lines when turning pages.

## What the patches do

Without the patches, reflowed text may be cut at arbitrary screen boundaries. Lines may get duplicated on the next screen.

Both patches aim to display complete lines without cuts, avoid unnecessary overlap, and provide a 2 mm margin above and below the text. Works best for Text-based PDFs and good quality scan PDFs.

| Patch | Reading mode | Behaviour |
| --- | --- | --- |
| `2-reflow-page-pagination-v0.3.lua` | Page | Preserves the original PDF page boundaries. |
| `2-reflow-continuous-pagination-v0.2.lua` | Continuous | Continues onto the next original PDF page to fill the screen. |

The two patches can be installed and enabled at the same time. Only the patch for the selected reading mode is used\\



### Sreenshots Before the paches:
First line cut, last lines duplicated on the next screen: 

Reader_timemach.pdf_p15_1 BEFORE.png \
Reader_timemach.pdf_p15_2 BEFORE.png

### Sreenshots After the patches:  
First line clean, no duplicates:

Reader_timemach.pdf_p15_1 AFTER.png \
Reader_timemach.pdf_p15_2 AFTER.png


## Installation

1. Exit KOReader and connect your e-reader to your computer.
2. On Kobo, open `.adds/koreader/patches/`. Create the folder if necessary.
3. Copy the two Lua patch files into this folder. Remove any older versions of the same patches.
4. Safely disconnect the device and restart KOReader.
5. Open a PDF, enable **Reflow**, and select **Page** or **Continuous** as the view mode.

To enable or disable a patch, go to **Tools → More tools → Patch Management → After setup** in the file browser. Tick or untick the patch and restart KOReader.

Alternatively, append `.disabled` to the Lua filename to disable the patch, or remove that suffix to enable it. Restart KOReader after changing the filename.

### Adjust the margins

Near the beginning of each Lua patch, change these two values (in millimetres):

```
local TOP_MARGIN_MM = 2
local BOTTOM_MARGIN_MM = 2
```

Save the file and restart KOReader.



## Testing and limitations

- Target device: Kobo Libra H2O, KOReader 2026.07.2. (tested)

## Others

Related KOReader issues:

- [#4382 — No top/bottom margin in the middle of page when using PDF reflow](https://github.com/koreader/koreader/issues/4382)
- [#8303 — PDF formatting](https://github.com/koreader/koreader/issues/8303)

These improvements were developed with AI assistance, guided by user requirements and real-device testing.
