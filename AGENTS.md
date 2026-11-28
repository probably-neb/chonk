# Agent instructions

## No comments

Don't write comments, including `//!` and `///` doc comments. Agents use them
to make excuses and to re-explain what the code should already make clear.
Code that seems to need a comment probably needs a redesign.

## No filler text in the UI

Don't add text to the UI that the user didn't ask for: taglines, subtitles,
hints like "click to dive in", decorative arrows, or labels that repeat what
the header or layout already shows. Show data, names, and errors only.
