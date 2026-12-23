# SaveMax

iPhone/iPad app: copy or share a TikTok, YouTube, X or Instagram link and the full-quality video or photo goes to Photos, metadata removed, dated now so it lands at the end of the gallery. Replaces the old `tiktok-hd-downloader` repo.

## How each site works
Every site has several methods, tried best first. If one fails, also halfway through its download, the next takes over. The app shows which one was used, and why better ones were skipped. Nothing is added to Photos until a whole post has arrived.

- **TikTok:** the file the creator uploaded, from before TikTok's compression. TikTok doesn't give it out, but [TikWM](https://www.tikwm.com) does (`/api/video/task/submit`, then `/task/result`). MusicallyDown's and TikVid's HD buttons lead to the same file on the same server (`v16.tokcdn.com/…_original.mp4`), so TikWM is asked directly and those two are backups. Then TikWM's normal HD version (TikTok's own compressed one, up to 1080p60), TikTok's website, and the Cloudflare helper `asafa`. All three "original" methods depend on TikWM's server; if it's down, TikTok's compressed versions are what's left.
- **YouTube:** picture and sound are downloaded separately and joined without re-encoding. Four of YouTube's own players are asked. For 4K the Vision Pro player comes first; YouTube cuts off about a third of its visits after 1 MB, so the end of the file is checked and it gets three tries. The Producer app player stops at 1080p60 but worked every time, so it's next, and first when 1080p is enough. A fresh visitor number is sent with each, otherwise YouTube answers "confirm you're not a bot". Above 1080p YouTube only has AV1 and VP9, so 4K needs an iPhone that plays AV1 (15 Pro and newer).
- **X:** X's own visitor access, then FxTwitter, then vxTwitter. X never gives out the uploaded file; its largest MP4 is the best there is.
- **Instagram:** your account if you signed in (gear button), then what the website shows visitors. Both give the DASH list with the best stream. The uploaded file isn't available.

When a site stops working, yt-dlp's source is the place to look for new values (`youtube/_base.py`, `instagram.py`, `twitter.py`).

**Quality** is picked on the main screen and remembered, so pasting still saves right away. The Share button uses the same choice. If a post has nothing within the limit, the smallest version is saved. A few last-resort backups offer only one version, which can be above the limit.

## Decisions
- Installed as an IPA, not from the App Store.
- iOS can't watch the clipboard in the background: open the app after copying, or use the Share button.

## Folders
- `ios/` the app (XcodeGen, bundle `com.metesahin.savemax`). GitHub Actions builds an unsigned `SaveMax.ipa`; no Apple keys belong in this repo.
- `worker/worker.js` source of the `asafa` helper. Updates are pasted into Cloudflare by hand. Needs a D1 database bound as `DB` and a `LOG_PASSWORD` secret for the download log.
- `site/` the old TikTok website and its log page.
- `scripts/` Python: `tiktok_hd.py` (single links), `tiktok_profile_hd.py` (whole profiles, made for a-Shell on iPad).
