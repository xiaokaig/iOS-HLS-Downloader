# iOS HLS Downloader

A native iPhone app with an embedded WKWebView browser for finding and downloading permitted HLS VOD streams.

## Implemented in the current prototype

- Detects M3U8 URLs observed through Fetch, XHR, and WebKit resource timing.
- Parses master and media playlists and displays available master-playlist variants for quality selection.
- Handles explicit and implicit BYTERANGE offsets for media segments and initialization maps.
- Downloads media segments with a six-worker concurrent scheduler, then assembles them in playlist order.
- Persists completed segment files under Application Support so a repeated download of the same playlist can reuse completed segments after an interruption; failed segments are retried up to three times.
- Supports identity AES-128 encrypted media segments as specified by RFC 8216 §4.3.2.4 (AES-CBC with PKCS7 padding, CBC restarted on each segment, IV from the `IV` attribute or the media sequence number).
- Copies matching WKWebView cookies into URLSession requests for playlist, key, map, and segment URLs.
- Writes fMP4 playlists with EXT-X-MAP as .mp4.
- Attempts an AVFoundation remux from MPEG-TS to MP4: passthrough first, then a re-encoding fallback. If both fail, the original output stays a .ts file. Successful output is validated for video/audio track presence, track duration ratios, and full-frame decodability.
- Splits TS output at `EXT-X-DISCONTINUITY` boundaries, remuxes each part, and merges the parts with `AVMutableComposition`; the merged file is validated again.
- Exposes completed files through the iOS share sheet and Files document sharing.

## Current limitations

This is an early prototype, not a finished downloader:

- Only finite VOD playlists with EXT-X-ENDLIST are accepted; live playlists are rejected.
- TS-to-MP4 conversion depends on AVFoundation supporting the source stream; there is no bundled FFmpeg remuxer.
- The current resume cache is keyed by the playlist URL and is reused when the same download is started again; there is not yet a persisted in-app task list or one-tap automatic recovery UI.
- Pause/resume controls and a dedicated background URLSession implementation are not yet implemented. iOS may suspend ordinary foreground URLSession work when the app enters the background; completed segment files remain cached, but uninterrupted background downloading is not guaranteed.
- Encrypted fMP4 initialization maps, SAMPLE-AES, DRM, and low-latency HLS are not implemented.
- Discontinuity split/merge is implemented but has not yet been verified on device with a real multi-part stream; audio/video offset compensation across parts is still a known risk.
- Cookie forwarding is supported, but arbitrary site-specific request headers and JavaScript-generated authorization headers are not captured.
- WebView sniffing is best-effort and cannot observe every protected or non-WebKit media pipeline.

DRM circumvention and bypassing access controls are out of scope.

## Build and installation

GitHub Actions builds and signs an Ad Hoc IPA for the device(s) registered in the configured provisioning profile, then publishes the IPA and OTA manifest to AList. The current profile authorizes one iPhone. Build numbers equal the Actions run number. The workflow artifact is retained for fourteen days.

Only `fix/ts-remux-build239` may publish to AList. Pushes to `main`, `browser-rewrite`, or any other branch still build and upload an Actions artifact, but are skipped before the OIDC diagnostic, Tailscale, and the Debian receiver, so `latest.json` cannot be overwritten by an older branch with a newer run number. The allowed branch is pinned in the workflow (`PUBLISH_BRANCH`); nothing is published implicitly by being the default branch.

`latest.json` release notes are generated per build from git history: the baseline is the commit of the previously published build, looked up with a read-only token (`actions: read`) against the runs of `ios-build.yml` only, by run number, with the publish timestamp as fallback. Output is capped at eight lines including a "remaining commits" summary, and at 460 characters. The same file supplies both the receiver and the Bark message.

The Debian signing service is the only writer of `latest.json` and the OTA manifest, so its publish response is authoritative. After publishing, a verification step compares that response with the IPA it just built:

- **Built IPA**: `CFBundleShortVersionString` equals `APP_VERSION`, `CFBundleVersion` equals `APP_BUILD`, `InternalGitCommit` equals `GITHUB_SHA`, `CFBundleIdentifier` equals `APP_BUNDLE_ID`.
- **Published record**: `version`, `build`, and `commit` equal the built values; the reported SHA-256 and byte size equal the local IPA; the `ipa` and `manifest` URLs are HTTPS and live under `/versions/<version>-<build>/` on the same host; `otaUrl` is `itms-services://?action=download-manifest&url=` pointing at that same manifest.

The step deliberately does not read `latest.json` or the manifest back over the public AList URL. That read-back was cache-prone and failed good builds for reasons unrelated to the artifact, and AList signs every response with a per-request query string. Manifest content is generated by the same service whose response is checked, so it is not re-parsed.

Only when every check passes is the build reported as published, in the log and in Bark; a successful upload step alone is not enough.

## Browser rewrite (branch: browser-rewrite)

The browser module is being separated from address-field presentation state:

- Only explicit user actions call the browser controller to load, reload, stop, go back, or go forward.
- SwiftUI view updates never issue a navigation request.
- WebKit owns ordinary links, redirects, forms, and history navigation; the navigation delegate only makes policy decisions and records lifecycle events.
- Popup links are routed into a new in-app browser tab rather than replacing the current page.
- HLS sniffing remains independently switchable and deduplicates repeated playlist notifications.
- Diagnostics are bounded to approximately 2 MB, coalesce repeated events, redact common credential query parameters, and copy only the latest 200 lines.

### Browser acceptance checklist

1. Launch with HLS sniffing enabled; open a normal HTTPS page.
2. Search for a term, open multiple result links, then use back and forward.
3. Open GitHub and follow an internal link; confirm the address bar follows the page without returning to the previous URL.
4. Open a link that requests a new window; confirm it opens in the current browser tab.
5. Refresh, stop a loading page, and rebuild the browser.
6. Repeat the same checks with HLS sniffing disabled, then enabled again.
7. Play a permitted HLS VOD page and confirm its playlist appears once in the candidate list.
8. Confirm repeated navigation cancellations do not produce a connection-failure flood and that copied logs contain no more than 200 lines.

The rewrite branch is not considered release-ready until the iOS build succeeds and these device checks pass.

