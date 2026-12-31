# Search for iPhone

A small, fast, quiet web browser for the iPhone, by [Office Commun](https://officecommun.com). The Mac's [Search](https://github.com/driceroland/Search), rebuilt for a thumb.

> In development. Nothing is on the App Store yet.

---

## What it is

A page, edge to edge, and one pill at the bottom: where you are, and how many pages are open. There is no toolbar, no start page, no feed, no account. Everything else is a gesture on that pill.

It uses **WebKit**, the engine every iPhone already has. It is not a copy of the Mac app: nothing is shared between the two, by design. Each device is its own browser.

## How it works

- **Tap the pill** to type. An address takes you there, words search. It finishes addresses from your own history and sends nothing anywhere until you press Go.
- **Drag the pill sideways** to walk your tabs. The page follows your finger.
- **Swipe the pill up** for every tab: pinned pages as letters at the top, one line for each of the others. Swipe a line away to close it.
- **Hold the pill** for the rest: back and forward, reload, share, find on page, reading mode, ads on or off for the site, pin.
- **Ads and trackers are blocked before they load.** On by default, off per site if something breaks.
- **Private tabs** keep their own nonpersistent cookie store and are not saved by Search. Web extensions are disabled in private tabs by default; explicitly allow a trusted extension under Extensions → Manage → Allow in Private Tabs (the extension may retain its own data).

## What it doesn't do

On purpose: no sync, no account, no cloud, no AI, no telemetry, no analytics, no crash reports. Your tabs and history are small files on your iPhone and nowhere else. The only things that leave it are the pages you ask for.

## Building

Open `Search.xcodeproj` in Xcode 26 or later and run the `Search` scheme. iOS 18 or later.

## License

[MIT](LICENSE). © 2026 Office Commun.

### Search sideload additions

- Download Center in Settings: individual progress, Quick Look, share/export, and history with local files retained when history is cleared. Retry and resume depend on WebKit/source support during the current launch. Private-session rows and request details are never stored in history.
- Hold a link to open in a focused new tab or in the background. Hold a main-frame image to save, copy, share or search it with Google Lens. Google receives the selected pixels or explicitly chosen public image address only after confirmation. Direct Lens routes may change; manual upload via Google Images is available as a fallback.
- Extensions: runtime status, background check, current-page permission diagnostics, and controlled fixture tests. Safari/Chrome packages are not universally compatible; a loaded extension does not prove all features work.

### Sideload refinement pass

- Individual saved website permissions can be removed without clearing all the others; reload the current tab or all open tabs after changing extension settings.
- Download-only tabs remain available while WebKit transfers the file. Pausing without resumable data reports an interruption and an explicit Restart action, rather than pretending to resume. A failed staged save can be discarded without deleting completed files.
- Image actions validate the held image is still connected to the original document; consumed or stale selections cannot silently refetch their previous URL.

### Performance and compatibility pass

- Address observers are owned by each tab and cancelled when it closes; re-preparing a tab cannot accumulate subscriptions. Snapshot disk writes are serialized so closed-tab deletion cannot be overtaken by old writes.
- Explicitly allow or revoke supported optional API permissions in Extensions → Manage → Optional Permissions. Broad APIs require All Requested Sites; optional host permissions, desktop-only capabilities, and private-tab access are separate. A new extension revision clears approvals.
- Simulator smoke tests measure repeated local page navigation with no extension and a local blocker, plus tab switching and observer lifecycle. These are local simulator baselines, not claims of faster network speeds or device rendering.
