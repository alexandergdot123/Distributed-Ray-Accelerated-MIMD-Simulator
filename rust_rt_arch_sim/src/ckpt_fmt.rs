// AI [ckpt] (Alex): byte format for checkpoints. A record is a list of named fields; each field is a byte payload. Restore looks
//   fields up by name, so a field that no longer exists in the code is ignored and a field missing from an old checkpoint keeps
//   the value the freshly built simulator gave it. Payloads are little-endian.
//
//   record  = u32 field_count, field*
//   field   = u8 name_len, name bytes, u32 payload_len, payload

use std::collections::HashMap;

#[derive(Default)]
pub struct P {
    pub b: Vec<u8>,
}
impl P {
    pub fn new() -> P { P { b: Vec::new() } }
    pub fn u8(&mut self, v: u8) -> &mut Self { self.b.push(v); self }
    pub fn i8(&mut self, v: i8) -> &mut Self { self.b.push(v as u8); self }
    pub fn bool(&mut self, v: bool) -> &mut Self { self.b.push(v as u8); self }
    pub fn u16(&mut self, v: u16) -> &mut Self { self.b.extend_from_slice(&v.to_le_bytes()); self }
    pub fn u32(&mut self, v: u32) -> &mut Self { self.b.extend_from_slice(&v.to_le_bytes()); self }
    pub fn i32(&mut self, v: i32) -> &mut Self { self.b.extend_from_slice(&v.to_le_bytes()); self }
    pub fn u64(&mut self, v: u64) -> &mut Self { self.b.extend_from_slice(&v.to_le_bytes()); self }
    pub fn usize(&mut self, v: usize) -> &mut Self { self.u64(v as u64) }
    pub fn f64(&mut self, v: f64) -> &mut Self { self.u64(v.to_bits()) }
    pub fn bytes(&mut self, v: &[u8]) -> &mut Self { self.u64(v.len() as u64); self.b.extend_from_slice(v); self }
    pub fn str(&mut self, v: &str) -> &mut Self { self.bytes(v.as_bytes()) }
    pub fn vu32(&mut self, v: &[u32]) -> &mut Self { self.u64(v.len() as u64); for x in v { self.u32(*x); } self }
    pub fn vu64(&mut self, v: &[u64]) -> &mut Self { self.u64(v.len() as u64); for x in v { self.u64(*x); } self }
    pub fn vusize(&mut self, v: &[usize]) -> &mut Self { self.u64(v.len() as u64); for x in v { self.usize(*x); } self }
    pub fn vbool(&mut self, v: &[bool]) -> &mut Self { self.u64(v.len() as u64); for x in v { self.bool(*x); } self }
    pub fn opt_u64(&mut self, v: Option<u64>) -> &mut Self { match v { Some(x) => { self.u8(1); self.u64(x) } None => self.u8(0) } }
}

pub struct C<'a> {
    b: &'a [u8],
    i: usize,
}
impl<'a> C<'a> {
    pub fn new(b: &'a [u8]) -> C<'a> { C { b, i: 0 } }
    pub fn left(&self) -> usize { self.b.len() - self.i }
    fn take(&mut self, n: usize) -> &'a [u8] {
        assert!(self.i + n <= self.b.len(), "checkpoint payload too short");
        let s = &self.b[self.i..self.i + n];
        self.i += n;
        s
    }
    pub fn u8(&mut self) -> u8 { self.take(1)[0] }
    pub fn i8(&mut self) -> i8 { self.take(1)[0] as i8 }
    pub fn bool(&mut self) -> bool { self.take(1)[0] != 0 }
    pub fn u16(&mut self) -> u16 { u16::from_le_bytes(self.take(2).try_into().unwrap()) }
    pub fn u32(&mut self) -> u32 { u32::from_le_bytes(self.take(4).try_into().unwrap()) }
    pub fn i32(&mut self) -> i32 { i32::from_le_bytes(self.take(4).try_into().unwrap()) }
    pub fn u64(&mut self) -> u64 { u64::from_le_bytes(self.take(8).try_into().unwrap()) }
    pub fn usize(&mut self) -> usize { self.u64() as usize }
    pub fn f64(&mut self) -> f64 { f64::from_bits(self.u64()) }
    pub fn bytes(&mut self) -> &'a [u8] { let n = self.u64() as usize; self.take(n) }
    pub fn str(&mut self) -> String { String::from_utf8_lossy(self.bytes()).into_owned() }
    pub fn vu32(&mut self) -> Vec<u32> { let n = self.u64() as usize; (0..n).map(|_| self.u32()).collect() }
    pub fn vu64(&mut self) -> Vec<u64> { let n = self.u64() as usize; (0..n).map(|_| self.u64()).collect() }
    pub fn vusize(&mut self) -> Vec<usize> { let n = self.u64() as usize; (0..n).map(|_| self.usize()).collect() }
    pub fn vbool(&mut self) -> Vec<bool> { let n = self.u64() as usize; (0..n).map(|_| self.bool()).collect() }
    pub fn opt_u64(&mut self) -> Option<u64> { if self.u8() != 0 { Some(self.u64()) } else { None } }
}

/// One record being written.
pub struct Rec {
    n: u32,
    body: Vec<u8>,
}
impl Rec {
    pub fn new() -> Rec { Rec { n: 0, body: Vec::new() } }
    pub fn put(&mut self, name: &str, p: P) {
        assert!(name.len() < 256);
        self.n += 1;
        self.body.push(name.len() as u8);
        self.body.extend_from_slice(name.as_bytes());
        self.body.extend_from_slice(&(p.b.len() as u32).to_le_bytes());
        self.body.extend_from_slice(&p.b);
    }
    /// shorthand: build the payload with a closure
    pub fn f(&mut self, name: &str, fill: impl FnOnce(&mut P)) {
        let mut p = P::new();
        fill(&mut p);
        self.put(name, p);
    }
    pub fn write_to(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(&self.n.to_le_bytes());
        out.extend_from_slice(&self.body);
    }
}

/// One record being read: field name -> payload.
pub struct RecR<'a> {
    pub m: HashMap<&'a str, &'a [u8]>,
}
impl<'a> RecR<'a> {
    /// parse one record starting at c, advancing c past it
    pub fn read(c: &mut C<'a>) -> RecR<'a> {
        let n = c.u32();
        let mut m = HashMap::with_capacity(n as usize);
        for _ in 0..n {
            let ln = c.u8() as usize;
            let name = std::str::from_utf8(c.take(ln)).unwrap_or("?");
            let pl = c.u32() as usize;
            let p = c.take(pl);
            m.insert(name, p);
        }
        RecR { m }
    }
    /// run `f` on the field's payload if the checkpoint has it
    pub fn g(&self, name: &str, f: impl FnOnce(&mut C<'a>)) -> bool {
        if let Some(p) = self.m.get(name) {
            let mut c = C::new(p);
            f(&mut c);
            true
        } else {
            false
        }
    }
    pub fn has(&self, name: &str) -> bool { self.m.contains_key(name) }
}
