// SPDX-License-Identifier: ISC
module iwm

fn fixture_blob(bytes []u8) Blob {
	return Blob{ data: bytes.data, len: u32(bytes.len) }
}

fn put_le32(mut out []u8, value u32) {
	for shift in [0, 8, 16, 24] { out << u8(value >> shift) }
}

// The fixed header: four zero bytes, "IWL\n", a 64-byte name, ver, build and
// eight ignored bytes.
fn fixture_header(ver u32) []u8 {
	mut out := []u8{}
	put_le32(mut out, 0)
	put_le32(mut out, 0x0a4c5749)
	mut name := 'fixture ucode'.bytes()
	for name.len < 64 { name << 0 }
	out << name
	put_le32(mut out, ver)
	put_le32(mut out, 0x1234)
	for _ in 0 .. 8 { out << 0 }
	return out
}

fn fixture_tlv(mut out []u8, kind u32, payload []u8) {
	put_le32(mut out, kind)
	put_le32(mut out, u32(payload.len))
	out << payload
	for out.len & 3 != 0 { out << 0 }
}

fn le32_bytes(values []u32) []u8 {
	mut out := []u8{}
	for v in values { put_le32(mut out, v) }
	return out
}

// A small image of the shape the real ones have. The last TLV is a multiple of
// four bytes long, so a prefix cannot end inside only padding.
fn fixture_image() []u8 {
	mut out := fixture_header(0x11000500)
	fixture_tlv(mut out, 18, le32_bytes([u32(0x00000003)]))
	fixture_tlv(mut out, 30, le32_bytes([u32(0), 0x00000005]))
	fixture_tlv(mut out, 29, le32_bytes([u32(0), 0x00004000]))
	fixture_tlv(mut out, 22, le32_bytes([u32(1), 7, 9]))
	fixture_tlv(mut out, 31, le32_bytes([u32(40)]))
	fixture_tlv(mut out, 48, [u8(1), 2, 3, 4, 5, 6, 7, 8])
	fixture_tlv(mut out, 20, le32_bytes([u32(0x00800000), 0xdeadbeef, 0xcafef00d]))
	fixture_tlv(mut out, 20, le32_bytes([u32(0x00c00000), 0x01020304]))
	fixture_tlv(mut out, 19, le32_bytes([u32(0x00400000), 0x11111111, 0x22222222]))
	return out
}
