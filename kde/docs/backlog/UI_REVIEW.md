# kwe-manager UI review and plan (2026-12-29)

- Scope: `apps/kwe-manager/qml/` (Installed, Workshop, Playlists panel,
  Settings, LED sync, Lighting).
- Aim: KDE-native (Kirigami, system theme) informed by Apple's principles
  (clarity, deference, one primary action, hierarchy through space).
- Method: `ui-review` skill (`~/.claude/skills/ui-review/`).
  - Source: every QML file in scope, read in full.
  - Running app: offscreen snapshots (`--screenshot`, `--start-page`) of all
    five pages in the maintainer's scheme (IridescentLightly4), Breeze Light,
    Breeze Dark, and 140 % text (`QT_FONT_DPI=134`). Contrast measured from
    the snapshots.
  - Not done: keyboard walk-through, screen reader, minimum window size,
    right-to-left. Findings that depend on those are marked *(inferred)*.
- Severity: Blocker (a core task impossible for some users), Major (core task
  harder, or a clear WCAG AA failure), Minor, Polish.
- Basis abbreviations: WCAG = WCAG 2.2; N# = Nielsen heuristic; HIG = KDE
  HIG; UXD = `docs/UX_DESIGN.md`; Apple = Apple HIG principle.

## Summary

- The base is sound: Kirigami components, theme tokens with no literal
  colours, fonts or durations, accessible names on nearly every control,
  status never shown by colour alone, a designed state for every daemon
  condition.
- The problems are structure and focus, not styling:
  - Keyboard: both grids and the Lighting canvas have no usable focus model.
  - The details pane, and so Apply, disappears in a narrow or large-text
    window.
  - The Installed page carries the playlist UI, three permanent notices and
    an 11-control toolbar above the artwork.
  - The details pane has no primary action; Apply looks like seven others.
  - Hover fill on cards makes the title unreadable outside Breeze Light.
  - Settings is full-width prose with one spacing value.
  - Wording leaks daemon terms and nothing is translatable in practice.

## Findings

IDs: X cross-cutting, G gallery/card/details, W Workshop browse, P playlist
panel, S Settings and LED sync, L Lighting.

### Accessibility

- **G1 Blocker (inferred threshold)** `GalleryPage.qml:582-583`
  - Details pane hidden below 48 grid units of window width (about 864 px at
    default text, about 1200 px at 140 %). Minimum window is 760 px. Apply,
    Reset, Preview and Unsubscribe exist nowhere else.
  - Fix: when narrow, open details as a pushed page or overlay sheet.
  - Basis: WCAG 1.4.10, 1.4.4; UXD "responsive master/detail".
- **G2 Major** `WallpaperCard.qml:73-75` (measured)
  - Hovered card fills with `hoverColor` while text stays `textColor`:
    1.15:1 in IridescentLightly4, 2.43:1 in Breeze Dark. Title and status
    vanish.
  - Fix: tint (`ColorUtils.tintWithAlpha(backgroundColor, hoverColor, 0.15)`)
    or `AbstractCard`'s hover treatment.
  - Basis: WCAG 1.4.3.
- **G3 Major (inferred)** `GalleryPage.qml:539-549`, `WallpaperCard.qml:48-53,157`;
  **W1** `WorkshopBrowsePage.qml:252-253`, `RemoteItemCard.qml:36`
  - Grid is a Tab stop with an invisible current item and no Enter/Space;
    every card and star is also a Tab stop (about 230 presses to cross the
    library).
  - Fix: grid is the one Tab stop; arrows move a visible current item; Enter
    and Space activate; star reachable by key or context menu.
  - Basis: WCAG 2.1.1, 2.4.3, 2.4.7; UXD "predictable focus order".
- **L1 Major** `LightingPage.qml:1447-1487`, `PlacementItem.qml:96-103,320-343`
  - A placement can only be picked on the canvas by mouse; no key cycles or
    clears the selection; the item has a Button role with no press action.
  - Fix: Tab/Shift+Tab (or Page Up/Down) cycles placements on the focused
    canvas, Esc clears; `Accessible.onPressAction` and `Accessible.selected`.
  - Basis: WCAG 2.1.1, 4.1.2; UXD "full operation with keyboard only".
- **L2 Major (inferred)** `LightingPage.qml:1604-1616,1689,1805`
  - Device list does not scroll a row into view when it gains focus by Tab.
  - Fix: call `reveal()` on `activeFocus`; longer term a sectioned `ListView`.
  - Basis: WCAG 2.4.7, 2.4.11.
- **P1 Major (inferred)** `PlaylistPanel.qml:27-29,138,193-211`
  - `reload()` replaces the model array after each Move, rebuilding rows and
    dropping focus from the Move button.
  - Fix: real model with `move()`, or restore focus; Alt+Up/Down on rows.
  - Basis: WCAG 2.4.3; UXD "keyboard Move up/down".
- **X1 Minor** hover-only tooltips, 17 sites (`ToolTip.visible: hovered`)
  - Keyboard users never see them. Three hold information shown nowhere
    else (`LedSyncSection.qml:347,358,369`); so does the reason Identify is
    disabled (`LightingPage.qml:1204-1213,1301-1310`), and a disabled
    control gets no hover at all.
  - Fix: `hovered || visualFocus`; move explanations into visible help lines.
  - Basis: WCAG 1.4.13; HIG tooltips; N#1.
- **X2 Minor** secondary text by ad hoc `opacity` (0.55 to 0.85, about 35 sites)
  - Measured in the maintainer's scheme: 3.4 to 4.0:1 ("Showing 116",
    Settings help text, channel subtitles, the playlist note). 0.6 fails on
    Breeze Light (3.94:1). On a selected Lighting row it is about 1.9:1 on
    Breeze (`LightingPage.qml:1730-1731,1840-1841`).
  - Fix: one `SecondaryLabel` (small font, full text colour); no opacity on
    highlighted rows.
  - Basis: WCAG 1.4.3.
- **X3 Minor** no status announcements anywhere (`Accessible.announce` unused)
  - Subscribe finished, results arrived, apply result, LED state changes.
  - Basis: WCAG 4.1.3; UXD "screen-reader announcements".
- **G4 Minor** `Main.qml:193-213`, `WallpaperDetail.qml:638-645`
  - Dialogs do not focus their text field on open (inferred).
- **G5 Minor** `WallpaperCard.qml:76-82`: focus ring and "in playlist"
  border are the same colour and width; focus wins, so a focused member
  looks unfocused.
- **G6 Minor** `WallpaperCard.qml:66-68,206-215`: range selection is
  Shift-click only.
- **G7 Minor** `WallpaperCard.qml:58`, `WallpaperDetail.qml:215`,
  `WallpaperSelection.qml:41`: raw `kind` enum in accessible names and
  subtitles; download state and issue count missing from the card's name.
- **W2 Minor (inferred)** `WorkshopBrowsePage.qml:426-439`: Subscribe and
  Unsubscribe swap by `visible`; focus is lost when the state flips.
- **W3 Minor (inferred)** `RemoteItemCard.qml:138-139`: "Subscribed" in
  `positiveTextColor` is about 2.5:1 on Breeze Light.
- **L3 Minor** `PlacementItem.qml:346-361,63`: resize handle about 21 px;
  on a tiny placement it covers the item so it cannot be dragged.
- **L4 Minor (inferred)** `LightingPage.qml:1489-1506`, `PlacementItem.qml:114-159`:
  focus ring hidden under the preview image; LED dots and outlines drawn
  straight over wallpaper art. Snapshot: dark-blue zones on a dark image in
  the maintainer's scheme are hard to see.
- **L5 Minor** `LightingPage.qml:1895,1287,824`; `PlaylistPanel.qml:103-108`:
  accessible name does not contain the visible label (WCAG 2.5.3).
- **L6 Minor** `LightingPage.qml:143-151`: focus forced onto the hidden
  canvas when a placeholder is showing.
- **Polish**: decorative icons not ignored and previews unnamed
  (`WallpaperDetail.qml:197-204`, `WorkshopBrowsePage.qml:170-175,350-368`);
  selected rows not exposed as selected (`LightingPage.qml:1689-1699`).

### Usability

- **W4 Major** `WorkshopBrowsePage.qml:433-439` (verified)
  - Unsubscribe in the Browse sheet runs at once; the same action in the
    details pane confirms because Steam deletes the files.
  - Fix: route through `UnsubscribeDialog`.
  - Basis: N#4, N#5.
- **G8 Major** `WallpaperDetail.qml:303-631`
  - Up to eight full-width buttons of equal weight; Apply sits below three
    pickers and its result appears below Report and Reset.
  - Fix: preview, title, compatibility, display picker with a highlighted
    Apply and its result directly beneath; scaling and frame rate in one
    form; Preview and Add to Playlist secondary; Report, Open in Steam,
    Reset, Unsubscribe in an overflow menu or quiet footer, Unsubscribe
    marked destructive.
  - Basis: Apple one primary action; UXD "primary Apply with target next to it".
- **G9 Major** `GalleryPage.qml:110-226` (snapshot)
  - One row holds search, three unlabelled combos, New playlist, a count,
    Edit playlist, a cycling filter, Favorites, Rescan, Safe mode. At 140 %
    text the search field shrinks to "Sear…". No overflow.
  - Fix: keep search, type, sort, Favorites; Rescan and Safe mode to page
    actions (overflow); playlist controls leave the toolbar (see D1);
    `Kirigami.ActionToolBar`.
  - Basis: Hick; N#8; HIG page actions.
- **G10 Major** `GalleryPage.qml:273-483` (snapshot)
  - About 290 px of playlist panel, a permanent "Applying wallpapers is
    available…" notice and a stats row sit above the artwork; the same
    stack is repeated on Workshop → Subscribed.
  - "Playlist display assignment arrives in a later milestone"
    (`GalleryPage.qml:403`) is a developer note.
  - Fix: delete both notices; collapse playlist settings unless editing;
    banners for actionable state only.
  - Basis: Apple deference; N#8; HIG status.
- **G11 Major** `WallpaperSelection.qml:35-43`, `WallpaperDetail.qml:414-432` (snapshot)
  - Every card says "Renderer-dependent" beside an info icon; the only
    applyable state reads as a warning. Other labels and disabled-Apply
    reasons are daemon terms ("not marked renderer-dependent",
    "Enumerating display outputs…").
  - Fix: map to UXD's vocabulary (Compatible / Expected to work / Partial /
    Incompatible / Quarantined / Unknown); show a badge only when it is not
    the normal case.
  - Basis: UXD compatibility language; N#2.
- **G12 Major** `WallpaperCard.qml:73`: `card.checked` is never set, so the
  wallpaper open in the details pane has no selected look in the grid.
- **G13 Major** `GalleryPage.qml:423-430`: quarantine banner shows a
  numeric ID and raw detail, no action. UXD specifies title, plain
  sentence, Details and Test Again.
- **L7 Major** `LightingPage.qml` (12 sites): "zone", "channel" and "strip"
  overlap; a whole linear zone is also labelled "Strip · 19 LEDs".
  - Fix: "channel" for an OpenRGB zone, "strip" for a part, "Linear" for
    the kind.
- **L8 Major (decision D4)** `LightingPage.qml:1003-1016` vs `1671-1672`:
  an unsplit placed channel has two names (channel name on the row,
  placement label on the canvas).
- **G14 Minor** `GalleryPage.qml:569-570` (verified): `catalogClient.Loading`
  read through the instance is undefined, so a scan shows "No matching
  wallpapers".
- **G15 Minor** `GalleryPage.qml:565-572`, `WorkshopBrowsePage.qml:322-329`:
  one empty state for "nothing installed" and "no match"; no Clear Filters.
- **G16 Minor** `GalleryPage.qml:176-200`: Favorites button is labelled
  with the state a click leads to; the playlist filter beside it shows the
  current state.
- **G17 Minor** counts disagree on one screen (snapshot): "112 items",
  "116 installed", "Showing 116", "Workshop (115)".
- **G18 Minor** `Main.qml:196-212`: Create playlist accepts an empty name;
  OK/Cancel; Return does not accept. `PlaylistPanel.qml:232-251`: delete
  confirmation is OK/Cancel.
- **G19 Minor** `WallpaperDetail.qml:238-269`: permissions are buttons
  labelled with a state, using raw permission IDs. Use switches.
- **G20 Minor** `WallpaperDetail.qml:563,571,552-558,489-533`: "Video
  preview running" as a button label; Add to playlist never shows
  membership; "Reset" button reports "Restoring…".
- **P2 Minor** `PlaylistPanel.qml:67,103-125,186-188`: empty playlist shows
  "Show 0 entries"; skipped entries only explained while playing; the
  transition-seconds spin box has no label or unit (snapshot).
- **P3 Minor** `PlaylistPanel.qml:143-212`: no drag reorder (UXD asks for
  drag plus keyboard).
- **S1 Minor** `LedSyncSection.qml:379-486` (snapshot): the "White light"
  checkbox sits at the far window edge, about 1,900 px from its device
  name; neither checkbox column has a heading. White-light switch stays
  enabled with nothing selected; the shortcut text is hard-coded.
- **S2 Minor** `SettingsPage.qml:128-133`: write error sits mid-page and
  can be off screen.
- **W5 Minor** `WorkshopBrowsePage.qml:126-165,312-315,415-420,422-452`:
  three apply models in one toolbar (debounce, instant, Enter); static icon
  for loading; failed description has no retry; sheet actions equal weight
  with a duplicate "open".
- **W6 Minor** `SteamSignInCard.qml:35,55,108-109`: "Checking Steam
  account…" shows the offline icon and a live sign-in button.
- **L9 Minor** `LightingPage.qml:1214-1223,1285-1295,1475-1478`: Remove,
  Merge and Delete act at once with no undo.
- **L10 Minor** `LightingPage.qml:1460`: canvas shortcuts exist only in the
  accessible description.
- **L11 Minor** `LightingPage.qml:620-628,768-787`: "Add strip" on a fully
  covered channel creates an instant overlap error; spin boxes allow 8192.
- **L12 Minor** (snapshot) 14 "0 LEDs · Not placed" channels with Place
  buttons bury the three placed ones; state is the first part of the
  subtitle to be elided (`LightingPage.qml:1720-1732`).
- **L13 Minor** `LightingPage.qml:1890-1916`: Reset all… and the Settings
  link sit under the list, not in page actions; the link's click area is
  the full row width.
- **X4 Minor** strings (verified: no `QTranslator` in `apps/kwe-manager/src`)
  - `qsTr` translates nothing; plurals are hand-rolled ("1 entries are
    skipped" in the snapshot, "issue(s)"); sentences are assembled from
    fragments; "colours"/"colors" mixed; ASCII "..." in "Reset all...".
- **X5 Polish (decision D3)** buttons, headings and dialog titles are
  sentence case; HIG uses Title Case.

### Aesthetics

- **S3 Minor** `SettingsPage.qml:47-238` (snapshot)
  - Help paragraphs run the full window width (about 200 characters a line
    at 2,469 px); left-flush switches alternate with a centred form; every
    gap is `largeSpacing`, so a heading is no closer to its own content
    than to the previous group.
  - Fix: one `FormLayout` or FormCard column capped near 36 grid units;
    help trimmed to one line; tight within a setting, wide between groups.
  - Basis: HIG 85-character line; proximity; Apple progressive disclosure.
- **G21 Minor** `WallpaperCard.qml:48-103,137-143`, `RemoteItemCard.qml:31-34` (snapshot)
  - Titles touch the card border; square thumbnails overrun rounded
    corners; every card is outlined, so the grid reads as boxes.
  - Fix: `Kirigami.AbstractCard` or padding, rounded thumbnail, no idle
    border.
  - Basis: content first; concentric corners.
- **G22 Minor** `WallpaperCard.qml:144-203` (snapshot): the status row
  truncates to "Renderer-depe…" beside "Installed" on Workshop →
  Subscribed. One elided state line with a priority order.
- **L14 Minor** (snapshot) canvas labels overlap each other ("Govee H617C —
  Seg|Phili|Philips Wiz", "Key…|Front Panel|Keyboard").
  - Fix: hide or shorten labels that collide; full name for the selected
    or hovered item only.
- **L15 Minor** `LightingPage.qml:1632,1767,1810,1855,1865`: five different
  indents in one list.
- **G23 Polish** (snapshot) the empty details placeholder takes about 22 %
  of the width before anything is selected; four chrome bands (title,
  toolbar, playlist, footer tabs) frame the grid.
- **G24 Polish** `WallpaperDetail.qml:303-387`, `GalleryPage.qml:344-398`
  (snapshot): bold labels as section titles; playlist settings in a `Flow`
  with labels sitting above the control baseline.
- **G25 Polish** stats row uses a level-2 heading for a count followed by
  eight equal-weight labels (`GalleryPage.qml:485-529`).
- **S4 Polish** `SettingsPage.qml:168-228`: three framed group boxes repeat
  the same two combos while other sections use headings.
- **X6 Polish** icons: one icon for several meanings
  (`dialog-ok-apply-symbolic`, `view-refresh-symbolic`, `go-up/down`);
  symbolic and non-symbolic names mixed in LED sync.
- **X7 Polish** `Main.qml:9-12,134`: window sizes in literal pixels, no
  geometry restore; tab bar in the footer on desktop (HIG: above content).

## Systemic patterns

| Root cause | Findings | Shared fix |
|---|---|---|
| Hand-built cards, grids with no focus model | G2, G3, G5, G6, G12, G21, G22, W1 | One card base and one grid focus pattern, used by both grids |
| Playlists embedded in the gallery | G9, G10, G16, G24, P2 | Decision D1 |
| Flat action hierarchy | G8, W5, L13 | Primary / secondary / overflow rule |
| Daemon vocabulary shown directly | G7, G11, G13, L7 | One label-mapping layer in `WallpaperSelection.qml`; raw text behind Details |
| Secondary text by opacity | X2 | `SecondaryLabel.qml` |
| Hover-only tooltips, tooltip-only help | X1 | Shared icon button; help as visible text |
| Controls swapped by `visible`, array models | W2, P1 | One control per action; real models |
| Strings | X4, X5 | Translator, `%n` plurals, glossary, capitalisation pass |
| Settings layout | S1, S3, S4 | One form column |

## What already works (keep)

- Theme tokens throughout; no hex colours, `pixelSize` or literal durations.
- Accessible names on nearly every control; card names include state.
- Status pairs icon with text; LED status table matches UXD.
- Placeholders for every state in Workshop Browse and Lighting.
- Apply lane feedback: busy labels, disabled while busy, scoped Try Again.
- `UnsubscribeDialog`: specific consequence, verb buttons, tested Escape.
- Lighting: keyboard move/resize/delete, inline split validation, wheel
  ignored on combos, grid-unit breakpoint.
- Remote text forced to plain text; real ellipses and quotes in most strings.

## Decisions (made 2026-12-29 under the design philosophy in `UX_DESIGN.md`)

- **D1 Playlists**: own destination. Rule 2: nothing permanent above the
  artwork. The gallery keeps only an edit bar while choosing wallpapers.
- **D2 Navigation**: tab bar above content on desktop, below on mobile;
  "Installed" becomes "Library". Rule 4.
- **D3 Capitalisation**: KDE HIG Title Case. Rules 4 and 5.
- **D4 Channel naming**: one name per unsplit channel. Rule 5.
- **D5 Translation**: stay on `qsTr`, `%n` plurals, install a
  `QTranslator`, ship an English plural catalogue. Rule 4 (no new
  dependency).
- **Cards**: compatibility badge only when it needs attention (changes the
  earlier "cards show a compatibility badge"). Rule 2.

## Plan

Each phase ships on its own. Verification for every phase: QML tests
(`apps/kwe-manager/tests/qml`), snapshots in three schemes plus 140 % text,
and a keyboard walk by the maintainer.

### Phase 0: verify inferred findings (S)

- Keyboard walk of Installed, Workshop → Browse, Playlist entries,
  Lighting: confirm G3, W1, P1, L1, L2, W2, G4.
- Window at 760 × 520 and tiled half-width: confirm G1, G9, W5 toolbar.
- Add `--window-size` (or similar) to the snapshot mode so narrow layouts
  are capturable in tests.

### Phase 1: foundations (M)

- New shared components: `SecondaryLabel.qml`, `IconButton.qml` (text,
  icon-only display, tooltip on hover or focus), `MediaCard.qml` base
  (padding, rounded thumbnail, tinted hover, selected and focus states),
  grid focus helper.
- Label mapping for kind, compatibility and disabled reasons in
  `WallpaperSelection.qml`.
- Closes: X1, X2, G2, G5, G12, G21, G7, W3; unblocks G3, W1, G11.
- Files: new components, `WallpaperCard.qml`, `RemoteItemCard.qml`,
  `WallpaperSelection.qml`, mechanical replacements elsewhere.
- Verify: contrast of hovered and selected card at least 4.5:1 in all
  three schemes; secondary text at least 4.5:1.

### Phase 2: accessibility blockers and majors (M–L)

- G1 details as page or sheet when narrow.
- G3, W1 grid keyboard model; G6 Shift+Space range.
- L1, L2, L3, L6 canvas selection keys, reveal on focus, handle size.
- P1 playlist model and focus; W2 single Subscribe control.
- G4 dialog focus; X3 announcements; L5 names.
- Verify: every core task (find, apply, subscribe, edit playlist, place a
  zone) completed by keyboard only at 760 px and at 140 % text.

### Phase 3: usability (L; needs D1, D4)

- W4 confirm Browse unsubscribe (small, can ship first).
- G8 details pane hierarchy; G19, G20.
- G9, G10 toolbar and banner diet per D1; G16, G17.
- G11, G13 vocabulary and quarantine banner; G14 enum fix; G15 empty states.
- P2, P3 playlist panel; G18 dialogs.
- S1, S2 device list and error placement.
- L7 glossary, L8 per D4, L9 undo, L10 to L13.
- W5, W6 Browse toolbar and sign-in card.
- X4 strings per D5.

### Phase 4: visual polish (M; needs D2, D3)

- S3, S4 Settings as one capped form column.
- G22 to G25 card status line, stats row, section headings, placeholder.
- L14, L15, L4 canvas labels, indents, halos over artwork.
- X5 capitalisation, X6 icons, X7 window geometry and navigation placement.
- Update `UX_DESIGN.md` wherever a decision changes it.

### Suggested first slice

- W4, G14, G2, the two developer notices in G10, "1 entries" plural, and
  the "Sear…" toolbar squeeze (Rescan and Safe mode to overflow): all small,
  independent, and visible.

## Status (2026-12-29, branch `ui-review`, local only)

All five phases were implemented in one pass under the decisions above.
Not installed, not pushed, not walked by keyboard in the live app.

- **Done**: Phase 1 (shared components, label mapping); Phase 2 (details
  page when narrow, grid keyboard model with range select, canvas keys,
  playlist focus, single Subscribe control, announcements); Phase 3
  (Playlists destination, slim Library toolbar, details hierarchy, empty
  states, device rows, header errors, channel/strip vocabulary, undo,
  Browse toolbar and sign-in card, `%n` plurals with an English
  catalogue); Phase 4 (Settings column, card status line, canvas labels
  and halos, Title Case, tab bar above content, window geometry saved).
- **Checked**: full build; `ctest -R kwe-` (24 tests, includes new QML
  tests for card grid, playlist panel, details, Workshop browse and the
  repaired lighting test); `scripts/qml-typecheck.sh`; snapshots of every
  destination in the maintainer's scheme, Library / Playlists / Lighting in
  Breeze Light, Library at 134 DPI text.
- **Not checked**: keyboard walk and screen reader in the running app;
  760 px width in a snapshot (Phase 0's `--window-size` was not added);
  states that need daemon changes to reach (errors, empty library,
  signed-out Workshop, sheets and dialogs open).

### Still open

- **G13** "Test Again" on a quarantined wallpaper: the manager has no
  `renderer.retry` call yet.
- **P2** quarantined or unsupported playlist entries are marked only while
  playing: `CatalogModel::itemById` does not carry `compatibility`.
- **X6** icon sweep is partial on the Lighting page.
- Apply accepts only `renderer_dependent`; a daemon answering `compatible`
  would leave Apply disabled.
- The pointer permission switch has no daemon effect yet.
- Settings switches disable while a write is busy, which can drop keyboard
  focus.
- Kirigami `PageRow` logs a gradient warning with two pages open; the
  `OverlaySheet` `implicitHeight` binding loop predates this pass.
- Rounded artwork corners use a surface-coloured frame because shader
  effects (`ShadowedImage`, `MultiEffect` mask) drew nothing on the
  maintainer's machine; revisit if that is fixed.
- The maintainer's colour scheme gives switches, sliders and checkboxes
  low contrast; that comes from the scheme, not the app.

