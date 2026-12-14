# Anime-Planet import

## Anime

Available in Companion 1.1.1. In **Anime → tools (⋮) → Import & export → Import backup**,
choose your Anime-Planet **anime** JSON export (plain `.json` or gzipped `.gz`).
Review the preview, then choose Merge or Replace. Imports stay entirely in Anime.
The complete export from Companion remains Anime Companion JSON; no universal format was added.

| Anime-Planet field | Anime Companion |
| --- | --- |
| `name` | Title; stable import ID based on normalized title |
| `eps` | Episodes watched; also the episode total for Watched titles |
| `status` | Watched → Completed; Watching → Watching; Want to watch → Plan to watch; Stalled → On hold; Dropped → Dropped; Won't watch → Won't watch |
| `rating` | Five-star score, preserving half stars |
| `times` | Rewatches = max(watch count − 1, 0) |
| `started`, `completed` | Start/finish dates, retaining year/month/day precision; unknown dates stay unknown. Times with an offset are converted to the local day. Planned and Won't watch titles get no dates. Finish dates are only kept for Watched titles, or Watching titles seen before |
| `export.date` | Last-updated time, so progress made in Companion after the export is kept when merging |

The standard export does not provide format or runtime. New imports use **Unspecified** format
and unknown runtime, and only Watched titles have an episode total; you can fill these in with
Edit title. No dated viewing history is created.
When merging a matching title, existing format, runtime, notes, tags and dated progress history
are kept. Episodes are never converted into movie minutes. A unique title match can connect an
AP record to an existing anime; ambiguous names remain separate for review in the preview.

Merging the same list again also adds missing totals and corrects dates on copies imported by
older versions, as long as they have not been edited since. Ratings and rewatches are not changed.

Malformed, duplicate, empty/untyped, manga and mixed lists are rejected before any changes.
Imports are limited to 100 MB after decompression and 100,000 entries. Merge/Replace retains the
existing pre-import snapshot and trash recovery behavior. Replace uses only the file's data.

The supported field names follow the retained Manga Companion importer and the anime-specific
mapping in [anitransfer's converter](https://github.com/wolfborg/anitransfer/blob/master/anitransfer.py#L678-L715).
The fixture in `test/anime/fixtures/anime-planet-anime.json` is synthetic and covers all six statuses,
dates, numeric/string fields, null values and half stars. Unit/widget tests cover parsing, compression
limits, type rejection, save/reload, merge/recovery and editing without rounding imported ratings.
The Android integration check reads a fixture file on-device, opens the import preview, merges it
and verifies the saved data after reopening the store.

## Manga

Use **Manga → tools (⋮) → Import & export → Import backup** with the **manga** JSON export.

- `ch` and `vol` are both kept. Titles with volumes but no chapters are tracked by volume, including
  the + and − buttons and the Reading widget. Change this with **Track progress by** in Edit manga.
  Volumes are not added to chapter history.
- For Read titles, the chapters and volumes read are also used as the totals.
- Ratings keep their half stars.
- Times with an offset keep the exact moment. Planned titles get no start date.
- Unfinished titles use `export.date` as their last-updated time, so later progress is kept.
- Merging the same list again fills in volumes and half stars lost by older versions. A title is
  only repaired if it has the older importer's added date, its shelf, chapter and rounded rating
  still match, and no reading has been logged. Each title is repaired once.
