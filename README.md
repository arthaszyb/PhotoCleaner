# PhotoCleaner (macOS app, v1.0.0 release candidate)

> 1.0.0 is a release candidate: versions 0.2.4 to 1.0.0 were written without a Mac to compile on.
> It becomes 1.0 once it builds cleanly and passes [the release checklist](docs/RELEASE_CHECKLIST.md) on a real library.

A native macOS app that analyses your Photos library on your Mac: it groups similar shots, picks the best one in each group, and flags screenshots, receipts, accidental shots and other clutter.
You tick the photos you want gone; they are deleted only after you confirm (macOS asks again, and deleted photos stay in Recently Deleted for 30 days).
All analysis runs on your Mac. No photo is uploaded.

> The interface follows the Mac's language: English, or Chinese (Simplified) on a Mac set to Chinese. The Chinese text lives in `Resources/zh-Hans.lproj/Localizable.strings`; keys are the English text used in the code.

## Build
Requires macOS 15 or later and Xcode or the Xcode Command Line Tools.

```bash
xcode-select --install          # skip if already installed
git clone https://github.com/arthaszyb/PhotoCleaner.git
cd PhotoCleaner
bash build.sh && open build/PhotoCleaner.app
```

The first time you start an analysis, macOS asks for access to Photos. Choose "Allow Full Access". With limited access (only photos you picked) the app still works, analyses only those photos and says so; the welcome page and the warning bar have a button that opens System Settings > Privacy & Security > Photos.

## Usage
1. Pick a batch size at the top (200 / 500 / 2,000 photos, or the whole library at once) and press "Start". The newest photos come first.
2. When you are done with a batch, press "Next batch". The app remembers where the next batch starts, so "Next batch" (or "Continue where I left off" on the welcome page) still works after you quit and reopen it. It analyses the next, older photos with the same batch size. A batch always ends at a pause in shooting, so a burst is never split between two batches.
3. To go through the whole library, press "Analyse whole library in batches". It runs in the background (tens of minutes to hours for a large library) and keeps the Mac from sleeping. Afterwards the sidebar lists every batch with its groups, suggested deletions and size; open one, review it, and press "Done with this batch, next" to mark it reviewed and open the next one. Stopping or quitting keeps everything analysed so far, and running it again reuses those results.
4. Similar photos come in two lists:
   - "Confident": both ranking methods picked the same photo and it is clearly better. The other photos are ticked.
   - "Needs your pick": the two methods disagree or the photos are too close to call. Nothing is ticked; press "Keep this one" on the photo you want, and the others in the group are ticked.
5. A group is listed only if at least one photo in it may be deleted. Groups where every other photo is a favourite, edited or hidden are left out and counted in the status line.
6. Only the small circle in the top-left corner of a photo ticks or unticks it (red with a checkmark = will be deleted). Clicking a photo just selects it (blue outline).
7. Keyboard: Space previews the selected photo (Space or Esc closes it), ← and → move to the previous or next photo, X ticks or unticks the selected photo, and K keeps the selected photo and ticks the rest of its group. Double-click also opens the preview. Each group header shows how many of its photos are ticked and how much space they take.
8. The Deleted page records how many photos the app has deleted over time and how much space that freed, with thumbnails and reason tags (thumbnails for the latest 3,000 photos). Photos has no public API for Recently Deleted, so the app keeps its own record.
9. "Delete N ticked" at the bottom (or ⌘⌫) asks once in the app, then macOS asks again. The app's confirmation shows where the ticked photos come from (similar photos, screenshots, and so on), warns that with iCloud Photos the deletion reaches all your devices, and suggests a look at the Ticked list when more than 300 photos are ticked. After deleting, an "Open Photos" button takes you to Apple's Photos app, where Recently Deleted keeps them for 30 days.
10. Settings (batch size, iCloud previews, text recognition, similarity and burst gap) are remembered between launches. iCloud previews and text recognition are in the Settings window (⌘, or the gear button).
11. Videos: the sidebar lists every video, largest first, with its size and length. Videos are not compared for similarity; tick large ones you no longer need and delete them with the photos.
12. Each similar group has a "Done looking" button that collapses it for the rest of the session; ticks stay as they are.
13. Single-photo lists can be limited to photos older than 30 days, 90 days or a year, so old screenshots can go as a whole.
14. The preview of a photo in a group shows where it ranks in the group on sharpness, faces, aesthetics score and exposure, and whether anyone's eyes are closed.
15. Photos deleted in Apple's Photos app while PhotoCleaner is open disappear from its lists.
16. Learning from your choices: each time you press "Keep this one" on a photo the app did not pick, a small on-device model learns which qualities you value (sharpness, faces, eyes open and so on). Later groups lean towards your kind of photo. Settings shows what it has learned and can forget it.
17. Menu bar: Library > Start (⌘R), Next batch (⌘]), Stop (⌘.), Analyse whole library (⇧⌘R).

## Settings at the bottom
- **Similarity** (strict to loose): how alike two photos must be to land in one group. It is a limit on the distance between Vision feature prints: about 0.2 means nearly identical, 0.5 (default) the same scene with a small change of angle or expression, 0.8 and above only roughly the same subject.
- **Burst gap** (default 3 minutes): photos are compared only within a run of shots where each photo is at most this long after the previous one. A longer pause starts a new run. It decides which photos are compared, not which are similar.

Both regroup immediately without re-analysing.

## Tags
- Red (reasons to delete, the photo is ticked): exact duplicate, near duplicate, burst similar, blurrier, worse exposure, worse face, closed eyes, lower score, lower resolution, screenshot, text photo, receipt, temporary info, too dark, overexposed, very blurry
- Same reasons in orange: the photo is not ticked and waits for you (needs your pick, or protected)
- Green: best, or your pick
- Blue: favourite, edited, hidden (never pre-ticked); in an album (shown only, does not block ticking, because many apps put photos in albums on their own)
- Orange: utility photo, needs your pick
- Purple: contains an ID or card number (suggested action: hide, not delete)

Hover over a tag to see a one-line explanation. All tags and thresholds live in `Sources/Logic.swift`.

## How decisions are made
- Similarity: Vision image feature prints (`VNGenerateImageFeaturePrintRequest`), compared only within a burst run.
- Best photo, ranked twice within each group, with every value scaled from the worst to the best photo of that group:
  - Method A (technical): sharpness of the faces, or of the main subject when there are no faces (so a soft background does not count against a photo), exposure, face capture quality, closed eyes, resolution, and the camera's own burst pick.
  - Method B (judgement): the Vision aesthetics score, plus face quality and closed eyes.
  - The group is "confident" only when both methods pick the same photo and it leads the runner-up clearly. Near-identical copies are always confident. A favourite, an edited photo or your "Keep this one" choice always wins.
- Closed eyes: eye height divided by eye width from Vision face landmarks, for faces large enough to judge.
- Exact duplicates: identical 64-bit difference hash.
- Clutter: the system screenshot flag, Vision text recognition (Chinese and English), the aesthetics "utility" flag, brightness and sharpness.

## Large libraries (tens of thousands of photos, hundreds of GB)
- The first run over the whole library takes a while: each photo needs a ~512 px preview and runs similarity, face, aesthetics and text recognition. You can stop at any time; what was analysed so far is shown.
- Sizes count everything deleting a photo frees: the photo, the video half of a Live Photo, a RAW pair and edited versions.
- Results are cached on your Mac, so later runs only analyse new or changed photos. Each batch reads only its own cached results, so memory stays bounded however large the library is.
- Local previews and thumbnails are used first. Only when no usable local preview exists is a small preview fetched from iCloud; originals are never downloaded.
- Regrouping after a slider change runs in the background. Thumbnails stop loading when scrolled off screen, and at most 1,500 stay in memory.
- Turning off text recognition makes analysis noticeably faster (receipts, temporary info and ID numbers are then not detected).

## Local files
All under `~/Library/Application Support/PhotoCleaner/`, never uploaded:
- `cache.sqlite`: analysis cache. Delete it to analyse everything again.
- `deleted.json` and `deleted-thumbs/`: the deletion record and its thumbnails. Clear them from the Deleted page.
- `batches.json`: the whole-library batch list and which batches you have reviewed.
- `personal.json`: what the app learned from your "Keep this one" choices. Forget it in Settings.

## Distribution
- `bash build.sh` makes an ad-hoc signed app for your own Mac.
- `SANDBOX=1 bash build.sh` signs it with `Resources/PhotoCleaner.entitlements` (App Sandbox and the Photos library), the way a Mac App Store build runs, so sandbox problems show up early.
- `Resources/PrivacyInfo.xcprivacy` declares that the app collects no data and uses UserDefaults only for its own settings.
- Shipping to other people needs an Apple Developer account: Developer ID signing and notarization for direct download, or an App Store build made with Xcode. See [the release checklist](docs/RELEASE_CHECKLIST.md).

## Known limitations
- The default similarity (0.5), the closed-eyes ratio (0.18) and the confidence margin (0.08) are estimates, not yet tuned on real libraries.
- Version 0.2.4 changes the analysis, so the first run after updating analyses every photo again.
- Photos without a local original (iCloud "Optimize Mac Storage"): the "iCloud previews" switch is on by default and fetches a ~512 px preview for analysis and ~1,600 px for the preview window, never the original. With it off the app makes no network requests, and such photos are skipped except for the screenshot rule.
- If the Dock still shows the old icon after an update, quit and reopen the app. The icon is generated by `tools/make_icon.py`.
- Videos are listed by size but not analysed for similarity.
- Photos in an iCloud Shared Library are not told apart from your own: Photos offers no public way to see who added a photo.
- Text recognition runs on every photo; limiting it to likely screenshots and documents would be faster but would miss receipts photographed with the camera.
