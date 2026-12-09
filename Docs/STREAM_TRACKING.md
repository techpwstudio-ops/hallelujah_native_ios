# Stream tracking — ownership, battery, background upload (2026-12-07, branch somesh)

This mirrors the Flutter change (`ghallelujah_app` `docs/stream_tracking_reliability.md`)
and the backend's `docs/features/stream-tracking-scale.md`. **Uncompiled and
untested on a device.**

## Only the owner's plays are uploaded
- `queued_analytics_events.ownerID` (migration `addOwnerToQueuedAnalyticsEvents`).
- `AnalyticsOwner` holds the signed-in user's id, readable synchronously. It is
  seeded from the persisted user at launch and kept in step by
  `CurrentUserStore.observeUserID`.
- `AnalyticsService.track` drops events when nobody is signed in, and stamps
  every queued row with the owner.
- `AnalyticsSyncEngine` uploads only the current owner's rows. Rows from before
  the migration (`ownerID` NULL) are adopted once by the signed-in user.
  Another account's rows wait 30 days for that account to sign in again, then
  are dropped. Before this, a queue the logout flush couldn't send was uploaded
  by whoever signed in next and credited to them.

## Battery
`PlaybackAnalyticsRecorder` polled every 2 s for the whole song. It now sleeps
until the next milestone (capped at 30 s) and polls every 2 s only over the
last 15% of the track, where a repeat-one wrap must be caught. A seek re-arms
the poll.

## Background upload
`AnalyticsBackgroundSync` listens for `didEnterBackgroundNotification` and
uploads pending rows inside a `beginBackgroundTask` window. The 30-minute
batching window is skipped on this path, but it runs at most once every
10 minutes and failure backoff still applies. Nothing runs while the app is not
running: queued plays wait for the next launch and are not lost.
