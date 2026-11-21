//! Memory-system configuration: the DRAM profiles (DRAEM_MEM_PROFILE), their per-field environment overrides, and the same values
//! converted to core cycles (Cyc). Read once per process (cfg()); every stack's MemSystem holds its own copy.

use std::sync::OnceLock;

use super::topo::topo;
use super::net::ring_slots;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PagePolicy {
    Open,   // a row stays open after an access (row hits are cheap, conflicts pay a precharge)
    Closed, // every access precharges its row afterwards
}

#[derive(Clone, Debug)]
pub struct MemConfig {
    pub profile: String,
    pub freq_ghz: f64, // core clock; every ns value below is converted with it
    // cache (one per stack, holding only that stack's addresses)
    pub sets: usize,
    pub ways: usize,
    pub line: usize,
    pub hit_ns: f64,
    pub atomic_extra_cycles: u64, // an atomic's reply comes this much later than a read's
    pub ports: usize,             // requests the cache accepts per cycle
    pub mshrs: usize,             // outstanding missed lines
    pub set_hash: bool,           // AI [151]: XOR/rotate-hash the set index (DRAEM_CACHE_HASH=0 turns it off)
    // DRAM behind the cache
    pub channels: usize,
    pub banks: usize, // per channel
    pub row_bytes: usize,
    pub channel_gbs: f64,
    pub t_cl: f64,
    pub t_cwl: f64,
    pub t_rcd_rd: f64,
    pub t_rcd_wr: f64,
    pub t_rp: f64,
    pub t_ras: f64,
    pub t_wr: f64,
    pub io_ns: f64, // controller + PHY + link, round trip, added to every DRAM access
    pub page: PagePolicy,
    // DRAM bandwidth cap: at most k bytes in any bw_window cycles, k = bw_gbs / freq_ghz * bw_window (0 = sum of the channel peaks)
    pub bw_gbs: f64,
    pub bw_window: usize, // n, also the window length of every link cap below
    // stack network
    pub far_ns: f64,         // one stack-to-stack hop (and a ring credit's way back)
    // AI [131]: link bandwidth caps (same k-bytes-per-n-cycles window; 0 = unlimited)
    pub core_link_gbs: f64,  // stack <-> its own cores, each direction (local requests in, local replies out)
    pub stack_link_gbs: f64, // each stack-network router port, each direction (split between the classes by net_classes)
    pub req_hdr_bytes: u64,  // request message: address + op + core/register tag (store/atomic data adds 4)
    pub reply_bytes: u64,    // reply message: data + core/register tag
    // AI [307] / [308] (Alex): how far requests and replies share the stack links (DRAEM_NET_CLASSES). The two classes never share a
    //   queue (so neither can starve the other); this only picks how stack_link_gbs is divided:
    //     1 vnet (default): one set of wires, vnet_req_share of every link's bandwidth to requests, the rest to replies.
    //     2 dual: two physical networks, one for requests and one for replies, each with the full stack_link_gbs.
    pub net_classes: u8,
    pub vnet_req_share: f64, // DRAEM_VNET_REQ_SHARE, default 0.5
    // AI [361] (Alex): the cache's request arbiter (mod.rs arbitrate): each cycle this fraction of the cache's free accept slots
    //   goes to this stack's own cores, the rest is split evenly between the other stacks with far requests waiting. A share
    //   nobody uses goes to whoever still has requests.
    pub home_share: f64, // DRAEM_HOME_SHARE, default 0.5
}

/// The configuration converted to core cycles.
#[derive(Clone, Debug)]
pub struct Cyc {
    pub hit: u64,
    pub far: u64, // one stack-to-stack hop
    pub io_half: f64,
    pub cl: f64,
    pub cwl: f64,
    pub rcd_rd: f64,
    pub rcd_wr: f64,
    pub rp: f64,
    pub ras: f64,
    pub wr: f64,
    pub burst: f64,    // cycles one line occupies a channel's data bus
    pub bw_bytes: u64, // k of the DRAM bandwidth cap
}

fn ns_to_cyc(ns: f64, f: f64) -> f64 {
    ns * f
}

impl MemConfig {
    pub(super) fn base(profile: &str) -> MemConfig {
        // Cache defaults: 4096 sets x 16 ways x 64 B = 4 MB per stack (32 MB chip), 10 ns hit (estimate).
        let mut c = MemConfig {
            profile: profile.to_string(),
            freq_ghz: 2.0,
            sets: 4096,
            ways: 16,
            line: 64,
            hit_ns: 10.0,
            atomic_extra_cycles: 1,
            ports: 128, // AI [133] (Alex): rough design, real caches coalesce heavily
            mshrs: 1 << 20, // AI [134] (Alex): effectively unlimited; this design has no traditional cache
            set_hash: true,
            channels: 32,
            banks: 16,
            row_bytes: 1024,
            channel_gbs: 25.6,
            t_cl: 12.5,
            t_cwl: 6.25,
            t_rcd_rd: 19.375,
            t_rcd_wr: 9.375,
            t_rp: 16.25,
            t_ras: 28.125,
            t_wr: 20.625,
            io_ns: 10.0,
            page: PagePolicy::Open,
            bw_gbs: 0.0,
            bw_window: 50,
            far_ns: 5.0,
            core_link_gbs: 2048.0, // AI [133]: ~128 8-byte requests/cycle at 2 GHz
            stack_link_gbs: 1024.0, // AI [133]: ~64 8-byte requests/cycle at 2 GHz
            req_hdr_bytes: 8,
            reply_bytes: 8,
            net_classes: 1,
            vnet_req_share: 0.5,
            home_share: 0.5, // AI [361]
        };
        let (kind, stacked) = match profile.strip_suffix("_stacked") {
            Some(k) => (k, true),
            None => (profile, false),
        };
        match kind {
            "hbm3" => {
                // One HBM3 stack per DRAEM stack: 16 channels x 2 pseudo-channels of 32 bits at 6.4 Gb/s = 819.2 GB/s.
                // Timings: Ramulator 2 preset HBM3_6400Mbps (tCK 0.625 ns; nCL 20, nRCDRD 31, nRCDWR 15, nRP 26,
                // nRAS 45, nWR 33, nCWL 10). Ramulator marks these as its own estimate. 16 banks per PC, 1 KB page.
                c.channels = 32;
                c.banks = 16;
                c.row_bytes = 1024;
                c.channel_gbs = 25.6;
                c.t_cl = 12.5;
                c.t_cwl = 6.25;
                c.t_rcd_rd = 19.375;
                c.t_rcd_wr = 9.375;
                c.t_rp = 16.25;
                c.t_ras = 28.125;
                c.t_wr = 20.625;
                c.io_ns = 10.0; // 2.5D interposer (estimate)
            }
            "gddr6" | "gddr6x" => {
                // Two x32 devices per DRAEM stack = 4 channels of 16 bits.
                // GDDR6 at 16 Gb/s = 32 GB/s per channel (128 GB/s per stack); GDDR6X (PAM4) at 21 Gb/s = 42 GB/s.
                // Timings: Samsung K4Z80325BC via Ramulator 2 preset GDDR6_14000_1350mV (tCK 0.572 ns; nCL 24,
                // nRCDRD 27, nRCDWR 16, nRP 27, nRAS 53, nWR 27, nCWL 6). 16 banks per channel, 2 KB page.
                // GDDR6X has no public timing table; the same array timings are assumed.
                c.channels = 4;
                c.banks = 16;
                c.row_bytes = 2048;
                c.channel_gbs = if kind == "gddr6x" { 42.0 } else { 32.0 };
                c.t_cl = 13.728;
                c.t_cwl = 3.432;
                c.t_rcd_rd = 15.444;
                c.t_rcd_wr = 9.152;
                c.t_rp = 15.444;
                c.t_ras = 30.316;
                c.t_wr = 15.444;
                c.io_ns = 20.0; // off-package PHY + board (estimate)
            }
            "gddr7" => {
                // AI [150] (Alex): RTX 5090-class GDDR7. Two x32 devices per DRAEM stack; each GDDR7 device has 4 independent
                // x8 channels (GDDR6: 2 x16), so 8 channels of 8 bits per stack. PAM3 at 28 Gb/s = 28 GB/s per channel
                // (224 GB/s per stack, 1792 GB/s over 8 stacks = the 5090's 512-bit bus).
                // No public GDDR7 timing table: banks, page size and array timings are assumed equal to the GDDR6 preset above.
                c.channels = 8;
                c.banks = 16;
                c.row_bytes = 2048;
                c.channel_gbs = 28.0;
                c.t_cl = 13.728;
                c.t_cwl = 3.432;
                c.t_rcd_rd = 15.444;
                c.t_rcd_wr = 9.152;
                c.t_rp = 15.444;
                c.t_ras = 30.316;
                c.t_wr = 15.444;
                c.io_ns = 20.0; // off-package PHY + board (estimate, same as GDDR6)
            }
            "ddr5" => {
                // One DDR5-6400 DIMM per DRAEM stack = 2 sub-channels of 32 bits = 25.6 GB/s each.
                // JEDEC DDR5-6400B: CL52-52-52 (16.25 ns), tRAS 32 ns, tWR 30 ns, CWL = CL-2.
                // 32 banks (8 groups x 4), 1 KB page per x8 device x 4 devices = 4 KB row per sub-channel.
                c.channels = 2;
                c.banks = 32;
                c.row_bytes = 4096;
                c.channel_gbs = 25.6;
                c.t_cl = 16.25;
                c.t_cwl = 15.625;
                c.t_rcd_rd = 16.25;
                c.t_rcd_wr = 16.25;
                c.t_rp = 16.25;
                c.t_ras = 32.0;
                c.t_wr = 30.0;
                c.io_ns = 20.0; // off-package PHY + DIMM (estimate)
            }
            "lpddr5x" => {
                // AI [296] (Alex): LPDDR5X-8533. One x64 package per DRAEM stack = 4 channels of 16 bits at 8.533 Gb/s =
                // 17.07 GB/s per channel (68.3 GB/s per stack, 546 GB/s over 8 stacks = a 512-bit bus).
                // No Ramulator 2 LPDDR5X preset: JEDEC-style LPDDR5X-8533 values (CK 1066 MHz, WCK 4:1), estimates:
                // RL 20 nCK (18.75 ns), WL 10 nCK (9.375 ns), tRCD 18 ns, tRPpb 18 ns, tRAS 42 ns, tWR 34 ns.
                // 16 banks (4 bank groups x 4), 2 KB page per x16 channel.
                c.channels = 4;
                c.banks = 16;
                c.row_bytes = 2048;
                c.channel_gbs = 17.066;
                c.t_cl = 18.75;
                c.t_cwl = 9.375;
                c.t_rcd_rd = 18.0;
                c.t_rcd_wr = 18.0;
                c.t_rp = 18.0;
                c.t_ras = 42.0;
                c.t_wr = 34.0;
                c.io_ns = 15.0; // on-package LPDDR next to the die (estimate; GDDR6 and DDR5 off-package use 20)
            }
            other => panic!("Unknown DRAEM_MEM_PROFILE '{}'. Use hbm3, gddr6, gddr6x, gddr7, ddr5 or lpddr5x, optionally with _stacked", other),
        }
        if stacked {
            // DRAM 3D-stacked on the logic die: same array timings and bandwidth, but no off-package PHY / board
            // flight time. Interface round trip estimated at 4 ns.
            c.io_ns = 4.0;
        }
        c
    }

    /// The profile named by DRAEM_MEM_PROFILE (default hbm3), then any per-field overrides from the environment.
    pub fn from_env() -> MemConfig {
        fn env_f(k: &str) -> Option<f64> {
            std::env::var(k).ok().and_then(|v| v.trim().parse().ok())
        }
        fn env_u(k: &str) -> Option<usize> {
            std::env::var(k).ok().and_then(|v| v.trim().parse().ok())
        }
        let profile = std::env::var("DRAEM_MEM_PROFILE").ok().map(|s| s.trim().to_lowercase()).filter(|s| !s.is_empty()).unwrap_or("hbm3".to_string());
        let mut c = MemConfig::base(&profile);
        if let Some(v) = env_f("DRAEM_FREQ_GHZ") { c.freq_ghz = v; }
        if let Ok(v) = std::env::var("DRAEM_CACHE") {
            // "sets,ways,line"
            let p: Vec<usize> = v.split(',').filter_map(|s| s.trim().parse().ok()).collect();
            assert!(p.len() == 3, "DRAEM_CACHE must be sets,ways,line");
            c.sets = p[0];
            c.ways = p[1];
            c.line = p[2];
        }
        if let Some(v) = env_f("DRAEM_CACHE_HIT_NS") { c.hit_ns = v; }
        if let Some(v) = env_u("DRAEM_CACHE_PORTS") { c.ports = v; }
        if let Some(v) = env_u("DRAEM_CACHE_MSHRS") { c.mshrs = v; }
        if let Some(v) = env_u("DRAEM_CACHE_HASH") { c.set_hash = v != 0; }
        if let Some(v) = env_u("DRAEM_CHANNELS") { c.channels = v; }
        if let Some(v) = env_u("DRAEM_BANKS") { c.banks = v; }
        if let Some(v) = env_u("DRAEM_ROW_BYTES") { c.row_bytes = v; }
        if let Some(v) = env_f("DRAEM_CHANNEL_GBS") { c.channel_gbs = v; }
        if let Some(v) = env_f("DRAEM_IO_NS") { c.io_ns = v; }
        if let Some(v) = env_f("DRAEM_FAR_NS") { c.far_ns = v; }
        if let Some(v) = env_f("DRAEM_BW_GBS") { c.bw_gbs = v; }
        if let Some(v) = env_u("DRAEM_BW_WINDOW") { c.bw_window = v; }
        if let Some(v) = env_f("DRAEM_CORE_LINK_GBS") { c.core_link_gbs = v; }
        if let Some(v) = env_f("DRAEM_STACK_LINK_GBS") { c.stack_link_gbs = v; }
        if let Ok(v) = std::env::var("DRAEM_NET_CLASSES") { // AI [307]
            c.net_classes = match v.trim().to_lowercase().as_str() {
                "" | "vnet" => 1,
                "dual" => 2,
                "shared" => panic!("DRAEM_NET_CLASSES=shared was removed in [308] (requests and replies on one queue could starve each other). Use vnet or dual"),
                o => panic!("Unknown DRAEM_NET_CLASSES '{}'. Use vnet or dual", o),
            };
        }
        if let Some(v) = env_f("DRAEM_HOME_SHARE") { assert!((0.0..=1.0).contains(&v), "DRAEM_HOME_SHARE must be in [0, 1]"); c.home_share = v; } // AI [361]
        if let Some(v) = env_f("DRAEM_VNET_REQ_SHARE") { assert!(v > 0.0 && v < 1.0, "DRAEM_VNET_REQ_SHARE must be in (0, 1)"); c.vnet_req_share = v; }
        if let Ok(v) = std::env::var("DRAEM_PAGE") {
            c.page = match v.trim().to_lowercase().as_str() {
                "open" => PagePolicy::Open,
                "closed" | "close" => PagePolicy::Closed,
                o => panic!("DRAEM_PAGE must be open or closed, got {}", o),
            };
        }
        c.validate();
        c
    }

    pub(super) fn validate(&self) {
        assert!(self.ways.is_power_of_two() && self.ways <= 64, "cache ways must be a power of 2 (tree-PLRU), <= 64");
        assert!(self.sets >= 1 && self.line.is_power_of_two() && self.line >= 4, "bad cache geometry");
        assert!(self.row_bytes % self.line == 0, "row size must be a multiple of the line size");
        assert!(self.channels >= 1 && self.banks >= 1 && self.ports >= 1 && self.mshrs >= 1);
        for (name, g) in [("DRAEM_CORE_LINK_GBS", self.core_link_gbs), ("DRAEM_STACK_LINK_GBS", self.stack_link_gbs)] {
            if g > 0.0 {
                let k = (g / self.freq_ghz * self.bw_window as f64).floor() as u64;
                assert!(k >= self.req_hdr_bytes + 4, "{} too small for one message per window ({} B per {} cycles)", name, k, self.bw_window);
            }
        }
        if self.stack_link_gbs > 0.0 { // AI [308]: each class's own window must hold its largest message, or that class could never be served
            for (name, f, m) in [("request", self.req_frac(), self.req_hdr_bytes + 4), ("reply", self.rep_frac(), self.reply_bytes)] {
                let k = (self.stack_link_gbs * f / self.freq_ghz * self.bw_window as f64).floor() as u64;
                assert!(k >= m, "{} class of DRAEM_STACK_LINK_GBS too small for one message per window ({} B per {} cycles, message {} B); raise DRAEM_STACK_LINK_GBS or DRAEM_BW_WINDOW, or change DRAEM_VNET_REQ_SHARE", name, k, self.bw_window, m);
            }
        }
        let k = self.cyc().bw_bytes;
        assert!(k >= self.line as u64, "bandwidth window too small: k = {} bytes < one line ({} B); raise DRAEM_BW_WINDOW", k, self.line);
    }

    /// AI [307]: fraction of stack_link_gbs each class's router ports get: vnet share / 1 - share, dual 1 / 1.
    pub fn req_frac(&self) -> f64 { if self.net_classes == 1 { self.vnet_req_share } else { 1.0 } }
    pub fn rep_frac(&self) -> f64 { if self.net_classes == 1 { 1.0 - self.vnet_req_share } else { 1.0 } }

    /// Bandwidth cap in GB/s; 0 means "sum of the channel peaks".
    pub fn eff_bw(&self) -> f64 {
        if self.bw_gbs > 0.0 { self.bw_gbs } else { self.channel_gbs * self.channels as f64 }
    }

    pub fn cyc(&self) -> Cyc {
        let f = self.freq_ghz;
        Cyc {
            hit: ns_to_cyc(self.hit_ns, f).ceil().max(1.0) as u64,
            far: ns_to_cyc(self.far_ns, f).ceil() as u64,
            io_half: ns_to_cyc(self.io_ns, f) / 2.0,
            cl: ns_to_cyc(self.t_cl, f),
            cwl: ns_to_cyc(self.t_cwl, f),
            rcd_rd: ns_to_cyc(self.t_rcd_rd, f),
            rcd_wr: ns_to_cyc(self.t_rcd_wr, f),
            rp: ns_to_cyc(self.t_rp, f),
            ras: ns_to_cyc(self.t_ras, f),
            wr: ns_to_cyc(self.t_wr, f),
            // bytes / (GB/s) = ns; * GHz = cycles
            burst: self.line as f64 / self.channel_gbs * f,
            bw_bytes: (self.eff_bw() / f * self.bw_window as f64).floor() as u64,
        }
    }

    /// The MEMCFG startup line.
    pub fn describe(&self) -> String {
        let y = self.cyc();
        format!(
            "MEMCFG profile {} freq {} GHz | cache {} sets x {} ways x {} B = {} KB/stack, hit {} ns = {} cyc, ports {}/cyc, mshrs {} | \
             DRAM {} ch x {} banks, row {} B, {} GB/s/ch, page {:?}, tCL {:.1} tCWL {:.1} tRCDrd {:.1} tRCDwr {:.1} tRP {:.1} tRAS {:.1} tWR {:.1} cyc, \
             burst {:.2} cyc/line, io round trip {} ns | DRAM BW cap {} GB/s = {} B per {} cyc | far link {} ns = {} cyc each way | \
             core link cap {} GB/s, stack link cap {} GB/s per direction (0 = none), msgs: request {}+4 B, reply {} B | requests / replies on the stack links: {} | \
             cache arbiter: home share {:.2}, the rest split between the far stacks with requests waiting",
            self.profile, self.freq_ghz, self.sets, self.ways, self.line, self.sets * self.ways * self.line / 1024, self.hit_ns, y.hit,
            self.ports, self.mshrs, self.channels, self.banks, self.row_bytes, self.channel_gbs, self.page, y.cl, y.cwl, y.rcd_rd, y.rcd_wr,
            y.rp, y.ras, y.wr, y.burst, self.io_ns, self.eff_bw(), y.bw_bytes, self.bw_window, self.far_ns, y.far,
            self.core_link_gbs, self.stack_link_gbs, self.req_hdr_bytes, self.reply_bytes,
            match self.net_classes { 1 => format!("vnet (one link, {:.0}% requests / {:.0}% replies)", self.vnet_req_share * 100.0, (1.0 - self.vnet_req_share) * 100.0), _ => "dual (separate request and reply networks, full bandwidth each)".to_string() }
                + &(if topo().map_or(false, |t| t.ring) { format!(", per-cycle round-robin router ports (fair per input), ring links: 2 dateline VCs x {} / {} slots (requests / replies), unbounded entry", ring_slots(self, 0), ring_slots(self, 1)) } else { ", per-cycle round-robin router ports (fair per input), unbounded buffers".to_string() }),
            self.home_share
        )
    }
}

static MEM_CFG: OnceLock<MemConfig> = OnceLock::new();

/// The process-wide configuration (read from the environment on first use).
pub fn cfg() -> &'static MemConfig {
    MEM_CFG.get_or_init(MemConfig::from_env)
}
