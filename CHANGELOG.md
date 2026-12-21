# Changelog

## 1.0.0 (release candidate)
- Learns from your "Keep this one" choices with a small on-device model; Settings shows what it learned and can forget it.
- Library menu with shortcuts for Start, Next batch, Stop and Analyse whole library.
- App Sandbox entitlements (`SANDBOX=1 bash build.sh`) and a privacy manifest.
- VoiceOver labels for photos and tick buttons.
- Fixes: ticked videos were unticked whenever photos were regrouped; groups stayed on screen after every photo in them was deleted; background work no longer captures mutable state.

## 0.4.0
- Videos page sorted by size; full sizes including Live Photo video and RAW; follows deletions made in Photos; ranking explanation in the preview; "Done looking" for groups; age filter for single-photo lists; Settings window; English interface text with a Chinese (Simplified) translation.

## 0.3.0
- Safer delete confirmation (sources, iCloud sync warning), limited Photos access, X and K shortcuts, remembered settings and batch position, welcome page.

## 0.2.4
- Two-method best pick with "Needs your pick", "Keep this one", next batch and whole-library batch run, 3-minute burst gap.

## 0.2.3
- Deleted page with lifetime totals, analysis cache, stop button, background regrouping.
