# Changelog

All notable changes to Wallwright are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added
- A stop button on a downloading card in the six browse sources and Steam Workshop, and a Stop
  button for Direct URL and the Steam Workshop import panel. Closing either panel during a
  download now keeps the download on show when it is reopened.
- A Stop button for YouTube downloads, which also stops the conversion that can follow and
  removes what was downloaded. The address and options stay for another try.
- Each wallpaper keeps its own clock setup: format, sizes, color, alignment, opacity, seconds,
  24-hour time, Summit line length and position. It is saved as you edit and applied when you
  switch back. Showing the clock and dragging mode stay global.
- Use for New Wallpapers in the Clock Overlay panel makes the current clock layout the starting
  one for wallpapers with no saved clock setup. Color is not included.
- The Custom clock color follows the wallpaper: the wallpaper's second most common color, paired
  with a tinted white or near-black chosen against its most common color for contrast. Start,
  end and direction can be changed per wallpaper, with Reset to Auto to go back.
- A color filter in the library's Filters sidebar.
- A global Quick Switcher hotkey (Control-Command-K, changeable in Settings) opens the ⌘K
  search from any app. If it had to open the library, picking a wallpaper or pressing Escape
  closes it again and returns to the app you were in.
- Add Pinned in the Playlist panel adds every pinned wallpaper that isn't in the playlist yet.
- Video Fit setting (Fill, Fit or Stretch) for video and image wallpapers. Settings sets it for
  all wallpapers, and the library's details panel can give one wallpaper its own choice. Like
  the general setting, it affects the desktop, not the lock screen.
- New named-pipe commands: `status`, `palette`, `apply <title>`, `import <path>`, `toggle` and
  `togglemute`.
- A `wallwright` command-line script (`scripts/wallwright`) for those commands. It doesn't hang
  when the app isn't running, checks its input and prints replies.
- An optional `~/.config/wallwright/on_change.sh` script, run when the wallpaper changes with
  `--file`, `--dominant-hex`, `--accent-hex` and `--is-dark`. The color arguments are left out
  if the preview can't be read.
- The active wallpaper's colors are written to `~/.config/wallwright/palettes/current.json`.
- Wallpaper folders added, removed or renamed in Finder show up without a relaunch.

### Changed
- A still wallpaper is held in memory once, not twice: about 36MB less for a 4K picture on a
  Retina screen (130MB down to 94MB for the app). It looks the same; a picture that isn't plain
  opaque RGB (grey, 16-bit, see-through) is shown as before.
- "Laptop on battery" set to Pause or Stop now applies to the lock screen too: on battery it
  shows a still picture instead of playing the video. For a video that opens on a blank frame,
  that picture is taken from further into it.
- New wallpapers start with the Custom clock color.
- Changing the desktop wallpaper dissolves from the old one to the new one instead of cutting.
  Between videos, the old picture is held still while the new video loads; a few videos can
  still cut. Between a video and an image, the old one stays, a video still playing, until the
  new one is ready, where it used to show black while loading. A new video also starts loading
  sooner after you pick it.
- When the wallpaper changes, the clock keeps its old look until the new picture appears, then
  fades to the new look with it, instead of changing as soon as the wallpaper is picked. If
  the new wallpaper keeps its clock somewhere else, the clock glides there as it changes.
- The lock screen plays video at its own frame rate, up to 60 fps on power and 30 fps on
  battery, instead of a fixed 12 fps. It pauses while the display is asleep.
- The lock screen extension creates its video player only while the screen is locked.
- Video wallpapers no longer pause on the last frame each time they loop. This was most
  noticeable on 4K video.
- The lock screen takes video frames in the video's own color format instead of converting
  them to BGRA, which should use much less memory. In a test with a 4K file, the video
  decoder used about 236 MB instead of about 600 MB.
- The library interface is kept in memory only while its window is in use. In testing this
  lowered the app's memory footprint at launch from about 160 MB to about 76 MB. It is let go
  90 seconds after the window closes, so reopening the library soon after is instant and keeps
  its place and thumbnails.
- A video is no longer also registered as one of macOS's own aerial wallpapers; the lock screen
  extension does that job alone. Switching restarts the macOS wallpaper process once instead of
  twice, nothing is copied into Apple's aerial folders, and the first launch removes what the old
  method left there.

### Fixed
- With a picture as the wallpaper, a Mac that went to sleep or locked on its own showed macOS's
  default wallpaper and screen saver instead of the picture. Switching away from a video
  wallpaper left the lock screen and screen saver settings empty, and nothing filled them again
  for a picture. The picture now shows there, made once at the size of your largest screen.
  The desktop still uses macOS's own picture. A Dynamic Desktop picture shows the frame for the
  time of day, picked again as the screen locks, and not always its first frame. macOS's own
  desktop picture for it is now a picture of that same frame too, because after a long sleep
  macOS showed its own choice of frame, which didn't match the one on the desktop.
- After a restart the lock screen could show macOS's default wallpaper even with a picture or a
  Dynamic Desktop wallpaper set. Taking a video wallpaper down left desktops that macOS reuses
  after a restart set to nothing, and a lock reads the one in use. Wallwright now gives every
  such desktop the picture.
- Pictures from the browse sources stayed in memory after the library window was closed, along
  with up to 50MB of downloaded pages and pictures. After a day with the library opened 3 times,
  Wallwright used 328MB with the window closed. The browse pictures are now let go with the
  library's own, and downloads are kept on disk only, so browsing again doesn't download them
  again.
- Large Steam Workshop items could never finish downloading on a slower connection: every
  download was stopped after 5 minutes, even while it was still going. Now a download runs as
  long as it needs, and is stopped only after 2 minutes with no progress at all, such as when
  steamcmd is stuck waiting for a password.
- Steam Workshop downloads that never made it into the library stayed on disk for good. They are
  now removed when Wallwright opens.
- A Steam Workshop download still waiting for review when Wallwright quit was lost, and had to be
  downloaded again. It is now kept and offered for review again the next time the library window
  opens. Importing or skipping it, or closing the review, lets it be removed as before.
- A Steam Workshop item that downloaded but then failed to import was deleted anyway, and the
  alert only said "Unkown Error". The download is now kept, and the alert says why the import
  failed. Wallpaper folders and zips added from the Open panel or by dragging also say which
  ones weren't imported and why, where before some were skipped without a word.
- Importing a wallpaper package could delete files outside it. The package's own description says
  which video and preview files to convert or remove, and those names could lead anywhere on the
  Mac. A package that names or links to files outside its own folder is now refused.
- After a video was cropped, the lock screen kept the uncropped picture as the still shown before
  the video starts.
- The still shown on the lock screen until the video starts was only 640 pixels wide, so it looked
  soft and then snapped sharp. It is now made at the screen's size, or the video's if that is
  smaller.
- A video whose picture doesn't start right at the beginning of the file got no lock screen still
  of its own, and the small library preview was used instead.
- Closing the YouTube import window with its Close button during a download no longer forgets
  the download. It stayed running out of sight, and a second one could be started over it.
- The YouTube import window was too short with Trim open, which squeezed its contents.
- Short videos froze briefly on the lock screen each time they started over. A video shorter
  than two minutes is now lined up several times over, so it starts over far less often.
- A hotkey cleared in Settings no longer comes back with its default at the next launch.
- Quitting Wallwright, or switching to an image, no longer leaves Wallwright as your screen
  saver. It could remember itself as your previous screen saver, or fail to remember yours.
- Quitting Wallwright puts back the desktop picture you had when you opened it. It used to
  keep the first picture it ever saved, even after you had chosen another.
- Opening Wallwright or switching to a video no longer deletes the other files in macOS's
  aerial wallpaper folders. Apple's aerial videos you downloaded were removed, and macOS
  downloaded the aerial thumbnails again each time. Wallwright now deletes only its own files.
- The lock screen video no longer shows as a still picture on the first lock after opening
  Wallwright or switching wallpapers. Wallwright stopped also setting a still desktop
  picture for videos, so Adjust Menu Bar Color now applies to image wallpapers only.
- The lock screen no longer loses frames of a 60fps video during some plays.
- The lock screen no longer drops its connection to macOS when the Mac wakes or the time
  changes. macOS sends a message about it that Wallwright now answers.
- Image wallpapers imported by older versions, which used the full image as their thumbnail,
  now get a small thumbnail automatically. The image itself isn't changed. Their automatic
  clock color can shift a little, since colors are read from the thumbnail.
- The Dock menu no longer hangs and shows "Application Not Responding".
- The system log no longer shows the Inbox topic address, wallpaper titles, imported file paths
  or paths with your user name, and no longer saves routine window checks. The lock screen
  extension writes its own log file only in debug builds, and removes the old one.
- DesktopHut video downloads work again after the site changed its pages. Wallpapers it offers
  only as `.zip` now say so instead of "Couldn't find a download link".
- AlphaCoders titles and tags no longer show `&amp;` in place of `&`.
- Scrolling a browse tab during a download stutters less. Progress now redraws only the
  downloading card's progress bar, a few times a second at most, instead of the tab's grid on
  every network callback, up to hundreds of times a second.
- Picking from Recent Wallpapers no longer brings back a wallpaper as it was before a trim,
  crop or pin change.
- "Other Application Playing Audio" no longer stops working after the wallpaper has been
  unmuted once, and a change to the rule takes effect right away.
- A wallpaper paused because a window covered it plays again the moment it comes back into
  view, for example as a desktop swap starts sliding in, instead of staying frozen for another
  second or more.
- Reset Position moves the clock right away.
- After several quick wallpaper switches, the lock screen and `on_change.sh` no longer end up on
  an earlier wallpaper.

## [1.1.0] - 2026-11-24

### Added
- Video wallpapers now play live on the lock screen and screen saver through a real macOS
  ExtensionKit wallpaper provider, not just the desktop. The old aerials catalog hack
  (`AerialsInjector`) stays in place as an automatic fallback for everything else it already
  does, and the new provider force-selects itself on top of it. Decoding pauses automatically
  whenever the screen is unlocked, so there's no background CPU cost outside the moments the
  video is actually visible.
- Steam Workshop import can now search by keyword, not just paste a link/ID. The Steam icon's own
  popup gained a Link/Search toggle for a quick one-off paste-and-go (with its own freely-
  changeable Video/Scene/All Type picker); "WEVideo" (Video Sources popover) and "WEScene" (Image
  Sources popover — a Scene result commits as a static image, so it's grouped with UHDPaper/
  AlphaCoders rather than with WEVideo) open full browsable Workshop grids matching every other
  source's tab here: search, Genre and Miscellaneous filter chips (tap to include, tap again to
  exclude, matching Steam's own +/- filter chips), square thumbnails three across, load-more,
  one-click download. WEVideo shows Video results only and WEScene shows Scene results only — a
  hard lock, not a default, the same way MotionBgs's tab never shows AlphaCoders results. A new
  Settings > General > Steam Workshop > Safe Mode toggle (on by default) scopes every search to
  Age Rating "Everyone" and Category "Wallpaper" — no Mature/Questionable results, no Preset/Asset
  clutter — and can be turned off to lift both limits. Downloads still go through the same
  title/tags review step as before, including the scene-art picker when a Scene result bundles
  more than one candidate image.
- Steam Workshop Scene wallpapers are now imported instead of rejected: the real background
  artwork is extracted from the scene's own package (direct image decode, DXT1/3/5 texture
  decompression, or a frame grabbed from an embedded video) and set as a static image wallpaper,
  rather than discarding the download or falling back to the tiny preview thumbnail. When a scene
  bundles more than one plausible background image, the import review sheet shows a picker so you
  choose which one becomes the wallpaper instead of Wallwright silently guessing.
- Single-instance guard: a second launch of Wallwright now exits instead of running alongside the first.
- Low-power conditions auto-pause (thermal pressure and battery), modeled on Phosphene's PowerMonitor.
- Auto Trim for imported video wallpapers.
- A `WallwrightTests` unit test target with initial coverage.
- Real Liquid Glass window chrome across the app, with translucent-button tinting fixes.
- Wallpaper pinning: a right-click Pin/Unpin option, a pin badge on the library grid, and pinned
  wallpapers float to the top of the grid regardless of the active sort. Also available over the
  named-pipe command interface (`echo "pin" > /tmp/wallwright-$(id -u).pipe`).
- `PrivacyInfo.xcprivacy` privacy manifest declaring zero tracking and the app's actual
  UserDefaults/FileTimestamp API usage.
- A GitHub Actions CI workflow (build and test on push/PR to main).
- `PinningTests` and `ProcessRunnerTests` unit test suites.
- A time frame picker (Thirty Days/Three Months/Six Months/One Year) for Steam Workshop's "Most
  Popular" sort — a compact menu next to the search bar in the full browse tabs, a small picker
  row in the Link/Search popup. Sort itself stays locked to "Most Popular" always (see the Fixed
  entry above); this only controls the time window, defaulting to Six Months, same as Steam's own
  default. "Today"/"One Week" aren't offered — too narrow a window to turn up meaningfully
  different results, not worth the extra picker entries. "All Time" isn't offered either:
  confirmed live that it isn't actually a real, independently selectable combination with "Most
  Popular" on Steam's own site either — picking it there auto-switches to a different sort ("Top
  Rated All Time") entirely.
- `clearcache` command on the named-pipe interface (`echo "clearcache" > /tmp/wallwright-$(id
  -u).pipe`) — evicts the thumbnail cache on demand, the same eviction that already happens
  automatically when the library window closes, without needing to actually open/close it.
- Steam Workshop's browse grid now marks an item "Added" if it's already in your library, the same
  treatment every other browse source (MotionBgs, AlphaCoders, MoeWalls, UHDPaper, DesktopHut,
  Wallper) already gives a duplicate — Steam's own grid never had this and just silently showed
  "Download" again for something you'd already downloaded.

### Changed
- Replaced manual "Load More" buttons and pagination with continuous auto-load-on-scroll in browse tabs.
- Settings window: removed the OK/Cancel modal pattern (settings already autosave), reordered tabs to General → Performance → Hotkeys → About, and swapped the About tab icon to match.
- Library UI polish: single hover scale, playlist menu actions, HIG wording pass.
- Every popup now closes with Escape, not just the Command Palette.
- README rewritten with a real pitch, install instructions, and license/release badges.
- Simplified attribution to a single link to the upstream fork for contributors already credited
  there, keeping the separate LivePaper/Phosphene adapted-from credits as their own entries.
- About screen now shows license/privacy badges and repository/releases/issues links instead of
  just a contributor list.
- The application menu's Quit item moved to the bottom, after Hide/Hide Others, matching standard
  macOS ordering.

### Fixed
- The lock screen and screen saver silently falling back to Apple's default aerial on every single
  lock, regardless of how long it lasted. `WallpaperAgent` decides whether a choice supports the
  screen saver by matching its `Store/Index.plist` Configuration bytes against the descriptor
  Wallwright's own settings provider declares; an empty Configuration never matched, so the check
  silently failed every time. Fixed by writing the matching bytes instead.
- A looping, muted lock-screen video could keep the display from sleeping indefinitely while
  locked — `AVPlayer.preventsDisplaySleepDuringVideoPlayback` defaults to true and was never set on
  the lock-screen player, reopening the same class of bug a bounded assertion already fixed
  elsewhere in this same subsystem through a different path.
- DesktopHut browse tab returning zero results: the site reverted its thumbnail URL scheme back
  to its original `/images/...` path, which silently dropped every parsed item. Now matches both
  that path and the newer `/img/{WxH}/...` one it had switched to.
- Path traversal and other unsafe destination handling across all importers (video, image, package, YouTube).
- Multi-monitor sync bugs and reduced memory/CPU overhead.
- Duplicate-import and duplicate-download races; hardened window dragging; cut library-tab remount cost.
- A browse-tab disk I/O storm, leaked scratch downloads, and unhardened file monitors.
- Spotify's "other app audio" detection silencing all other apps; a related session leak.
- Display-resolution unit bugs, a 2-frame day/night flash, and misc UI gaps.
- Settings window reverting unsaved changes on reopen; Dock reopen not re-activating the window.
- A playlist deadlock; added a symmetric "Previous Wallpaper" fallback.
- Crop-dimension and coordinate-overflow bugs affecting `h264_videotoolbox` encoding.
- Multi-file drag-drop and an inverted sort direction.
- A grid-card layout regression from an earlier `scaleEffect` removal.
- Manual resume and status text not accounting for a stopped state.
- The video decoder not actually releasing under "Stop (free memory)" policies.
- The thumbnail cache not evicting when the main window closes.
- The clock overlay drifting off real minute boundaries.
- Data races in `InboxLinksStore` and `NtfyInboxTransport`'s SSE buffer.
- `AerialsInjector`'s health-check timer never firing, and its registration going stale after a macOS build change (forces a fresh registration now).
- Unsynchronized subprocess output races; a self-introduced edit race; main-thread-blocking imports.
- Stale-response races and off-main-thread library scans in browse tabs.
- A settings-slider disk-write storm and browse-grid over-rendering.
- A rectangular-strip rendering artifact after kill/relaunch.
- Hardened the video wallpaper pipeline: stable display IDs, codec detection, failure recovery.
- Double audio decode and a duplicate `WallpaperAgent` restart.
- The clock color popover not closing, and an unbounded sleep assertion.
- The audio player decoding while muted or at zero volume.
- Browse-tab search text not clearing consistently across tabs, and empty-state messaging
  wrongly blaming the hide feature for a plain empty or failed fetch.
- DesktopHut's markup selectors and two category URLs, which had drifted from the live site.
- The single-instance guard exiting before XCTest could attach when launched as a test host.
- The About window stacking a new instance on every click instead of reusing one, and showing a
  blank title.
- A settings sink that re-registered the login item on every app launch (not just an actual
  toggle), silently re-pointing it at whatever ephemeral path last launched the app, including a
  test run's temporary build location.
- Toggling pin on the wallpaper actually assigned to a screen only updated the library grid's
  copy, never the separate per-screen assignment dictionary, so a second toggle (e.g. via the
  pipe interface's "pin" command) kept reading back the same stale value instead of flipping it.
- The menu bar's translucent tint going stale for as long as any video wallpaper was active,
  showing whatever the last non-video wallpaper set (or macOS's own default gradient if none ever
  had been) instead of the actual video's colors. A video wallpaper never updated the system
  desktop-picture registration that drives this tint at all, to avoid an earlier conflict with
  the Aerials lock-screen/screensaver registration; now it's updated right after Aerials finishes
  its own registration instead of being skipped outright, so both stay correct.
- Every browse source's "Added" indicator could show a false positive: a wallpaper that already
  has its own precise source-ID match would also get folded into the title-based fallback match
  (meant only for legacy wallpapers downloaded before source-ID tracking existed), so two unrelated
  wallpapers that merely shared a common title (e.g. "Minecraft Sunset" appearing on several sites)
  falsely marked each other as already downloaded — including after the actual matching one had
  been deleted.
- A completed Steam Workshop import permanently duplicated the full download on disk: steamcmd's
  own Workshop cache copy was deliberately kept around (to skip re-downloading on a later
  re-import of the same item), on top of the copy Wallwright made in its own library — commonly
  50-500MB+ per item, wasted. Declining a review (Skip) now also fixed: it unconditionally deleted
  whatever was in `sourceDirectory`, which for a manually dragged-in folder is the user's own
  original file wherever they dragged it from, not a cache copy — it was deleting that file
  outright. Both are now scoped correctly: only ever deletes the download for a declined or
  committed Steam Workshop item, never for a manual drag-in.
- Safe Mode's "Everyone" age rating doesn't actually screen out suggestive anime/furry character
  art — Steam's own uploaders overwhelmingly tag that Genre "Girls" or "Guys" rather than "Anime",
  confirmed live against multiple real "Everyone"-rated items. Safe Mode now excludes Girls, Guys,
  and Memes unconditionally, and doesn't offer any of them as a choice at all in the Genre chip
  row (same as Age Rating/Category already aren't), rather than showing a togglable "- Girls" chip
  the user could tap back to neutral or "+". Game, Anime, Abstract, and Unspecified stay as plain,
  neutral, freely cyclable Genre chips, not defaulted to excluded by Safe Mode at all.
- Steam Workshop search silently switched sort order the moment you typed anything: an empty
  search sorted by "Most Popular", but typing a query switched to Steam's own text-relevance
  ranking instead, with no indication the sort had changed underneath you. Now always
  "Most Popular", search term or not — confirmed live that Steam's own endpoint accepts a search
  term alongside that sort just fine, still returning real, correctly-matching results, just
  popularity-ranked instead of by relevance.
- Video wallpapers' on-battery/screen-matched resolution cap was silently doing nothing: it relied
  on `AVPlayerItem.preferredMaximumResolution`, which Apple's own documentation confirms "only
  applies to HTTP Live Streaming assets" — every wallpaper here is a plain local file, so decode
  resolution was never actually being capped anywhere, battery or not. The only place this can
  really be enforced is at import: an oversized source (confirmed live against a real synthetic
  7680×4320 file) is now downscaled to 3840×2160 during the existing codec-compatibility transcode
  step, even when its codec was already fine and previously passed through completely untouched.
- The desktop video player kept actively decoding full-rate behind the opaque lock screen for as
  long as `LockScreenSync`'s own display-sleep-prevention assertion holds (up to 2 minutes on AC
  power) — the only existing pause trigger was real display sleep, which that assertion exists
  specifically to delay. Also likely running a second, redundant hardware decode session
  concurrently whenever the system's own lock-screen Aerial is active for the same video. Now
  pauses immediately on lock.
- Multi-monitor audio was actually audible on every screen simultaneously, not just wastefully
  decoded: each screen's independent audio player received the same global volume, so two
  displays showing the same audio-enabled wallpaper produced real phasing/echo. Only the
  "driving" screen's audio player ever gets a real item attached now; every other screen's stays
  empty — muting it after attaching wasn't enough to avoid the decode cost, same lesson already
  established elsewhere in this exact file for the video decoder itself (only
  `replaceCurrentItem(with: nil)` actually releases the underlying session, confirmed live via
  `footprint`).
- `ClockOverlay`'s refresh timer (every 1s with seconds shown, every minute otherwise) kept firing
  the whole time the display was asleep or the screen was locked, for a redraw nobody could see on
  a window that was invisible either way — a continuous CPU wakeup a plain `Timer` on `RunLoop.main`
  causes regardless of whether anything visible comes of each fire. Now pauses on sleep/lock and
  resumes on wake/unlock.
- `AerialsInjector`'s 5-minute health check forked `/usr/bin/pgrep` via `Process` to check whether
  WallpaperAgent was running; now reads the same answer from already-in-process `NSRunningApplication`
  state, no process spawning at all.
- `OtherAudioMonitor` polled every 2s (real CoreAudio work, occasionally an AppleScript round-trip
  to Spotify/Music) whenever its policy was active, even with the wallpaper's own volume muted to
  0 — nothing for that policy to protect at that point. Now also stops while muted.
- Deleting a wallpaper ("Delete Immediately") left its decoded thumbnail sitting in the in-memory
  thumbnail cache until the main window next closed or the process restarted — now evicted at the
  moment of deletion instead. Audited every other place a deleted wallpaper's identity could
  persist (Recent Wallpapers, per-screen assignment, playlist membership, pinning, the Steam
  Workshop cache) — all already correctly cleaned up at every existing delete path; only the
  thumbnail cache had a real gap.
- Steam Workshop search now defaults to requiring "Approved" (Steam's own curation signal — a
  human reviewer has looked at the item), independent of Safe Mode entirely. A real, visible
  Miscellaneous chip rather than a hidden, unconditional requirement — seeded into the included
  state by default so browsing starts curated, but freely cyclable to neutral or excluded for a
  specific search, same "override only lasts for the current visit" behavior the Genre chips
  already use. Pinned first in the combined Genre/Miscellaneous chip row alongside "Unspecified",
  rather than wherever alphabetical order would otherwise land them.
- Clicking Download on two different Steam Workshop browse-grid cards launched two `steamcmd`
  processes concurrently against the same cached login — steamcmd doesn't handle that cleanly, and
  the second one reliably failed with a "Download failed" error rather than queueing or completing
  normally. Confirmed live (2026-10-16). Downloads are now serialized app-wide: a second click
  while one is already in flight waits its turn instead of racing it.

### Performance
- Lock-screen video held onto 2-3x more decoder memory than it needed to: no forward-buffer cap
  (AVFoundation defaulted to its network-streaming heuristic), audio tracks decoded even though the
  lock screen is always muted, and extra preroll buffering on every loop restart. All three now
  match the desktop player's existing, already-proven settings.
- A couple of background timers (the fullscreen-detection safety net, the lock-screen self-heal
  re-assertion) and the lock-screen extension's own diagnostic logging moved off the critical path
  or onto a coalesced/background schedule, trading a little latency nobody notices for less
  uncoalesced wakeup and main-thread disk I/O.
- Lowered the thumbnail cache cap from 300MB to 64MB and added a cache count limit; right-sized thumbnail decoding.
- Moved disk I/O and image decoding off the main thread.
- Cached the clock overlay's `DateFormatter` instead of allocating one per draw.
- Trimmed video loop-restart overhead.
- Declared `NSSupportsAutomaticGraphicsSwitching` so dual-GPU Intel Macs aren't forced onto the
  discrete GPU just to render the wallpaper.
- The Library grid re-ran its full filter/sort pass over every installed wallpaper, and re-rendered
  every visible grid card, on UI changes that had nothing to do with the library's actual contents:
  every keystroke in the search box (ahead of its own 300ms debounce), both halves of the "Applied"
  toast shown on every wallpaper pick, selecting/hovering a card, and opening any settings sheet —
  because the grid observes the whole content view model object, which re-renders on any of its
  published changes, not just the ones the grid actually reads. The filtered/sorted list is now
  cached and only recomputed when something that could actually change it does (the library itself,
  the search text, a tag/audio/static filter, or the sort option) — real, repeated, avoidable CPU
  work for anyone with a sizable library actively typing in search or picking wallpapers from the
  grid.
- A Dynamic Desktop wallpaper's 5-minute frame-recheck timer kept firing through screen sleep and
  lock, the only long-running timer in the app that didn't already pause for that — now stops and
  resumes with the same screensDidSleep/Wake and screenDidLock/Unlock pairing every other timer here
  uses, re-checking the frame immediately on resume in case it should have changed while paused.

### Internal
- Centralized logging into `WWLog`, replacing 8 scattered `Logger` instances and 29 `print()` calls.
- Extracted `ProcessRunner.resolveBinary(named:)` and `AppResources`, removing duplicated binary-
  resolution code and several identical force-unwrapped bundle-resource lookups.
- Removed remaining unsafe `try!`/`as!` force-unwraps that could crash the app.

## [1.0.0] - 2026-08-08
Initial public release: live video wallpapers synced across desktop, lock screen, and screensaver,
a library manager, playlist rotation, a drag-anywhere clock overlay, and built-in browsers for
several free wallpaper sites.

[Unreleased]: https://github.com/anonyks/wallwright/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/anonyks/wallwright/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/anonyks/wallwright/releases/tag/v1.0.0
