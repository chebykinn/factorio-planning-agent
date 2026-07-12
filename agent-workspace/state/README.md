# state/ — persistent factory notes (shared by all agent chats)

One file per construction: `<name>.json` or `<name>.md`. Contents: what it is,
every entity (name, x, y, direction), throughput numbers, design decisions,
open TODOs. Save the layout JSON you generate for place_ghosts here — it IS
the record of what you built.

Returning to an area: read the file, ONE scan_area over its bounds, diff, and
update the file — never rebuild your understanding of your own build from
scratch. Check this directory before claiming space: other chats' builds are
recorded here too.
