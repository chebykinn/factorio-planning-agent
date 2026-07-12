// Rail geometry library — generated from the game engine itself.
// The ADJ table was extracted empirically: for every rail piece+direction,
// the exact set of (piece, direction, center-offset) that the engine reports
// as connected via get_connected_rail. Do not hand-edit; regenerate by probe.
//
// Usage:
//   const { route, neighbors } = require("./lib/rails.js");
//   // start from an EXISTING rail (or place one and read back its snapped
//   // center): route returns the full ghost list including start and goal.
//   const ghosts = route(
//     { piece: "straight-rail", dir: 0, x: 601, y: 601 },   // where you are
//     { piece: "straight-rail", dir: 4, x: 640, y: 580 }    // how you want to arrive
//   );
//   // -> [{name, x, y, direction}, ...] ready for a place_ghosts file, or null
//
// Facts: rails snap to a 2-tile grid; positions are entity centers. dir 0 =
// N-S straight, 4 = E-W; curved-rail-a joins straight<->half-diagonal,
// curved-rail-b joins half-diagonal<->diagonal-straight. A 90° corner is the
// chain a-b-...-b-a. Bidirectional: routing works from either end.

const ADJ = {"straight-rail|0": [{"piece": "curved-rail-a", "dir": 0, "dx": 0.0, "dy": -3.0}, {"piece": "curved-rail-a", "dir": 10, "dx": 0.0, "dy": 3.0}, {"piece": "curved-rail-a", "dir": 2, "dx": 0.0, "dy": -3.0}, {"piece": "curved-rail-a", "dir": 8, "dx": 0.0, "dy": 3.0}, {"piece": "straight-rail", "dir": 0, "dx": 0.0, "dy": -2.0}, {"piece": "straight-rail", "dir": 0, "dx": 0.0, "dy": 2.0}], "straight-rail|2": [{"piece": "curved-rail-b", "dir": 10, "dx": 3.0, "dy": -3.0}, {"piece": "curved-rail-b", "dir": 12, "dx": 3.0, "dy": -3.0}, {"piece": "curved-rail-b", "dir": 2, "dx": -3.0, "dy": 3.0}, {"piece": "curved-rail-b", "dir": 4, "dx": -3.0, "dy": 3.0}, {"piece": "straight-rail", "dir": 2, "dx": -2.0, "dy": 2.0}, {"piece": "straight-rail", "dir": 2, "dx": 2.0, "dy": -2.0}], "straight-rail|4": [{"piece": "curved-rail-a", "dir": 12, "dx": -3.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 14, "dx": -3.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 4, "dx": 3.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 6, "dx": 3.0, "dy": 0.0}, {"piece": "straight-rail", "dir": 4, "dx": -2.0, "dy": 0.0}, {"piece": "straight-rail", "dir": 4, "dx": 2.0, "dy": 0.0}], "straight-rail|6": [{"piece": "curved-rail-b", "dir": 0, "dx": 3.0, "dy": 3.0}, {"piece": "curved-rail-b", "dir": 14, "dx": 3.0, "dy": 3.0}, {"piece": "curved-rail-b", "dir": 6, "dx": -3.0, "dy": -3.0}, {"piece": "curved-rail-b", "dir": 8, "dx": -3.0, "dy": -3.0}, {"piece": "straight-rail", "dir": 6, "dx": -2.0, "dy": -2.0}, {"piece": "straight-rail", "dir": 6, "dx": 2.0, "dy": 2.0}], "half-diagonal-rail|0": [{"piece": "curved-rail-a", "dir": 0, "dx": 2.0, "dy": 5.0}, {"piece": "curved-rail-a", "dir": 8, "dx": -2.0, "dy": -5.0}, {"piece": "curved-rail-b", "dir": 0, "dx": -2.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 8, "dx": 2.0, "dy": 4.0}, {"piece": "half-diagonal-rail", "dir": 0, "dx": -2.0, "dy": -4.0}, {"piece": "half-diagonal-rail", "dir": 0, "dx": 2.0, "dy": 4.0}], "half-diagonal-rail|2": [{"piece": "curved-rail-a", "dir": 10, "dx": 2.0, "dy": -5.0}, {"piece": "curved-rail-a", "dir": 2, "dx": -2.0, "dy": 5.0}, {"piece": "curved-rail-b", "dir": 10, "dx": -2.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 2, "dx": 2.0, "dy": -4.0}, {"piece": "half-diagonal-rail", "dir": 2, "dx": -2.0, "dy": 4.0}, {"piece": "half-diagonal-rail", "dir": 2, "dx": 2.0, "dy": -4.0}], "half-diagonal-rail|4": [{"piece": "curved-rail-a", "dir": 12, "dx": 5.0, "dy": -2.0}, {"piece": "curved-rail-a", "dir": 4, "dx": -5.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 12, "dx": -4.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 4, "dx": 4.0, "dy": -2.0}, {"piece": "half-diagonal-rail", "dir": 4, "dx": -4.0, "dy": 2.0}, {"piece": "half-diagonal-rail", "dir": 4, "dx": 4.0, "dy": -2.0}], "half-diagonal-rail|6": [{"piece": "curved-rail-a", "dir": 14, "dx": 5.0, "dy": 2.0}, {"piece": "curved-rail-a", "dir": 6, "dx": -5.0, "dy": -2.0}, {"piece": "curved-rail-b", "dir": 14, "dx": -4.0, "dy": -2.0}, {"piece": "curved-rail-b", "dir": 6, "dx": 4.0, "dy": 2.0}, {"piece": "half-diagonal-rail", "dir": 6, "dx": -4.0, "dy": -2.0}, {"piece": "half-diagonal-rail", "dir": 6, "dx": 4.0, "dy": 2.0}], "curved-rail-a|0": [{"piece": "curved-rail-a", "dir": 10, "dx": 0.0, "dy": 4.0}, {"piece": "curved-rail-a", "dir": 8, "dx": -2.0, "dy": -6.0}, {"piece": "curved-rail-a", "dir": 8, "dx": 0.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 0, "dx": -2.0, "dy": -5.0}, {"piece": "half-diagonal-rail", "dir": 0, "dx": -2.0, "dy": -5.0}, {"piece": "straight-rail", "dir": 0, "dx": 0.0, "dy": 3.0}], "curved-rail-a|2": [{"piece": "curved-rail-a", "dir": 10, "dx": 0.0, "dy": 4.0}, {"piece": "curved-rail-a", "dir": 10, "dx": 2.0, "dy": -6.0}, {"piece": "curved-rail-a", "dir": 8, "dx": 0.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 2, "dx": 2.0, "dy": -5.0}, {"piece": "half-diagonal-rail", "dir": 2, "dx": 2.0, "dy": -5.0}, {"piece": "straight-rail", "dir": 0, "dx": 0.0, "dy": 3.0}], "curved-rail-a|4": [{"piece": "curved-rail-a", "dir": 12, "dx": -4.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 12, "dx": 6.0, "dy": -2.0}, {"piece": "curved-rail-a", "dir": 14, "dx": -4.0, "dy": 0.0}, {"piece": "curved-rail-b", "dir": 4, "dx": 5.0, "dy": -2.0}, {"piece": "half-diagonal-rail", "dir": 4, "dx": 5.0, "dy": -2.0}, {"piece": "straight-rail", "dir": 4, "dx": -3.0, "dy": 0.0}], "curved-rail-a|6": [{"piece": "curved-rail-a", "dir": 12, "dx": -4.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 14, "dx": -4.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 14, "dx": 6.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 6, "dx": 5.0, "dy": 2.0}, {"piece": "half-diagonal-rail", "dir": 6, "dx": 5.0, "dy": 2.0}, {"piece": "straight-rail", "dir": 4, "dx": -3.0, "dy": 0.0}], "curved-rail-a|8": [{"piece": "curved-rail-a", "dir": 0, "dx": 0.0, "dy": -4.0}, {"piece": "curved-rail-a", "dir": 0, "dx": 2.0, "dy": 6.0}, {"piece": "curved-rail-a", "dir": 2, "dx": 0.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 8, "dx": 2.0, "dy": 5.0}, {"piece": "half-diagonal-rail", "dir": 0, "dx": 2.0, "dy": 5.0}, {"piece": "straight-rail", "dir": 0, "dx": 0.0, "dy": -3.0}], "curved-rail-a|10": [{"piece": "curved-rail-a", "dir": 0, "dx": 0.0, "dy": -4.0}, {"piece": "curved-rail-a", "dir": 2, "dx": -2.0, "dy": 6.0}, {"piece": "curved-rail-a", "dir": 2, "dx": 0.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 10, "dx": -2.0, "dy": 5.0}, {"piece": "half-diagonal-rail", "dir": 2, "dx": -2.0, "dy": 5.0}, {"piece": "straight-rail", "dir": 0, "dx": 0.0, "dy": -3.0}], "curved-rail-a|12": [{"piece": "curved-rail-a", "dir": 4, "dx": -6.0, "dy": 2.0}, {"piece": "curved-rail-a", "dir": 4, "dx": 4.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 6, "dx": 4.0, "dy": 0.0}, {"piece": "curved-rail-b", "dir": 12, "dx": -5.0, "dy": 2.0}, {"piece": "half-diagonal-rail", "dir": 4, "dx": -5.0, "dy": 2.0}, {"piece": "straight-rail", "dir": 4, "dx": 3.0, "dy": 0.0}], "curved-rail-a|14": [{"piece": "curved-rail-a", "dir": 4, "dx": 4.0, "dy": 0.0}, {"piece": "curved-rail-a", "dir": 6, "dx": -6.0, "dy": -2.0}, {"piece": "curved-rail-a", "dir": 6, "dx": 4.0, "dy": 0.0}, {"piece": "curved-rail-b", "dir": 14, "dx": -5.0, "dy": -2.0}, {"piece": "half-diagonal-rail", "dir": 6, "dx": -5.0, "dy": -2.0}, {"piece": "straight-rail", "dir": 4, "dx": 3.0, "dy": 0.0}], "curved-rail-b|0": [{"piece": "curved-rail-a", "dir": 0, "dx": 2.0, "dy": 5.0}, {"piece": "curved-rail-b", "dir": 6, "dx": -4.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 8, "dx": -4.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 8, "dx": 2.0, "dy": 4.0}, {"piece": "half-diagonal-rail", "dir": 0, "dx": 2.0, "dy": 4.0}, {"piece": "straight-rail", "dir": 6, "dx": -3.0, "dy": -3.0}], "curved-rail-b|2": [{"piece": "curved-rail-a", "dir": 2, "dx": -2.0, "dy": 5.0}, {"piece": "curved-rail-b", "dir": 10, "dx": -2.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 10, "dx": 4.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 12, "dx": 4.0, "dy": -4.0}, {"piece": "half-diagonal-rail", "dir": 2, "dx": -2.0, "dy": 4.0}, {"piece": "straight-rail", "dir": 2, "dx": 3.0, "dy": -3.0}], "curved-rail-b|4": [{"piece": "curved-rail-a", "dir": 4, "dx": -5.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 10, "dx": 4.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 12, "dx": -4.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 12, "dx": 4.0, "dy": -4.0}, {"piece": "half-diagonal-rail", "dir": 4, "dx": -4.0, "dy": 2.0}, {"piece": "straight-rail", "dir": 2, "dx": 3.0, "dy": -3.0}], "curved-rail-b|6": [{"piece": "curved-rail-a", "dir": 6, "dx": -5.0, "dy": -2.0}, {"piece": "curved-rail-b", "dir": 0, "dx": 4.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 14, "dx": -4.0, "dy": -2.0}, {"piece": "curved-rail-b", "dir": 14, "dx": 4.0, "dy": 4.0}, {"piece": "half-diagonal-rail", "dir": 6, "dx": -4.0, "dy": -2.0}, {"piece": "straight-rail", "dir": 6, "dx": 3.0, "dy": 3.0}], "curved-rail-b|8": [{"piece": "curved-rail-a", "dir": 8, "dx": -2.0, "dy": -5.0}, {"piece": "curved-rail-b", "dir": 0, "dx": -2.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 0, "dx": 4.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 14, "dx": 4.0, "dy": 4.0}, {"piece": "half-diagonal-rail", "dir": 0, "dx": -2.0, "dy": -4.0}, {"piece": "straight-rail", "dir": 6, "dx": 3.0, "dy": 3.0}], "curved-rail-b|10": [{"piece": "curved-rail-a", "dir": 10, "dx": 2.0, "dy": -5.0}, {"piece": "curved-rail-b", "dir": 2, "dx": -4.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 2, "dx": 2.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 4, "dx": -4.0, "dy": 4.0}, {"piece": "half-diagonal-rail", "dir": 2, "dx": 2.0, "dy": -4.0}, {"piece": "straight-rail", "dir": 2, "dx": -3.0, "dy": 3.0}], "curved-rail-b|12": [{"piece": "curved-rail-a", "dir": 12, "dx": 5.0, "dy": -2.0}, {"piece": "curved-rail-b", "dir": 2, "dx": -4.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 4, "dx": -4.0, "dy": 4.0}, {"piece": "curved-rail-b", "dir": 4, "dx": 4.0, "dy": -2.0}, {"piece": "half-diagonal-rail", "dir": 4, "dx": 4.0, "dy": -2.0}, {"piece": "straight-rail", "dir": 2, "dx": -3.0, "dy": 3.0}], "curved-rail-b|14": [{"piece": "curved-rail-a", "dir": 14, "dx": 5.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 6, "dx": -4.0, "dy": -4.0}, {"piece": "curved-rail-b", "dir": 6, "dx": 4.0, "dy": 2.0}, {"piece": "curved-rail-b", "dir": 8, "dx": -4.0, "dy": -4.0}, {"piece": "half-diagonal-rail", "dir": 6, "dx": 4.0, "dy": 2.0}, {"piece": "straight-rail", "dir": 6, "dx": -3.0, "dy": -3.0}]};

function neighbors(piece, dir) {
  return ADJ[piece + "|" + dir] || [];
}

function route(start, goal, maxIter = 20000) {
  const key = (s) => s.piece + "|" + s.dir + "|" + s.x + "|" + s.y;
  const h = (s) => (Math.abs(s.x - goal.x) + Math.abs(s.y - goal.y)) / 2;
  const open = [{ s: start, g: 0, f: h(start) }];
  const came = new Map();
  const gbest = new Map([[key(start), 0]]);
  let iter = 0;
  while (open.length && iter++ < maxIter) {
    open.sort((a, b) => a.f - b.f);
    const cur = open.shift();
    const s = cur.s;
    if (s.piece === goal.piece && s.dir === goal.dir &&
        Math.abs(s.x - goal.x) <= 1 && Math.abs(s.y - goal.y) <= 1) {
      const path = [s];
      let k = key(s);
      while (came.has(k)) {
        const prev = came.get(k);
        path.unshift(prev);
        k = key(prev);
      }
      return path.map((p) => ({ name: p.piece, x: p.x, y: p.y, direction: p.dir }));
    }
    for (const n of neighbors(s.piece, s.dir)) {
      const nx = { piece: n.piece, dir: n.dir, x: s.x + n.dx, y: s.y + n.dy };
      const nk = key(nx);
      const ng = cur.g + 1;
      if (ng < (gbest.get(nk) ?? Infinity)) {
        gbest.set(nk, ng);
        came.set(nk, s);
        open.push({ s: nx, g: ng, f: ng + h(nx) });
      }
    }
  }
  return null; // no route within budget — check parity/orientation of the goal
}

module.exports = { ADJ, neighbors, route };
