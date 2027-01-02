# SaveMax

iPhone/iPad app: copy or share a TikTok, YouTube, X or Instagram link and the full-quality video or photo goes to Photos, metadata removed, dated now so it lands at the end of the gallery. Replaces the old `tiktok-hd-downloader` repo.

## How each site works
Every site has several methods, tried best first. If one fails, also halfway through its download, the next takes over. The app shows which one was used, and why better ones were skipped. Nothing is added to Photos until a whole post has arrived. Methods that settle for a smaller file come last and have "smaller version" or "ready-made file" in their name. If the app was left during a download, the same method is tried again first.

- **TikTok:** the file the creator uploaded, from before TikTok's compression. TikTok doesn't give it out, but [TikWM](https://www.tikwm.com) does (`/api/video/task/submit`, then `/task/result`). MusicallyDown's and TikVid's HD buttons lead to the same file on the same server (`v16.tokcdn.com/…_original.mp4`), so TikWM is asked directly and those two are backups. Then TikWM's normal HD version (TikTok's own compressed one, up to 1080p60), TikTok's website, and the Cloudflare helper `asafa`. All three "original" methods depend on TikWM's server; if it's down, TikTok's compressed versions are what's left.
- **YouTube:** picture and sound are downloaded separately and joined without re-encoding. Four of YouTube's own players are asked. For 4K the Vision Pro player comes first; YouTube cuts off about a third of its visits after 1 MB, so the end of the file is checked and it gets three tries. The Producer app player stops at 1080p60 but worked every time, so it comes after the players with 4K, and first when 1080p is enough. A fresh visitor number is sent with each, otherwise YouTube answers "confirm you're not a bot". Above 1080p YouTube only has AV1 and VP9, so 4K needs an iPhone that plays AV1 (15 Pro and newer).
- **X:** X's own visitor access, then FxTwitter, then vxTwitter. X never gives out the uploaded file; its largest MP4 is the best there is.
- **Instagram:** what the website shows visitors, then your account if you signed in. Both give the DASH list with the best stream. The uploaded file isn't available. Instagram has 1080p (up to 60 fps) only in VP9, which Photos can't play; in H.264 it stops at 720p. So the VP9 version is downloaded, decoded with Google's libvpx (`ios/VPX`, built by `build.sh`) and encoded as H.265 by the phone's chip at about five times the bitrate, with the same frame times. The app says "converted from VP9 to H.265" then. If converting fails, the 720p version is saved as it is. Private posts come in the version Instagram gives your account.

**Tabs.** *Video*: one link, saved as soon as it's pasted. *Bulk*: pick a site, fill in several links and tap Save. For TikTok and Instagram a field can also be a username or profile link, which saves the whole profile (or the newest 10, 30 or 100). While Bulk is open, copied links land in its fields instead of being saved at once. Every saved post is remembered, and skipped when you download its profile; Settings can forget them. What wasn't saved yet is still there after a restart. If a site stops listing a profile halfway, the posts found so far are saved and the app says that older ones are missing. Keep the app open during a long run.

**Choosing pictures.** For TikTok and Instagram posts with more than one picture the Video tab and the Share button show them, all ticked, and wait for Save. Everything else still saves by itself, and Bulk always takes whole posts. Settings can turn the question off. A post saved in part isn't remembered as saved.

**Profile lists.** TikTok: `/api/creator/item_list/`, walked back by date. Instagram: the visitor queries `PolarisLoggedOutDesktopWWWProfilePostsTabContentQuery` and its `_connection` for the next pages. With an account it's `PolarisProfilePostsTabContentQuery_connection`; the app looks up a new number for that one by itself if Instagram changes it.

**Signing in** (Instagram and TikTok) is only for private accounts you follow. You sign in on the site's own page; the session is kept in the keychain and only sent to that site, never to TikWM or the other services. Those can't see private posts, so private TikToks come from TikTok itself, in the best version its website has, not the original upload.

**Order in Photos.** Metadata is stripped and every item gets the moment of saving as its date, each a little later than the one before. Profiles are saved oldest first, so the newest post ends up last. X's GIFs are MP4 videos on X's side and are saved as that, without losing quality.

When a site stops working, yt-dlp's source is the place to look for new values (`youtube/_base.py`, `instagram.py`, `twitter.py`).

**Quality** is picked on the main screen and remembered, so pasting still saves right away. The Share button uses the same choice. If a post has nothing within the limit, the smallest version is saved. A few last-resort backups offer only one version, which can be above the limit.

## Decisions
- Installed as an IPA, not from the App Store.
- iOS can't watch the clipboard in the background: open the app after copying, or use the Share button.

## Folders
- `ios/` the app (XcodeGen, bundle `com.metesahin.savemax.C295W4CBW6`). GitHub Actions builds `SaveMax.ipa`, unsigned. In a private repo `ios/sign.sh` signs it when the secrets listed in `ios.yml` are set; from a public one a signed build would show everyone the IDs of your devices. No Apple keys belong in this repo.
- `worker/worker.js` source of the `asafa` helper. Updates are pasted into Cloudflare by hand. Needs a D1 database bound as `DB` and a `LOG_PASSWORD` secret for the download log.
- `site/` the old TikTok website and its log page.
- `scripts/` Python: `tiktok_hd.py` (single links), `tiktok_profile_hd.py` (whole profiles, made for a-Shell on iPad).
