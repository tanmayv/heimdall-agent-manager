# Terminal font: JetBrainsMono Nerd Font Mono

The xterm panes (`ShellTerminalPane`, `AgentPaneComposerPanel`) use these files,
so Nerd Font icons (for example in a Bazzite MOTD) render without a locally
installed Nerd Font. The faces are declared in `src/ui/terminalFonts.css`; the
family string lives in `src/ui/components/shells/terminalFont.ts`.

- Source: Nerd Fonts v3.4.0 release asset `JetBrainsMono.tar.xz`
  (https://github.com/ryanoasis/nerd-fonts/releases/tag/v3.4.0), JetBrains Mono 2.304.
- Files: `JetBrainsMonoNerdFontMono-{Regular,Bold,Italic}.ttf`, converted unchanged
  to WOFF2 with `woff2_compress` (nixpkgs `woff2`).
- License: SIL Open Font License 1.1, see `OFL.txt` (shipped with the release).

SHA-256 of the bundled files:

```text
9a9579b8988a1209afb089803a65f747fac876e620b7fd6e8c868a96a37ba097  JetBrainsMonoNerdFontMono-Regular.woff2
986adeabc42bab2925de274ebfb27ceaf479052eac55e0f8692e1dc87f1d4db6  JetBrainsMonoNerdFontMono-Bold.woff2
609c28a41345c58fe0c032223cf36d3b909389e7d3d6cdf4640b66c51732e20b  JetBrainsMonoNerdFontMono-Italic.woff2
```
