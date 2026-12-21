# SaveMax

iPhone/iPad app: copy or share a TikTok, YouTube, X or Instagram link and the full-quality video or photo goes to Photos, metadata removed, dated now so it lands at the end of the gallery. Replaces the old `tiktok-hd-downloader` repo.

## How each site works
- **TikTok:** MusicallyDown's HD file (from before TikTok's compression), asked from the phone first, then through the Cloudflare helper `asafa`, which also does photo posts. Since Dec 2026 MusicallyDown needs a token, then a ticket from `/verify`, before `/download`.
- **YouTube:** picture and sound are downloaded separately and joined without re-encoding.
- **X:** FxTwitter first, vxTwitter as backup (FxTwitter says "not found" for some posts that exist).
- **Instagram:** public posts work without signing in; if refused, sign in once from the gear button.

## Decisions
- Installed as an IPA, not from the App Store.
- iOS can't watch the clipboard in the background: open the app after copying, or use the Share button.

## Folders
- `ios/` the app (XcodeGen, bundle `com.metesahin.savemax`). GitHub Actions builds an unsigned `SaveMax.ipa`; no Apple keys belong in this repo.
- `worker/worker.js` source of the `asafa` helper. Updates are pasted into Cloudflare by hand. Needs a D1 database bound as `DB` and a `LOG_PASSWORD` secret for the download log.
- `site/` the old TikTok website and its log page.
- `scripts/` Python: `tiktok_hd.py` (single links), `tiktok_profile_hd.py` (whole profiles, made for a-Shell on iPad).
