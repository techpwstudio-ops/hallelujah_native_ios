# Play-time links

Backend design: `gs_nh_backend` `docs/features/play-time-links.md`.

Once the admin sets **iOS: lists without links from build** (Developer →
Security → Play-time links) to this build or lower, song lists arrive with
`audioUrls` empty. The app then asks `GET /play-links?ids=` when a song is
about to play.

## Order of sources in `AudioEngine.makePlayerItem`

1. A downloaded file (encrypted or plain).
2. A still-valid link from the song's own list (`audioUrls`): the old path,
   used while the server still sends links. No request.
3. A play-time link from `PlayLinkStore`.
4. The authenticated file proxy (`/api/proxy?path=`), as every older build
   does. A failed item is retried here too (`forceProxy`).

## Performance

- One request covers the song plus the next 4 queued songs that are streamed
  and have no usable list link (endpoint cap: 10 ids). The ahead window then
  finds them in memory.
- Never two requests for one song: a second caller waits on the first.
- A caller waits at most 2.5 s; after that, or on any error, the proxy plays
  it. The answer still fills the cache for later songs.
- Links stay in memory only (never on disk) until the server's `validUntil`.
- Its own `HTTPClient`, called with `silent: true` so a 429 never toasts.

## What still goes through the proxy

Downloads (`DownloadEngine`) and the silent video. Both count against the
per-hour song budget on the server, so bulk downloads of more than the
budget in an hour are refused once the budget is on **Enforce**.

Tests: `Tests/Platform/Audio/PlayLinkStoreTests.swift`. Not compiled on
Linux; build in Xcode before release.

## Queue cases (2026-12-10)

| Case | What happens |
| --- | --- |
| Queue paused for hours, then play | `resume()` sees a lapsed `Expires` on the current or an ahead item and rebuilds them from fresh links first (current one at its position), then plays. No failure, no proxy hop. |
| Seek after the link lapsed | `seek(to:)` rebuilds the current item from a fresh link at the new position. |
| A signed link refused anyway (CDN key rotated, clock skew) | `handleItemFailure`: one retry with a FRESH play link at the same position, then the proxy retry as before, then "Couldn't play". |
| Auto-advance in the background / locked | Ahead items are built 2 songs early with links fetched in the same request as the song before; topping up the window fetches over the network like any request while background audio runs. A lapsed ahead item fails on becoming current and takes the fresh-link retry. |
| Shuffle, repeat, skipping far | `play` / `adoptQueue` rebuild from the new order; each new item asks for itself plus the next 4 (one request), or waits ≤ 2.5 s and uses the proxy. |
| CarPlay | Same `AudioEngine`, same path. |
| Offline, then online | Link and proxy both fail; the song shows failed. Tapping play rebuilds it (`needsRebuildToPlay`) and asks for a fresh link. Failed fetches are never cached. |
