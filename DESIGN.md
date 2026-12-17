# OriCode design system

One window of dark glass. Every surface and ink comes from `App/Theme.swift`; this file says what each is for. The full brief, with the drawer, the composer and motion at length, is the Design brief in KANBAN.md.

## Colour

No accent. The desktop's colour through the blur is the app's colour, and colour only ever carries meaning: green for added lines (`Ink.added`), red for deleted ones (`Ink.deleted`), amber and red on a limit getting close, each project's badge colour, and Claude's orange on its own mark and the effort rail.

Ink is white at three strengths: `Ink.primary` 92% for text, `Ink.secondary` 55%, `Ink.faint` 30%.

Surfaces are white at low opacity over the glass, and nothing has a border:

| Token | White | For |
|---|---|---|
| `Surface.card` | 5% | Cards in the transcript: diff, ask, plan, limit, a turn's files |
| `Surface.drawer` | 6% | The drawer |
| `Surface.userMessage` | 7% | The user's bubble |
| `Surface.hover` | 7% | A row or an icon button under the pointer |
| `Surface.selected` | 10% | A selected row |
| `Surface.composer` | 12% | The composer, with a 1pt top highlight at 12% |

## Radius

14 for a card, 10 for a row inside a card (concentric with the card's 4pt padding), 8 for a row in a list, 6 for a small icon button, 18 for the user's bubble, 12 for the drawer. Capsules and circles for buttons.

## Spacing

4, 6, 8, 10, 12, 14 and 16 inside components. In the transcript, 14 between items, 4 between tool lines, 8 around an edit, 8 before a turn's footer and 28 after it.

## Type

The system font only, and SF Mono for code. `Type.body` 14pt, `Type.secondary` 12.5pt, `Type.mono` 12.5pt.

## Icons

SF Symbols for controls. A file shows the icon Finder gives its kind (`NSWorkspace.icon(for:)`), and its kind in Finder's words.

## Depth

Tint and space, never a border or a shadow. Liquid Glass is the window's material, in its dark variant.

## Controls

The platform's own: `Menu`, `Toggle`, `Picker`, `ShareLink`, Quick Look, `NSOpenPanel`. One action button style (`ActionButtonStyle`): a capsule of white at 10%, 16% under the pointer or pressed, 40% disabled; the button Return presses is white with dark words. An icon button rests in secondary ink and takes `Surface.hover` under the pointer.

## Motion

`Motion.move` (spring 0.28s, bounce 0.12) for anything that moves, `Motion.fade` (ease-out 0.18s) for anything that appears or fades. Nothing animates that the user didn't cause, except what reports work the user started.

## Words

As few as the screen can hold. One name per action: "Show in Finder", never "Reveal in Finder". Counts are exact ("2 files").
