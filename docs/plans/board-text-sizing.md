# Keep Board text inside its measured bounds

## Outcome and evidence

Agent-created text must remain fully readable. Free text should grow to its
measured content; deliberately fixed-width text should wrap and grow vertically.

The isolated reproduction accepted a 24px, two-line text element with bounds
80 × 20. Chromium measured its first line at 685.75px. Excalidraw drew it into
a 104 × 44 offscreen canvas, including padding: approximately 594px of horizontal
overflow, with the second baseline below the canvas. This reproduces the reported
failure without changing the live drawing.

Board's raw commit path validates finite geometry, then web.jsx passes those
dimensions directly to updateScene. Excalidraw 0.18 sizes the text render cache
from element.width/height. Its public restoreElements API provides
refreshDimensions, which uses its own wrapping and font metrics. This is a text
layout problem, not a CSS overflow setting.

Evidence: isolated browser run sh_e1a065eb5ad262b0bb81f24deecfc14d; Board
apps/board/server.mjs and web.jsx; installed Excalidraw data/restore.ts,
element/newElement.ts, and renderer/renderElement.ts source maps.

## Requirements

- REQ-TEXT-1: Measure with Excalidraw's supported text layout after the required
  font has loaded. Preserve text, originalText, IDs, frame membership, styling,
  and the intended position/alignment anchor.
- REQ-TEXT-2: For free auto-resizing text, enlarge undersized bounds enough to
  contain every line. For fixed-width text, retain the chosen width, wrap from
  originalText, and provide sufficient height. Do not shrink fonts to fit.
- REQ-TEXT-3: Normalize text for rendering on initial snapshots and relevant live
  updates. Do not write the whole saved scene or create corrections merely
  because a viewer connects, pans, zooms, or receives an echo.
- REQ-TEXT-4: For newly created or agent-edited text, persist necessary sizing
  corrections through the existing optimistic version/nonce check. Recheck the
  element after asynchronous font loading; discard stale work on a newer edit,
  move, deletion, or disconnect. No correction loop between viewers: use
  sufficient-bounds checks with a small tolerance, and preserve sufficient
  existing dimensions rather than repeatedly shrinking and growing them.
- REQ-TEXT-5: Bound labels retain their container relationship and wrapping width.
  Do not automatically resize unrelated shapes, frames, or rearrange diagrams.
  A container too small for its complete label is an explicit layout limitation,
  which must be reported rather than silently shrinking text.
- REQ-TEXT-6: Preserve point/circle overlays, live editing, undo behavior, and
  concurrency. Existing drawings receive no bulk persisted migration on rollout.

## Implementation tasks and files

One focused implementation task, after approval and the current focus change:

1. Add a small text-normalization helper and use it in apps/board/web.jsx.
   Use public Excalidraw functions, with font readiness and stale-edit checks.
   Measure only text requiring work; do not remeasure the whole scene per pointer
   movement.
2. If needed, add compact origin metadata to scene changes in
   apps/board/server.mjs to distinguish agent edits from ordinary browser changes.
   Persist only the required corrected fields via guarded patches.
3. Document text sizing, fixed-width behavior, font loading, and the remaining
   container constraint in apps/board/README.md. Keep scene.mjs compatible.

Choose exact helper boundaries during implementation. No dependency replacement,
native canvas server, new drawing API, or production deployment is proposed.

## Acceptance and verification

Manually reproduce the 80 × 20 case before the fix, then verify long single-line
and multiline free text, a fixed-width wrapped box, delayed font loading, and a
bound label. Confirm complete text paints within its measured canvas bounds.
Verify reload and two viewers, an edit during font loading, deletion, and a
correction echo without repeated revisions or lost user work. Check regular
typing and text resizing still behave as Excalidraw intends.

Run the affected Board build and syntax checks. Compare the live scene before
and after the idle private Dev rollout: no bulk drawing changes. Make any
write-based Dev smoke on an isolated disposable fixture or specifically approved
sample, and preserve existing content. Confirm the current focus controls still
work. No automated cases are required for this prototype.

## Approval scope, limits, and risks

The user reported the clipping bug and authorized investigation. This submission
seeks approval for the bounded implementation and private Dev rollout described
above. No product code, live scene, or deployment changed in this planning task.

Font measurement needs a connected browser. Until one measures a new raw text
edit, an immediate raw API read can still carry the supplied geometry; do not
claim synchronous server-side canonical measurement. Rendering waits for usable
font metrics and rejects stale asynchronous corrections. Different font metrics
and container limits need explicit verification.

This plan does not authorize bulk repair of saved drawings, production changes,
shrinking text, or moving surrounding content. A bulk repair would need a
reviewable list of IDs and a separate approval.
