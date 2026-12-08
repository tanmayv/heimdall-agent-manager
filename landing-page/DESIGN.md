# Ninjy landing page

One self-contained page (`index.html`) plus `favicon.png`. Three.js r128 is the only dependency, loaded from cdnjs; without it the page falls back to a static gradient.

## Visual language

Uses the Ninjy design system (`../DESIGN.md`, `src/ui/tokens.css`): neutral greys, one gold accent (`#e8ba5a`), Source Serif 4 for headings, IBM Plex Sans for body, IBM Plex Mono for machine text.

## Structure

A scroll-driven story in five frames, then static sections:

1. **Your machines. Your subscriptions. Separate bubbles.** Three provider marks (Claude Code, Codex, Antigravity), each in its own bubble. Invite form.
2. **Ninjy makes them one team.** The two linked Ninjy rings, a swarm of dots flowing round them.
3. **Say it once.** Agents on a turning globe; one correction lights them in turn. Memory is shared by all agents on every device.
4. **Many agents. One monument.** Agents from different providers build an arch; an audit log of reviews runs beside it.
5. **Invite-only for now.** Invite form.
6. **Is Ninjy right for you?** Four fit criteria and a "not a fit yet" line.
7. Footer with contact (hello@brolabs.ai).

The picture fills the top 70% of the screen; each frame's words sit below it and rise in and out with the scroll. Between frames the dots rearrange into the next picture, each on its own curve and beat.

## Glow

Three soft lights along the bottom edge follow the parts of each picture and brighten during transitions, over a faint horizon band. They are drawn by the script on a low-resolution canvas (one pixel per 6 css px, 8 on wide screens) and blurred in JS, then scaled up with `mix-blend-mode: screen`. Do not move them back to CSS `filter: blur()`: re-rasterising animated blurred elements every frame dominated the frame cost on phones.

## Performance rules

- Per-dot work runs once per frame for up to 7,200 dots (3,000 on phones): keep it free of DOM reads and allocations.
- Text and labels move by `transform`, and styles are written only when their value changes (`setStyle`).
- Once the static sections cover the screen, the animation stops drawing.
- `prefers-reduced-motion` renders one still per scroll position.
