---
name: nuvio-seasonal-sync
description: Sync current-season anime from the MAL Plan to Watch catalog into the Nuvio Library using canonical IMDb (tt...) + TVDB-enriched entries instead of un-enriched Kitsu/MAL entries. Use when the user asks to sync or add seasonal/current-quarter MAL anime to Nuvio.
---

## Goal

Add missing **current-season** anime from the user's `MAL Plan to Watch` catalog in Nuvio Web (`https://web.nuvio.tv/`) to their Nuvio Library using canonical, enriched series entries (`/details/series/tt...` with TVDB metadata and air schedules), avoiding un-enriched `mal:` / `kitsu:` fallbacks.

## Workflow

1. **Open Nuvio Web & Sign In**
   - Delegate browser interaction to the `browser` subagent and navigate to `https://web.nuvio.tv/`.
   - If not signed in, dismiss any preview disclaimer, open the sign-in form, and pause for the user to log in. Never enter credentials.

2. **Inventory MAL Plan to Watch & Library**
   - Read the `MAL Plan to Watch` catalog (Home / Discover, provided by AIOMetadata) and collect all titles and release years.
   - Read `https://web.nuvio.tv/library` across all sections (`Watching`, `Plan to Watch`, `Completed`).

3. **Filter to Current Season & Diff**
   - Determine the current anime season from the current date (Winter = Jan, Spring = Apr, Summer = Jul, Fall = Oct).
   - Verify exact premiere dates via web search for candidate current-year titles. Do not rely on `YYYY-` in MAL alone—it includes later seasons and TBA entries.
   - Cross-check against the existing Library by show identity, not just the `In library` badge (a show may already be in Library under its Japanese title, an alternate English title, or a `tt...` ID).
   - Gather alternate titles (English, Romaji, Japanese) for each missing current-season show.

4. **Search & Add Canonical Enriched Entries**
   - For each missing current-season show, search Nuvio under `Series Search • Series` trying English, Romaji, and Japanese titles in turn.
   - **Selection rules**:
     - Prefer canonical native IMDb IDs (`/details/series/tt...`) without `mal:` / `kitsu:` / `tvdb:` / `tmdb:` prefixes.
     - Verify `[Meta provided by TVDB]` (or equivalent enriched metadata) and a real episode **air schedule** (premiere date, runtime, cast/trailers).
     - Do **not** add un-enriched `mal:` / `kitsu:` entries (`[Meta provided by KITSU]`, placeholder `Unavailable` episodes, no air dates). If no enriched entry exists yet, skip it and report what was found.
     - For sequels (Season 2+) and remakes, match the exact series/year (do not confuse remakes with older adaptations) and confirm the new season is listed on that `tt...` entry.
   - Click `Add to library` and confirm the show appears in `/library` -> `Plan to Watch`.

5. **Report**
   - Summarize: added shows (title, `tt...` ID, metadata source, premiere date), already-present shows, excluded non-current-season shows, any skipped shows lacking enriched metadata, and any duplicates or `Completed` sequels worth noting.

## Known Nuvio Quirks

- **Removing duplicate `mal:` / `kitsu:` entries**: If Library contains both a `mal:`/`kitsu:` entry and a `tt...` entry for the same show, confirm with the user before deleting. Do **not** click `Remove from library` on the `mal:` details page if it resolves metadata to `tt...`—that can remove the `tt...` entry instead. Remove the duplicate card directly via the right-click context menu on `/library`, reload to confirm, and verify the `tt...` entry remains.
- **Sequels whose prior season is in `Completed`**: Nuvio has no manual list/status switcher; it categorizes shows automatically from episode watch state. If the existing `tt...` entry already lists the new season, leave it untouched in `Completed` to preserve prior watched history unless the user asks to reset it.
