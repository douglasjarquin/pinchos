# Pinchos house rules

This pack governs development of the Pinchos SwiftPM menu-bar application, command execution model, packaging and installer surfaces, and static Astro site.
The Swift package keeps UI-free logic in `Sources/PinchosCore` and AppKit wiring in `Sources/pinchos`.
It records repository-local engineering constraints without changing operator-only merge or release authority.
Rules are top-level Markdown files with `title` and `applies_when` frontmatter; nested files are supporting material.
