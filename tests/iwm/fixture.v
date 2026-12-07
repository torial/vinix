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

// Shared by the test files: each must build on its own, because V compiles
// them one at a time when a combined run fails.
fn pattern(size int, seed u8) []u8 {
	mut out := []u8{len: size}
	for i in 0 .. size { out[i] = u8(i * 7 + 3) ^ seed }
	return out
}

fn section_payload(devoff u32, data []u8) []u8 {
	mut out := le32_bytes([devoff])
	out << data
	return out
}

// An image shaped like the real 7260 one: three sections per image (two real,
// then the 0xffffcccc CPU separator), a PHY SKU, and the other metadata TLVs.
fn boot_fixture(big int) []u8 {
	mut out := fixture_header(0x11)
	fixture_tlv(mut out, 18, le32_bytes([u32(0x59fb4b7f)]))
	fixture_tlv(mut out, 23, le32_bytes([u32(0x00330018)]))
	fixture_tlv(mut out, 31, le32_bytes([u32(40)]))
	for kind in [u32(20), 19] {
		fixture_tlv(mut out, kind, section_payload(0x800000, pattern(5000, 1)))
		fixture_tlv(mut out, kind, section_payload(0, pattern(150000, 2)))
		// An extra section sits before the separator, where the loader will
		// reach it.
		if big > 0 && kind == 20 {
			fixture_tlv(mut out, kind, section_payload(0x1000, pattern(big, 4)))
		}
		fixture_tlv(mut out, kind, section_payload(0xffffcccc, pattern(32, 3)))
	}
	return out
}

fn boot_firmware(big int) Firmware {
	bytes := boot_fixture(big)
	return parse_firmware(fixture_blob(bytes)) or { panic('fixture image refused') }
}


// The boot fixture plus the default calibration triggers for the INIT image,
// which the PHY configuration command carries.
fn cmd_fixture(dqa bool) []u8 {
	mut out := boot_fixture(0)
	fixture_tlv(mut out, 22, le32_bytes([u32(1), 0x00001234, 0x00005678]))
	if dqa { fixture_tlv(mut out, 30, le32_bytes([u32(0), u32(1) << 12])) }
	return out
}

fn cmd_firmware(dqa bool) Firmware {
	bytes := cmd_fixture(dqa)
	return parse_firmware(fixture_blob(bytes)) or { panic('fixture image refused') }
}

fn alive_rig() (&Rig, Firmware) {
	mut rig := new_rig()
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	return rig, fw
}

fn clean(rig &Rig) {
	assert rig.card.rejected == 0, rig.card.reject_why
	assert rig.card.locked_prph == 0
	assert rig.nic.locks == 0
	assert rig.card.rx_dropped == 0
}


// A rig whose REGULAR image is alive with its command queue ready, the PHY
// database collected from the INIT image, the channel list read.
fn regular_rig() &Rig {
	mut rig := new_rig()
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	assert rig.nic.stage == .queue_ready
	return rig
}

fn configured_rig() &Rig {
	mut rig := regular_rig()
	assert rig.nic.configure_regular(), '${rig.nic.failure}'
	assert rig.nic.stage == .configured
	return rig
}

fn bss(n u8) []u8 { return [u8(0x02), 0x11, 0x22, 0x33, 0x44, n] }

fn (n &Nic) ssid_at(i int) string {
	mut s := []u8{}
	for k in 0 .. int(n.scan.networks[i].ssid_len) { s << n.scan.networks[i].ssid[k] }
	return s.bytestr()
}

fn (n &Nic) find_net(last_octet u8) int {
	for i in 0 .. n.scan.count {
		if n.scan.networks[i].bssid[5] == last_octet { return i }
	}
	return -1
}

fn counts_of(r &Rig, code u8) int {
	mut k := 0
	for c in r.card.commands { if c == code { k++ } }
	return k
}


// Little-endian reads from a byte slice, for the card model and the tests that read what the
// driver sent.
fn w16(b []u8, at int) u32 { return u32(b[at]) | u32(b[at + 1]) << 8 }

fn w32(b []u8, at int) u32 { return w16(b, at) | w16(b, at + 2) << 16 }

// ---- joining, shared by the join and transmit tests ----

fn ap_net(channel u16, last u8, rates []u8, interval u16) Network {
	mut n := Network{}
	b := bss(last)
	for i in 0 .. 6 { n.bssid[i] = b[i] }
	n.channel = channel
	n.beacon_interval = interval
	for i, r in rates { n.rates[i] = r }
	n.rate_count = u8(rates.len)
	for i, ch in 'guest'.bytes() { n.ssid[i] = ch }
	n.ssid_len = 5
	return n
}

// A typical 2.4 GHz access point: 1, 2, 5.5 and 11 Mb/s basic, the OFDM rates optional.
const typical_rates = [u8(0x82), 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24, 0x30, 0x48, 0x60, 0x6c]



fn joined_rig() (&Rig, int) {
	mut rig := configured_rig()
	before := rig.card.commands.len
	net := ap_net(6, 7, typical_rates, 100)
	assert rig.nic.join_contexts(&net), '${rig.nic.failure} ${rig.nic.join}'
	return rig, before
}

// The access point `ap_net` describes, switched on in the model: its address, name and rates.
fn start_ap(mut rig Rig, net &Network) {
	rig.card.ap_on = true
	rig.card.ap_bssid = []u8{len: 6}
	for i in 0 .. 6 { rig.card.ap_bssid[i] = net.bssid[i] }
	rig.card.ap_ssid = []u8{len: int(net.ssid_len)}
	for i in 0 .. int(net.ssid_len) { rig.card.ap_ssid[i] = net.ssid[i] }
	rig.card.ap_rates = []u8{len: int(net.rate_count)}
	for i in 0 .. int(net.rate_count) { rig.card.ap_rates[i] = net.rates[i] }
}

// A joined rig with that access point on the air.
fn ap_rig() (&Rig, Network) {
	mut rig := configured_rig()
	net := ap_net(6, 7, typical_rates, 100)
	assert rig.nic.join_contexts(&net), '${rig.nic.failure} ${rig.nic.join}'
	start_ap(mut rig, &net)
	return rig, net
}

// ---- the data path, shared by its test files ----

fn associate_rig(rig &Rig, net &Network) AssocResult {
	mut r := unsafe { rig }
	return r.nic.associate(net)
}

fn finish_rig(rig &Rig, net &Network, modify bool) bool {
	mut r := unsafe { rig }
	return r.nic.finish_association(net, modify)
}

// The station's address and the access point's as the fixed-size arrays the codec takes.
fn mac_arr() [6]u8 {
	mut m := [6]u8{}
	for i in 0 .. 6 { m[i] = model_mac[i] }
	return m
}

fn bssid_arr(last u8) [6]u8 {
	mut m := [6]u8{}
	b := bss(last)
	for i in 0 .. 6 { m[i] = b[i] }
	return m
}

// A rig whose station is associated to the modelled access point (which sent a beacon with a
// DTIM count of 1 and period of 2 on the way) and whose data path is up.
fn data_rig() (&Rig, Network) {
	mut rig, net := ap_rig()
	rig.card.ap_stamp = 7000
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated, '${rig.nic.assoc} ${rig.card.ap_ignored_why}'
	assert finish_rig(rig, &net, true), '${rig.nic.post} ${rig.nic.failure}'
	return rig, net
}

// Hand the frames the access point has queued to the driver, as the poll would.
fn deliver_rig(rig &Rig) {
	mut r := unsafe { rig }
	r.card.pump()
	_ = r.nic.poll_rx()
}
