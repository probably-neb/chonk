# Agent instructions

## No comments

Don't write comments, including `//!` and `///` doc comments. Agents use them
to make excuses and to re-explain what the code should already make clear.
Code that seems to need a comment probably needs a redesign.

## No filler text in the UI

Don't add text to the UI that the user didn't ask for: taglines, subtitles,
hints like "click to dive in", decorative arrows, or labels that repeat what
the header or layout already shows. Show data, names, and errors only.

## Frame-rate independent animation

Scale every per-frame change by the frame's dt. Smooth toward a target with
`ui.animate`, which takes a rate in halvings per second. A linear ramp steps by
rate × dt. Never smooth with per-frame constants like `x = x * 0.9 + y * 0.1`
or `x += (target - x) * 0.2`: they run faster at higher frame rates.
