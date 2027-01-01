# Changelog

All notable changes to the Lyrion Radio Browser plugin are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [v0.4.1] - 2027-01-01

- Added a **Stream quality** setting: Best (default), Medium or Low. When the directory lists the same station at several bitrates, station lists now show only the one that matches the setting.

## [v0.4.0] - 2027-01-01

- Fixed **Recently Played** always being empty since v0.3.6. Stations saved by those versions are repaired the first time the list is opened.
- Fixed station lists failing to load when a station's icon address contains non-Latin characters ([#17](https://github.com/hjelev/lyr-radio-browser/issues/17)).
- Tapping a station on touch-to-play clients now plays just that station instead of queueing the whole list.
- Opening a large station list no longer writes one cache entry per station, which could stall the server on slow storage.
- Country and tag lists are no longer cut short when the station count is out of date, for example after changing **Hide broken stations**.
- The local stations menu now shows the full country name instead of its two-letter code.
- If a Radio Browser server fails, the plugin now switches to another one instead of failing until Lyrion is restarted.
- Country detection no longer sends Lyrion's identification headers, which can include a server ID, to the third-party fallback services.
- Documentation site: the station dial now recovers when a station fails while you tune to another, and notices when a stream ends.
- The release workflow publishes the plugin zip before updating `repo.xml`.
- Redesigned the [documentation site](https://masoko.net/lyr-radio-browser/) with a live station dial, a plugin screenshot and a settings reference.
- Brought the README and this changelog up to date with the released versions.

## [v0.3.10] - 2026-10-17

- Country detection now sends Lyrion's standard plugin-identification headers. Contributed by [michaelherger](https://github.com/michaelherger) in [#15](https://github.com/hjelev/lyr-radio-browser/pull/15).

## [v0.3.9] - 2026-07-16

- Updated the plugin icon, now available as an SVG.

## [v0.3.8] - 2026-07-12

- Fixed the elapsed-time display showing an absurd value (~495 000 hours, the Unix epoch) on playing stations: the station bitrate was passed to LMS in bps where kbps is expected (LMS multiplies by 1000 itself), and stations with an unknown bitrate got none at all — which sent LMS's elapsed-time estimation down a broken fallback path on live radio. The bitrate is now always passed in kbps, defaulting to 128 when Radio Browser doesn't report one.

## [v0.3.7] - 2026-07-12

- Fixed a regression in v0.3.6 that broke playback of every station: the direct stream URL was tagged with a `#rb-<uuid>` fragment to recover the uuid for click tracking, but LMS parses the connection host straight out of the full URL including the fragment, so every stream failed to open. The uuid is now recovered from a `stream URL -> uuid` cache entry recorded when the station was listed, leaving the play URL untouched.

## [v0.3.6] - 2026-07-12

- Fixed the elapsed-time display getting stuck at "0:01 / 0:01" and bitrate/codec info never showing while a station played: stations were streamed through Radio Browser's `/m3u/url/<uuid>` click-tracking redirect, whose M3U always reports a bogus 1-second track duration. Stations now stream directly from their own URL (click tracking is preserved via a background `/json/url/<uuid>` call once playback starts).

## [v0.3.5] - 2026-07-09

- Opening a large station list no longer stalls the server on slow storage: details for Recently Played are now looked up when a station is played, not saved for every station in the list.

## [v0.3.4] - 2026-07-09

- Huge station lists (tags/countries with thousands of stations) now load much faster: when the station count is known, pages are fetched concurrently (4 at a time) instead of one after another, cutting a 5 000-station fetch from ~10 round-trips to ~3.
- Failed or slow fetches no longer end in an empty list: whatever was retrieved is shown (flagged as a partial result), a failed first page is retried once, and search falls back to a smaller retry request before giving up.

## [v0.3.3] - 2026-07-09

- Long station lists (search, tags, countries) are now fetched in pages of 500, so a slow connection shows partial results instead of timing out.

## [v0.3.2] - 2026-07-09

- Stations found by search, tag or country are now sorted alphabetically. Top Stations and Local Stations keep their popularity order.

## [v0.3.1] - 2026-07-09

- Repackaged release with no functional changes.

## [v0.3.0] - 2026-07-09

- Added a **Menu location** setting to show the plugin under **Radio** or **Apps** (takes effect after a server restart).

## [v0.2.12] - 2026-06-17

- The User-Agent sent to Radio Browser now includes the plugin version and project address, as the API maintainers ask.

## [v0.2.11] - 2026-06-17

- Fixed Most Played by limiting the Top charts to 100 stations, and added a `topResults` setting to change that limit.

## [v0.2.10] - 2026-06-17

- Choosing an API mirror no longer blocks the server at startup; `Net::DNS` is no longer used.
- Country detection now tries the Lyrion community service first.
- Plugin is now listed in the official Lyrion plugin library — install directly from **Settings → Plugins** with no custom repository URL. Docs updated accordingly.

## [v0.2.9] - 2026-06-15

- Recently Played now renders as large artwork tiles instead of a list: the Clear action carries an icon so grid-capable skins keep the tile layout.

## [v0.2.6] - 2026-06-15

- Added a **Recently Played** section that remembers the stations you actually play (most recent first, duplicates moved to the top) and persists across server restarts.
- Added a `recentCount` setting (default 100, range 1–1000) controlling how many stations are remembered, plus a **Clear recently played** action in the list.
- Plays are captured by observing playlist commands, leaving the proven `/m3u/url/<uuid>` playback path (and community click tracking) unchanged.
- README: plugin logo is now inline with the title and slightly smaller.

## [v0.2.5] - 2026-06-14

- Fixed tags with special characters (accented letters, Spanish titles, etc.) returning no stations — `_uri()` now produces correct UTF-8 percent-encoding.

## [v0.2.4] - 2026-06-14

- Added `maxTags` setting (default 1000, range 1–10 000) to control how many tags appear in the Tags browse list, replacing the previous hard-coded 200-tag cap.

## [v0.2.3] - 2026-06-14

- Added **Tags** section with a search input at the top to filter the full ~11 000-tag index.
- Added **Hide Broken Stations** toggle to the settings page.

## [v0.2.0] - 2026-06-14

- Improved settings page layout and labels.

## [v0.1.9] - 2026-06-14

- Added `maxResults` (max stations per list) and `cacheTTL` (cache lifetime in minutes) settings.

## [v0.1.7] - 2026-06-14

- Removed the previous 100-station cap; lists now respect the configurable `maxResults` setting.

## [v0.1.6] - 2026-06-14

- Added **Local Stations** section showing the most-voted stations for the detected (or manually set) country.
- Added station favicon support.

## [v0.1.5] - 2026-06-14

- Station rows now show bitrate · codec · country on the second line, with favicons as artwork.

## [v0.1.3] - 2026-06-14

- Fixed stations appearing as non-playable folders instead of directly playable audio items.

## [v0.1.0] - 2026-06-14

- Initial release: Search, Top Stations, By Tag/Genre, and By Country menus under the native LMS Radio menu.
- DNS round-robin mirror selection, mandatory User-Agent, click-tracking playback, and 24-hour tag/country list caching.

[Unreleased]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.10...HEAD
[v0.3.10]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.9...v0.3.10
[v0.3.9]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.8...v0.3.9
[v0.3.8]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.7...v0.3.8
[v0.3.7]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.6...v0.3.7
[v0.3.6]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.5...v0.3.6
[v0.3.5]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.4...v0.3.5
[v0.3.4]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.3...v0.3.4
[v0.3.3]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.2...v0.3.3
[v0.3.2]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.1...v0.3.2
[v0.3.1]: https://github.com/hjelev/lyr-radio-browser/compare/v0.3.0...v0.3.1
[v0.3.0]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.12...v0.3.0
[v0.2.12]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.11...v0.2.12
[v0.2.11]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.10...v0.2.11
[v0.2.10]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.9...v0.2.10
[v0.2.9]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.8...v0.2.9
[v0.2.6]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.5...v0.2.6
[v0.2.5]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.4...v0.2.5
[v0.2.4]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.3...v0.2.4
[v0.2.3]: https://github.com/hjelev/lyr-radio-browser/compare/v0.2.2...v0.2.3
[v0.2.0]: https://github.com/hjelev/lyr-radio-browser/compare/v0.1.9...v0.2.0
[v0.1.9]: https://github.com/hjelev/lyr-radio-browser/compare/v0.1.8...v0.1.9
[v0.1.7]: https://github.com/hjelev/lyr-radio-browser/compare/v0.1.6...v0.1.7
[v0.1.6]: https://github.com/hjelev/lyr-radio-browser/compare/v0.1.5...v0.1.6
[v0.1.5]: https://github.com/hjelev/lyr-radio-browser/compare/v0.1.4...v0.1.5
[v0.1.3]: https://github.com/hjelev/lyr-radio-browser/compare/v0.1.2...v0.1.3
[v0.1.0]: https://github.com/hjelev/lyr-radio-browser/releases/tag/v0.1.0
