# layouts/

DECLARATIVE WARNING. place_ghosts -f CONVERGES the world to the file: entries you
delete get REMOVED. So a layout file is only safe to apply if it describes the
CURRENT desired state of an area.

superseded/ holds the original as-placed plans for black science (946 ghosts).
They are HISTORY, NOT DESIRED STATE — several were fixed in-world afterwards:
  - piercing feed moved to the WEST end of y=88.5 (old file still has the broken x=17.5 column)
  - belts at y=92.5 replaced by an underground beneath the iron-rail-outpost-south rail
  - wall feed inserter upgraded to fast-inserter
  - wall assembler moved to (12.5,67.5), hanging off column x=9.5
**DO NOT `place_ghosts -f` anything in superseded/.** It would tear out those fixes.
Black science is fully BUILT and `working` — there is nothing to converge.
state/black-science.md is the record.

Live, still-safe-to-apply (they match the world; applying is a no-op):
  ../piercing-2.json, ../black-to-west-labs.json

MOVED OUT OF state/ ON PURPOSE (2026-07-13): state/ now AUTO-APPLIES on save.
These are superseded as-placed plans; auto-applying one would REMOVE the fixes
(piercing west-end feed, the rail underground at y=92.5, the fast wall inserter).
Keep them here, outside state/, as history only.
