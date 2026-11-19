//! The stack network's shape (DRAEM_STACK_TOPO) and its routing tables: which stack a far message goes to next on its way to its
//! destination. Built once per process (topo()); the router (net.rs) uses next_hop() for every message it forwards.
//!
//! The physical stacks form a CORES_IN_X_STACK x CORES_IN_Y_STACK grid (a b c d / e f g h for the 4 x 2 chip, stack = y * width + x).
//!   all (default):  every pair of stacks is directly linked (one far_ns hop between any two stacks); no Topo (topo() = None)
//!   mesh:           grid neighbours (left/right, up/down)
//!   xmesh:          grid neighbours + both diagonals of every grid square
//!   ring:           AI [304] (Alex): a cycle through every stack over neighbour links. When every stack is on the perimeter
//!                   (2 x n, n x 2) that is the clockwise perimeter a-b-c-d-h-g-f-e-a; otherwise (4 x 3, 3 x 4) a snake: rows (or
//!                   columns) without column (row) 0 zig-zag, and column (row) 0 closes the loop. Only exists for an even stack
//!                   count, so a ring on 3 x 3 (or any odd x odd) panics.
//! _bi: every link carries both directions. _uni: one direction per link: perimeter links clockwise (top row east, right column down,
//! bottom row west, left column up), interior row links east on even rows / west on odd rows, interior column links up on even
//! columns / down on odd columns, diagonals east. The clockwise perimeter keeps every stack reachable. mesh_uni / xmesh_uni need at
//! least 2 x 2 stacks.
//! Routes: shortest paths (BFS, lowest stack id first on ties), except mesh_bi / xmesh_bi, which use dimension-order routes ([309]).
//! Each hop costs far_ns and passes the router port of the stack it leaves (net.rs).

use std::collections::{BTreeSet, VecDeque};
use std::sync::OnceLock;

use crate::{CORES_IN_X_STACK, CORES_IN_Y_STACK};

/// A routed stack network (any DRAEM_STACK_TOPO except all).
pub struct Topo {
    pub name: String,
    pub n: usize,
    pub next: Vec<Vec<usize>>, // next[src][dst] = first stack after src on the route to dst (dst itself if direct)
    pub hops: Vec<Vec<usize>>,
    pub links: Vec<(usize, usize)>, // directed
    pub ring: bool,                    // AI [310]: ring_bi / ring_uni (dateline VCs + fixed slots per link)
    pub dateline: Vec<(usize, usize)>, // AI [310]: directed ring links where a message moves from VC 0 to VC 1
}
static TOPO: OnceLock<Option<Topo>> = OnceLock::new();
pub fn topo() -> Option<&'static Topo> {
    TOPO.get_or_init(build_topo).as_ref()
}
/// AI [302]: stack a far message from `src` to `dst` is sent to first (dst itself in the all-to-all model).
pub fn next_hop(src: usize, dst: usize) -> usize {
    match topo() { Some(t) => t.next[src][dst], None => dst }
}
fn build_topo() -> Option<Topo> {
    let name = std::env::var("DRAEM_STACK_TOPO").ok().map(|s| s.trim().to_lowercase()).filter(|s| !s.is_empty()).unwrap_or("all".to_string());
    if name == "all" { return None; }
    let (base, uni) = match name.as_str() {
        "xmesh_bi" => ("xmesh", false), "xmesh_uni" => ("xmesh", true),
        "mesh_bi" => ("mesh", false), "mesh_uni" => ("mesh", true),
        "ring_bi" => ("ring", false), "ring_uni" => ("ring", true),
        o => panic!("Unknown DRAEM_STACK_TOPO '{}'. Use all, xmesh_bi, xmesh_uni, mesh_bi, mesh_uni, ring_bi or ring_uni", o),
    };
    let sx = CORES_IN_X_STACK as usize;
    let sy = CORES_IN_Y_STACK as usize;
    let n = sx * sy;
    let id = |x: usize, y: usize| y * sx + x;
    // clockwise perimeter cycle
    let mut cyc: Vec<usize> = Vec::new();
    if sy == 1 { for x in 0..sx { cyc.push(id(x, 0)); } }
    else if sx == 1 { for y in 0..sy { cyc.push(id(0, y)); } }
    else {
        for x in 0..sx { cyc.push(id(x, 0)); }
        for y in 1..sy { cyc.push(id(sx - 1, y)); }
        for x in (0..sx - 1).rev() { cyc.push(id(x, sy - 1)); }
        for y in (1..sy - 1).rev() { cyc.push(id(0, y)); }
    }
    let pos = |s: usize| cyc.iter().position(|&c| c == s);
    let mut dir: BTreeSet<(usize, usize)> = BTreeSet::new();
    let mut dateline: Vec<(usize, usize)> = Vec::new(); // AI [310]
    if n > 1 {
        if base == "ring" {
            let hc = ham_cycle(sx, sy).unwrap_or_else(|| panic!("DRAEM_STACK_TOPO {}: no ring through all {} x {} stacks over neighbour links (needs an even stack count)", name, sx, sy)); // AI [304]
            let m = hc.len();
            let edges = m; // a 2-stack ring_uni is two one-way links (0>1, 1>0)
            for i in 0..edges {
                let (a, b) = (hc[i], hc[(i + 1) % m]);
                dir.insert((a, b));
                if !uni { dir.insert((b, a)); }
            }
            // AI [310]: dateline on the link that closes the cycle (last stack -> first, and first -> last for _bi)
            dateline.push((hc[m - 1], hc[0]));
            if !uni && m > 2 { dateline.push((hc[0], hc[m - 1])); }
        } else {
            if uni && (sx < 2 || sy < 2) { panic!("DRAEM_STACK_TOPO {} needs at least 2 x 2 stacks (this chip is {} x {}); use ring_uni or a _bi topology", name, sx, sy); }
            let m = cyc.len();
            let mut grid = |a: usize, b: usize, interior_ab: bool| {
                if !uni { dir.insert((a, b)); dir.insert((b, a)); return; }
                if let (Some(pa), Some(pb)) = (pos(a), pos(b)) {
                    if (pa + 1) % m == pb { dir.insert((a, b)); return; }
                    if (pb + 1) % m == pa { dir.insert((b, a)); return; }
                }
                if interior_ab { dir.insert((a, b)); } else { dir.insert((b, a)); }
            };
            for y in 0..sy { for x in 0..sx - 1 { grid(id(x, y), id(x + 1, y), y % 2 == 0); } }           // even rows east
            for x in 0..sx { for y in 0..sy - 1 { grid(id(x, y + 1), id(x, y), x % 2 == 0); } }           // even columns up
            if base == "xmesh" {
                for y in 0..sy - 1 { for x in 0..sx - 1 {
                    for (a, b) in [(id(x, y), id(x + 1, y + 1)), (id(x, y + 1), id(x + 1, y))] {   // diagonals east
                        dir.insert((a, b));
                        if !uni { dir.insert((b, a)); }
                    }
                } }
            }
        }
    }
    let links: Vec<(usize, usize)> = dir.iter().copied().collect();
    let mut adj = vec![Vec::new(); n];
    for &(a, b) in &links { adj[a].push(b); }
    for a in adj.iter_mut() { a.sort(); }
    let mut next = vec![vec![usize::MAX; n]; n];
    let mut hops = vec![vec![usize::MAX; n]; n];
    for s in 0..n {
        next[s][s] = s; hops[s][s] = 0;
        let mut q = VecDeque::new();
        q.push_back(s);
        while let Some(u) = q.pop_front() {
            for &v in &adj[u] {
                if hops[s][v] == usize::MAX {
                    hops[s][v] = hops[s][u] + 1;
                    next[s][v] = if u == s { v } else { next[s][u] };
                    q.push_back(v);
                }
            }
        }
        for d in 0..n { assert!(hops[s][d] != usize::MAX, "DRAEM_STACK_TOPO {}: stack {} cannot reach stack {}", name, s, d); }
    }
    // AI [309] (Alex: "Make both meshes x, then y, or vice versa, depending on a bool. Xmesh needs its own logic"): mesh_bi and xmesh_bi
    //   replace the BFS tie-break routes with fixed dimension-order routes, which have no link-dependency cycle (deadlock-free even with
    //   finite buffers). Both are still shortest paths (same hop counts as BFS).
    //   mesh_bi:  DRAEM_MESH_YX = 0 (default): all X hops, then all Y hops. 1: Y first, then X.
    //   xmesh_bi: DRAEM_XMESH_DIAG_LAST = 0 (default): diagonal hops while both dx and dy remain, then straight along the one left.
    //             1: straight hops along the longer dimension until |dx| = |dy|, then diagonals.
    //   No cycle: each route uses one diagonal direction and one straight direction, monotonically, in a fixed phase order.
    //   The _uni topologies keep the BFS routes (one-way links do not allow dimension order).
    if !uni && (base == "mesh" || base == "xmesh") {
        let flag = |k: &str| std::env::var(k).ok().map(|v| v.trim() == "1").unwrap_or(false);
        let (yx, diag_last) = (flag("DRAEM_MESH_YX"), flag("DRAEM_XMESH_DIAG_LAST"));
        let sgn = |a: usize, b: usize| -> isize { if b > a { 1 } else if b < a { -1 } else { 0 } };
        for s in 0..n {
            for d in 0..n {
                if s == d { continue; }
                let (x0, y0, x1, y1) = (s % sx, s / sx, d % sx, d / sx);
                let (dx, dy) = (sgn(x0, x1), sgn(y0, y1));
                let (mx, my) = if base == "mesh" {
                    if yx { if dy != 0 { (0, dy) } else { (dx, 0) } } else if dx != 0 { (dx, 0) } else { (0, dy) }
                } else if !diag_last {
                    (dx, dy) // diagonal while both remain, else straight
                } else {
                    let (ax, ay) = (x0.abs_diff(x1), y0.abs_diff(y1));
                    if ax > ay { (dx, 0) } else if ay > ax { (0, dy) } else { (dx, dy) }
                };
                let v = id((x0 as isize + mx) as usize, (y0 as isize + my) as usize);
                assert!(dir.contains(&(s, v)), "AI [309]: route {} -> {} wants missing link {} > {}", s, d, s, v);
                next[s][d] = v;
            }
        }
        for s in 0..n { for d in 0..n { // same hop counts as BFS (shortest paths)
            let (mut c, mut k) = (s, 0);
            while c != d { c = next[c][d]; k += 1; assert!(k <= n, "AI [309]: route {} -> {} does not terminate", s, d); }
            assert_eq!(k, hops[s][d], "AI [309]: route {} -> {} is not a shortest path", s, d);
        } }
    }
    Some(Topo { name, n, next, hops, links, ring: base == "ring", dateline })
}
/// AI [304]: a cycle through all sx x sy stacks over grid-neighbour links, clockwise (0 then 1 where possible); one-row / one-column
///   chips: the chain closed back to its start. None for odd x odd grids (no such cycle exists).
fn ham_cycle(sx: usize, sy: usize) -> Option<Vec<usize>> {
    let id = |x: usize, y: usize| y * sx + x;
    if sx * sy == 1 { return Some(vec![0]); }
    if sy == 1 { return Some((0..sx).collect()); }
    if sx == 1 { return Some((0..sy).collect()); }
    // snake on a grid of width w, height h (h even): rows 0..h, columns 1..w zig-zag, column 0 back up
    fn snake(w: usize, h: usize) -> Vec<(usize, usize)> {
        let mut c = Vec::new();
        for y in 0..h {
            if y % 2 == 0 { for x in 1..w { c.push((x, y)); } } else { for x in (1..w).rev() { c.push((x, y)); } }
        }
        for y in (0..h).rev() { c.push((0, y)); }
        c
    }
    let mut cyc: Vec<usize> = if sx == 2 || sy == 2 {
        // every stack on the perimeter: the perimeter itself
        let mut c = Vec::new();
        for x in 0..sx { c.push(id(x, 0)); }
        for y in 1..sy { c.push(id(sx - 1, y)); }
        for x in (0..sx - 1).rev() { c.push(id(x, sy - 1)); }
        for y in (1..sy - 1).rev() { c.push(id(0, y)); }
        c
    } else if sy % 2 == 0 {
        snake(sx, sy).into_iter().map(|(x, y)| id(x, y)).collect()
    } else if sx % 2 == 0 {
        snake(sy, sx).into_iter().map(|(a, b)| id(b, a)).collect()   // transposed snake
    } else {
        return None;
    };
    // clockwise: start at 0, then 1 (reverse if the cycle runs 0 -> 1 the other way)
    let k = cyc.iter().position(|&s| s == 0).unwrap();
    cyc.rotate_left(k);
    if cyc.len() > 2 && cyc[1] != 1 && cyc[cyc.len() - 1] == 1 { cyc[1..].reverse(); }
    Some(cyc)
}

/// AI [302]: one line describing the stack network (printed at startup)
pub fn describe_topo() -> String {
    match topo() {
        None => "STACK_TOPO all (all-to-all: one far_ns hop between any two stacks)".to_string(),
        Some(t) => {
            let maxh = t.hops.iter().flatten().copied().max().unwrap_or(0);
            let pairs = (t.n * t.n.saturating_sub(1)).max(1);
            let avg = t.hops.iter().flatten().sum::<usize>() as f64 / pairs as f64;
            let rt = |k: &str| std::env::var(k).ok().map(|v| v.trim() == "1").unwrap_or(false); // AI [309]
            let route = match t.name.as_str() { "mesh_bi" => if rt("DRAEM_MESH_YX") { "Y then X" } else { "X then Y" }, "xmesh_bi" => if rt("DRAEM_XMESH_DIAG_LAST") { "straight then diagonal" } else { "diagonal then straight" }, _ => "shortest path (BFS, lowest stack id on ties)" };
            let route = if t.ring { format!("{}, dateline {} (2 VCs per class)", route, t.dateline.iter().map(|(a, b)| format!("{}>{}", a, b)).collect::<Vec<_>>().join(" ")) } else { route.to_string() }; // AI [310]
            format!("STACK_TOPO {} routing {} ({} x {} stacks) directed links {} max hops {} avg hops {:.2} : {}", t.name, route, CORES_IN_X_STACK, CORES_IN_Y_STACK,
                t.links.len(), maxh, avg, t.links.iter().map(|(a, b)| format!("{}>{}", a, b)).collect::<Vec<_>>().join(" "))
        }
    }
}
