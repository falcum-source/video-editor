//! CRC-32 (IEEE, as zip and PNG use it; the same as `Zip.checksum` in the Swift core).

pub fn checksum(data: &[u8]) -> u32 {
    let mut crc = Crc32::new();
    crc.update(data);
    crc.finish()
}

pub struct Crc32 { value: u32 }

impl Crc32 {
    pub fn new() -> Crc32 { Crc32 { value: 0xFFFF_FFFF } }
    pub fn update(&mut self, data: &[u8]) {
        let table = table();
        for &b in data { self.value = table[((self.value ^ b as u32) & 0xFF) as usize] ^ (self.value >> 8); }
    }
    pub fn finish(&self) -> u32 { self.value ^ 0xFFFF_FFFF }
}

impl Default for Crc32 { fn default() -> Self { Crc32::new() } }

fn table() -> &'static [u32; 256] {
    static TABLE: std::sync::OnceLock<[u32; 256]> = std::sync::OnceLock::new();
    TABLE.get_or_init(|| {
        let mut t = [0u32; 256];
        for (i, v) in t.iter_mut().enumerate() {
            let mut c = i as u32;
            for _ in 0..8 { c = if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 }; }
            *v = c;
        }
        t
    })
}

#[cfg(test)]
mod tests {
    #[test]
    fn known_values() {
        assert_eq!(super::checksum(b""), 0);
        assert_eq!(super::checksum(b"123456789"), 0xCBF4_3926);
    }
}
