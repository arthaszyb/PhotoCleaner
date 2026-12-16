# PhotoCleaner (macOS app, v0.2.3)

A native macOS app that analyses your Photos library on your Mac: it groups similar shots, picks the best one in each group, and flags screenshots, receipts, accidental shots and other clutter.
You tick the photos you want gone; they are deleted only after you confirm (macOS asks again, and deleted photos stay in Recently Deleted for 30 days).
All analysis runs on your Mac. No photo is uploaded.

> The app's user interface is currently in Chinese.

## Build
Requires macOS 15 or later and Xcode or the Xcode Command Line Tools.

```bash
xcode-select --install          # skip if already installed
git clone https://github.com/arthaszyb/PhotoCleaner.git
cd PhotoCleaner
bash build.sh && open build/PhotoCleaner.app
```

The first time you start an analysis, macOS asks for access to Photos. Choose "Allow Full Access".

## Usage
1. Pick a range at the top (latest 200 / 500 / 2,000 photos, or all) and start the analysis.
2. The sidebar lists similar-photo groups and the single-photo rules: screenshots, receipts, temporary info, text photos, too dark, overexposed, very blurry, utility photos, and ID or card numbers. Empty categories are shown greyed out with 0. Screenshots are never grouped as similar photos.
3. Only the small circle in the top-left corner of a photo ticks or unticks it (red with a checkmark = will be deleted). Clicking a photo just selects it (blue outline).
4. Press Space to preview the selected photo; Space or Esc closes the preview, ← and → move to the previous or next photo, and you can tick photos from the preview. Double-click also opens it. Red outline = ticked, green outline = best of its group.
5. The Deleted page records how many photos the app has deleted over time, how much space that freed, how many times you deleted, plus thumbnails and reason tags for each deletion (thumbnails for the latest 3,000 photos; older entries keep count and size only). Photos has no public API for reading Recently Deleted, so the app keeps its own record, which you can clear at any time.
6. Each similar-photo group has "keep best only" and "keep all" buttons.
7. "Delete N ticked" at the bottom (or ⌘⌫) asks once in the app, then macOS asks again.
8. The similarity threshold and time window sliders regroup immediately without re-analysing.

## Tags
- Red (reasons to delete): exact duplicate, near duplicate, burst similar, blurrier, worse exposure, worse face, lower score, lower resolution, screenshot, text photo, receipt, temporary info, too dark, overexposed, very blurry
- Green: best
- Blue (protected, never pre-ticked): favourite, edited, in an album, hidden
- Orange (worth a look, never pre-ticked): utility photo
- Purple: contains an ID or card number (suggested action: hide, not delete)

Hover over a tag to see a one-line explanation. All tags and thresholds live in `Sources/Logic.swift`.

## How decisions are made
- Similarity: Vision image feature prints (`VNGenerateImageFeaturePrintRequest`), compared only between photos taken within the time window.
- Best photo: Vision aesthetics score, face capture quality, sharpness and exposure. A favourite or edited photo always wins.
- Exact duplicates: identical 64-bit difference hash.
- Clutter: the system screenshot flag, Vision text recognition (Chinese and English), the aesthetics "utility" flag, brightness and sharpness.

## Large libraries (tens of thousands of photos, hundreds of GB)
- The first run over the whole library takes a while: each photo needs a ~512 px preview and runs similarity, face, aesthetics and text recognition. You can stop at any time; what was analysed so far is shown.
- Results are cached on your Mac, so later runs only analyse new or changed photos.
- Local previews and thumbnails are used first. Only when no usable local preview exists is a small preview fetched from iCloud; originals are never downloaded.
- Regrouping after a slider change runs in the background. Thumbnails stop loading when scrolled off screen, and at most 1,500 stay in memory.
- Turning off text recognition makes analysis noticeably faster (receipts, temporary info and ID numbers are then not detected).

## Local files
All under `~/Library/Application Support/PhotoCleaner/`, never uploaded:
- `cache.sqlite`: analysis cache. Delete it to analyse everything again.
- `deleted.json` and `deleted-thumbs/`: the deletion record and its thumbnails. Clear them from the Deleted page.

## Known limitations
- The default similarity threshold (0.5) is an estimate. Try the latest 200 photos first and move the slider if groups are too loose or too tight.
- Photos without a local original (iCloud "Optimize Mac Storage"): the "iCloud previews" switch is on by default and fetches a ~512 px preview for analysis and ~1,600 px for the preview window, never the original. With it off the app makes no network requests, and such photos are skipped except for the screenshot rule.
- If the Dock still shows the old icon after an update, quit and reopen the app. The icon is generated by `tools/make_icon.py`.
- Videos and the video part of Live Photos are not analysed.
