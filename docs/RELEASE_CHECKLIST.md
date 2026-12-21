# Release checklist

PhotoCleaner 1.0.0 is a release candidate until every item below passes on a Mac.

## 1. Build
- [ ] `bash build.sh` finishes without errors (send `build/build-log.txt` if not).
- [ ] `SANDBOX=1 bash build.sh` also builds, and the sandboxed app can read the Photos library.

## 2. First run
- [ ] The welcome page shows; "Start" asks for Photos access.
- [ ] With "Limited Access" the warning bar appears and "Open System Settings" opens the Photos privacy page.
- [ ] A Mac set to Chinese shows Chinese everywhere; a Mac set to English shows English.

## 3. Review on a real library (start with 200 per batch)
- [ ] In "Confident", the kept photo is the one you would keep in at least 9 of 10 groups.
- [ ] "Needs your pick" groups have nothing ticked; "Keep this one" and K tick the rest.
- [ ] Space, ← →, X and K work in the grid and in the preview.
- [ ] Single-photo rules: screenshots, receipts and text photos are right; the age filter works.
- [ ] Videos page lists videos largest first; a ticked video stays ticked after moving a slider.

## 4. Deleting
- [ ] The confirmation shows the breakdown and the iCloud warning; macOS asks again.
- [ ] Deleted items appear in Recently Deleted in Photos and on the Deleted page with the right total.
- [ ] Deleting a photo in Photos while the app is open removes it from the app's lists.

## 5. Large library
- [ ] "Analyse whole library" runs to the end (or stops and resumes) without running out of memory; the Mac does not sleep meanwhile.
- [ ] Opening a batch from the list is quick; "Done with this batch, next" moves on.

## 6. Shipping (needs an Apple Developer account)
- [ ] Developer ID signing and notarization for direct download, or an Xcode project and App Store Connect record for the Mac App Store.
- [ ] App Store privacy label: "Data Not Collected".
- [ ] Final app name, icon review, screenshots and a support page.
