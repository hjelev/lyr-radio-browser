<h1><img src="docs/images/logo.png" alt="Lyrion Radio Browser logo" width="100" valign="middle"> Lyrion Radio Browser Plugin</h1>

Browse and play internet radio stations from the community-driven
[Radio Browser](https://www.radio-browser.info/) directory
(`api.radio-browser.info`) directly inside
[Lyrion Music Server](https://lyrion.org/) (formerly Logitech Media Server / LMS).

Choose from more than 90,000 stations, with 12,000 tags and over 200 countries to
browse.

**[Documentation and live demo](https://masoko.net/lyr-radio-browser/)**

![The Most Voted list in Lyrion's Material skin](docs/images/most-voted.webp)

---

## Features

- **Local Stations:** the most voted stations in your country, detected
  automatically or set by hand.
- **Recently Played:** the last stations you played, newest first. The list
  survives restarts.
- **Search** for stations by name.
- **Top Stations:** Most Voted and Most Played, worldwide and for your country.
- **Tags:** browse genres and topics, or search all tags.
- **By Country:** every country that has stations.
- **Station details:** bitrate, codec and country on each station, with its icon
  as artwork.

---

## Requirements

- Lyrion Music Server **8.0** or newer.
- Network access to `api.radio-browser.info`.

---

## Installation

### Recommended: install from the plugin library (one-click + auto-updates)

Radio Browser is part of the **official [Lyrion](https://lyrion.org/) plugin
library**, so it installs straight from the LMS Plugins screen — no repository
URL needed.

1. Open the LMS web UI and go to **Settings → Plugins**.
2. Find **Radio Browser** in the plugin list, tick its checkbox and click
   **Apply**.
3. **Restart Lyrion Music Server** when prompted.
4. Open the web UI → **Radio**. You should see **Radio Browser** listed.

> When a new version is published, LMS shows an update next to the plugin —
> no manual download needed.

### Alternative: manual install

1. Download the latest `RadioBrowser-<version>.zip` from the
   [Releases page](https://github.com/hjelev/lyr-radio-browser/releases)
   (or zip the `RadioBrowser/` folder yourself).
2. Locate your LMS **Plugins** directory (check **Settings → Plugins** in the web
   UI for the exact path):
   - **Linux (package):** `/var/lib/squeezeboxserver/Plugins/` or
     `/usr/share/squeezeboxserver/Plugins/`
   - **macOS:** `~/Library/Application Support/Squeezebox/Plugins/`
   - **Windows:** `C:\ProgramData\Squeezebox\Plugins\`
3. Extract so the folder lands as `Plugins/RadioBrowser/` (containing
   `Plugin.pm`, `install.xml` and `strings.txt`).
4. **Restart Lyrion Music Server.**
5. Open the web UI → **Radio**. You should see **Radio Browser** listed.

> The directory **must** be named `RadioBrowser` so it matches the Perl package
> path `Plugins::RadioBrowser::Plugin` declared in `install.xml`.

---

## Usage

Open **Radio → Radio Browser** on any player or in the web UI:

| Menu             | What it does                                                          |
|------------------|-----------------------------------------------------------------------|
| Local Stations   | Most voted stations in your country.                                  |
| Recently Played  | The last stations you played, newest first; includes a Clear action.  |
| Search Stations  | Type a name; results are alphabetical.                                |
| Top Stations     | Most Voted and Most Played, worldwide and for your country.           |
| Tags             | Most popular tags first, with Search Tags to look through all of them.|
| By Country       | All countries with their station counts.                              |

Select a station to play it. Each play is counted in the Radio Browser directory
in the background, so its popularity stats stay accurate.

---

## Settings

Open the Radio Browser settings page in the web UI.

| Setting                        | Default | Notes                                                    |
|--------------------------------|---------|----------------------------------------------------------|
| Country override               | empty   | Two-letter code (US, DE, BG). Empty detects it.          |
| Stream quality                 | Best    | Best, Medium (near 128 kbps) or Low, if a station has several bitrates. |
| Maximum stations per list      | 5000    | Applies to Search, Tags and By Country.                  |
| Maximum stations in Top charts | 100     | Large values can load slowly or fail.                    |
| Maximum tags in list           | 1000    | Tags shown without searching.                            |
| Recently played count          | 100     | 1 to 1000.                                               |
| Cache lifetime (minutes)       | 60      | How long station lists are kept before refetching.       |
| Hide broken stations           | on      | Hides stations that failed the directory's latest check. |
| Menu location                  | Radio   | Radio or Apps. Needs a server restart.                   |

---

## How it respects the Radio Browser API

The plugin follows the [API usage guidelines](https://api.radio-browser.info/)
strictly:

1. **No hardcoded mirror.** At startup it looks up
   `all.api.radio-browser.info` without blocking the server, picks a mirror at
   random and reverse-resolves it to its hostname. If that fails it uses
   `https://all.api.radio-browser.info`.
2. **Descriptive User-Agent.** Directory requests send
   `lyr-radio-browser/<version> (https://github.com/hjelev/lyr-radio-browser)`.
3. **UUIDs only.** Stations are identified solely by `stationuuid`.
4. **Click tracking.** Each station's playable URL is the station's own
   stream address, used unmodified, not Radio Browser's `/m3u/url/<uuid>`
   click-tracking redirect - that endpoint's M3U always reports a bogus
   1-second duration, which made Now Playing show a perpetual "0:01 / 0:01".
   The station uuid is recovered at play time from a `stream URL -> uuid`
   cache entry recorded when the station was listed, and the click is
   registered with a background `/json/url/<uuid>` call once playback starts.

Tag and country lists are cached for 24 hours, and station lists for an hour by
default, to reduce load on the directory.

---

## Architecture

```
RadioBrowser/
├── install.xml   # Plugin metadata read by LMS at startup (menu=radios, icon)
├── Plugin.pm     # Core module (extends Slim::Plugin::OPMLBased)
├── Settings.pm   # Settings page
├── strings.txt   # Localized UI label tokens
└── HTML/EN/plugins/RadioBrowser/
    ├── settings/basic.html   # Settings template
    └── html/images/          # Menu icons
```

The plugin appears under **Radio** by default, or under **Apps** if the
`menuLocation` setting says so. `initPlugin` reads it once at startup.

`Plugin.pm` is built on `Slim::Plugin::OPMLBased`, so LMS renders the menu
hierarchy natively. All HTTP is non-blocking via
`Slim::Networking::SimpleAsyncHTTP` and JSON is decoded with `JSON::XS` inside
`eval` blocks for robust error handling. Failed requests degrade gracefully to a
single "Unable to load" item rather than hanging the UI.

Key subroutines:

| Sub                  | Role                                                       |
|----------------------|------------------------------------------------------------|
| `initPlugin`         | Resolves the mirror and registers under the Radio menu.    |
| `_resolveBaseUrlAsync` | Non-blocking DNS round-robin with fallback.              |
| `_apiGet`            | Central async GET + safe JSON decode.                      |
| `handleFeed`         | Builds the top-level menu.                                 |
| `searchStations`     | Name search.                                               |
| `topStations`        | Top voted / clicked.                                       |
| `listTags` / `searchTags` / `stationsByTag` | Tag list, tag search and drill-down. |
| `listCountries` / `stationsByCountry` | Country list and drill-down.              |
| `recentStations` / `recordRecent` | Recently Played list (rendered / updated on each play). |
| `_onPlaylistCmd`     | Captures plays for Recently Played and pings the click counter. |
| `_stationsRequestPaged` | Fetches long station lists in pages, up to 4 at a time. |
| `_maybeDetectCountry` | Finds the server's country for Local Stations.            |
| `_stationsToOpml`    | Converts API stations into playable OPML audio items (direct, unmodified stream URL; caches a uuid lookup entry for it). |

---

## Troubleshooting

- **Plugin doesn't appear under Radio:** confirm the folder is named exactly
  `RadioBrowser` and that LMS was restarted. Check **Settings → Plugins**.
  If **Menu location** is set to Apps, look there.
- **Menus show "Unable to load":** verify the server can reach
  `api.radio-browser.info`; enable the `plugin.radiobrowser` log category under
  **Settings → Advanced → Logging** for details.
- **A station won't play:** the directory entry may be stale or geo-blocked; try
  another station. Stations that failed the directory's latest check are hidden
  by default.
- **Local Stations is missing or shows the wrong country:** set your two-letter
  code in **Country override**.

---

## Releasing (maintainers)

Distribution is driven by [`repo.xml`](repo.xml) — the repository manifest LMS
reads. Releases are **fully automated** by GitHub Actions
([`.github/workflows/release.yml`](.github/workflows/release.yml)).

To publish a new version:

1. Move the `Unreleased` entries in `CHANGELOG.md` under the new version.
2. Tag and push:

   ```bash
   git tag v0.3.11
   git push origin v0.3.11
   ```

The workflow then:

- syncs the version into `RadioBrowser/install.xml` and the User-Agent,
- regenerates `docs/index.html` from `docs/index.html.example` (edit the
  `.example` file, never `index.html`),
- builds `RadioBrowser-<version>.zip` via [`build.sh`](build.sh),
- creates a GitHub Release tagged `v<version>` with the zip attached,
- regenerates `repo.xml` from `repo.xml.example` with the release URL and
  the zip's **SHA1**, and commits it back to `master`.

The official Lyrion plugin library tracks `repo.xml` on `master`, so LMS picks up
the new version automatically once the workflow finishes. You can also trigger it
manually from the **Actions** tab (*Release plugin → Run workflow*).

> Building locally: run `./build.sh` to produce `dist/RadioBrowser-<version>.zip`
> and print its SHA1 — handy for testing, but not required for a release.

LMS verifies the downloaded zip against `<sha>`, so the checksum **must** match
the exact asset referenced by `<url>` — the pipeline guarantees this.

## License & credits

Station data is provided by the volunteer-run
[Radio Browser](https://www.radio-browser.info/) project — please consider
contributing or donating to them.

See [CHANGELOG.md](CHANGELOG.md) for release history.
