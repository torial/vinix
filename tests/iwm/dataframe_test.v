// SPDX-License-Identifier: ISC
// M4, part four: data frames between the air and Ethernet. The expected bytes are typed by hand
// from the standard's layouts (the 24-byte data header, the QoS control field, RFC 1042 LLC), not
// read back from the converters. Every way a frame can be dropped has a test that gives a frame
// meant to fail in exactly that way, so a counter that names a reason can be believed.
module iwm

// A frame from the access point (bss 7) to this station, sent by the host 01:02:03:04:05:06,
// carrying IPv4 (type 0x0800), sequence number 1.
fn rx_base(payload []u8) []u8 {
	mut f := [u8(0x08), 0x02, 0, 0]
	f << model_mac[..]
	f << bss(7)
	f << [u8(1), 2, 3, 4, 5, 6]
	f << [u8(0x10), 0x00]
	f << [u8(0xaa), 0xaa, 3, 0, 0, 0, 0x08, 0x00]
	f << payload
	return f
}

fn rx_run(f []u8) ([]u8, RxDrop) {
	mut out := [eth_slot_bytes]u8{}
	n, why := data_to_ethernet(f.data, u32(f.len), bssid_arr(7), mac_arr(), &out[0], u32(eth_slot_bytes))
	return out[..int(n)].clone(), why
}

fn dropped(f []u8) RxDrop {
	_, why := rx_run(f)
	return why
}

fn test_a_plain_data_frame_becomes_the_ethernet_frame_it_carried() {
	eth, why := rx_run(rx_base([u8(0xde), 0xad, 0xbe, 0xef, 0x42]))
	assert why == .none
	mut want := model_mac[..].clone() // destination
	want << [u8(1), 2, 3, 4, 5, 6] // source: address 3, not the access point's
	want << [u8(0x08), 0x00] // the type from the LLC header
	want << [u8(0xde), 0xad, 0xbe, 0xef, 0x42]
	assert eth == want
}

fn test_a_frame_with_no_payload_gives_a_bare_ethernet_header() {
	eth, why := rx_run(rx_base([]))
	assert why == .none
	assert eth.len == 14
}

fn test_a_qos_data_frame_has_a_two_byte_control_field_before_the_llc_header() {
	mut f := [u8(0x88), 0x02, 0, 0]
	f << model_mac[..]
	f << bss(7)
	f << [u8(1), 2, 3, 4, 5, 6]
	f << [u8(0x10), 0x00]
	f << [u8(0x05), 0x00] // QoS control: TID 5, no aggregate
	f << [u8(0xaa), 0xaa, 3, 0, 0, 0, 0x86, 0xdd, 0x60, 0x01]
	eth, why := rx_run(f)
	assert why == .none
	assert eth[12..] == [u8(0x86), 0xdd, 0x60, 0x01]
	assert eth.len == 14 + 2
}

fn test_a_qos_frame_with_an_ht_control_field_has_four_more_header_bytes() {
	mut f := [u8(0x88), 0x82, 0, 0] // QoS data, FromDS, order bit
	f << model_mac[..]
	f << bss(7)
	f << [u8(1), 2, 3, 4, 5, 6]
	f << [u8(0x10), 0x00]
	f << [u8(0x00), 0x00] // QoS control
	f << [u8(0x11), 0x22, 0x33, 0x44] // HT control
	f << [u8(0xaa), 0xaa, 3, 0, 0, 0, 0x08, 0x06, 0x99]
	eth, why := rx_run(f)
	assert why == .none
	assert eth[12..] == [u8(0x08), 0x06, 0x99]
}

fn test_a_group_addressed_frame_is_taken_and_one_for_another_station_is_not() {
	mut f := rx_base([u8(7)])
	for i in 4 .. 10 { f[i] = 0xff }
	eth, why := rx_run(f)
	assert why == .none
	assert eth[..6] == [u8(0xff), 0xff, 0xff, 0xff, 0xff, 0xff]
	mut g := rx_base([u8(7)])
	g[9] ^= 0x01 // a unicast address that is not ours
	assert dropped(g) == .not_for_us
	mut m := rx_base([u8(7)])
	m[4] = 0x01 // a multicast address
	assert dropped(m) == .none
}

fn test_the_bridge_tunnel_code_is_taken_and_other_codes_are_not() {
	mut f := rx_base([u8(1)])
	f[29] = 0xf8 // 802.1H bridge tunnel
	assert dropped(f) == .none
	f[29] = 0x01
	assert dropped(f) == .no_snap
	f[29] = 0
	f[28] = 0x01
	assert dropped(f) == .no_snap
}

fn test_every_way_to_be_dropped_has_its_own_name() {
	mut f := rx_base([u8(1), 2, 3])
	assert dropped(f[..23]) == .short
	assert dropped(f[..24]) == .short // a header and nothing else
	assert dropped(f[..31]) == .short // an LLC header cut short
	// Another protocol version, a management frame (a beacon) and a control frame (an ACK).
	mut v := f.clone()
	v[0] = 0x09
	assert dropped(v) == .not_data
	v[0] = 0x80
	assert dropped(v) == .not_data
	v[0] = 0xd4
	assert dropped(v) == .not_data
	// Data subtypes that carry no payload, or the contention-free forms.
	v[0] = 0x48 // null function
	assert dropped(v) == .other_subtype
	v[0] = 0x18 // data + CF-ack
	assert dropped(v) == .other_subtype
	v[0] = 0xc8 // QoS null
	assert dropped(v) == .other_subtype
	// The distribution system bits: only FromDS alone is right.
	mut d := f.clone()
	d[1] = 0x01
	assert dropped(d) == .wrong_direction // to the access point
	d[1] = 0x03
	assert dropped(d) == .wrong_direction // a bridge frame between access points
	d[1] = 0x00
	assert dropped(d) == .wrong_direction // ad hoc
	mut b := f.clone()
	b[15] ^= 0x01 // sent by another access point
	assert dropped(b) == .wrong_bss
	mut s := f.clone()
	for i in 0 .. 6 { s[16 + i] = model_mac[i] } // the original source is this station
	assert dropped(s) == .own_source
	mut p := f.clone()
	p[1] |= 0x40
	assert dropped(p) == .protected
	mut g := f.clone()
	g[1] |= 0x04
	assert dropped(g) == .fragment // more fragments follow
	mut h := f.clone()
	h[22] = 0x11 // sequence 1, fragment 1
	assert dropped(h) == .fragment
	mut a := [u8(0x88), 0x02, 0, 0]
	a << model_mac[..]
	a << bss(7)
	a << [u8(1), 2, 3, 4, 5, 6]
	a << [u8(0x10), 0x00]
	a << [u8(0x80), 0x00] // QoS control with the A-MSDU bit
	a << [u8(0xaa), 0xaa, 3, 0, 0, 0, 0x08, 0x00, 1]
	assert dropped(a) == .amsdu
	mut l := f.clone()
	l[24] = 0xab
	assert dropped(l) == .no_snap
	l[24] = 0xaa
	l[26] = 0x13
	assert dropped(l) == .no_snap
}

fn test_a_frame_that_breaks_two_rules_is_named_for_the_first_in_the_order() {
	mut f := rx_base([u8(1)])
	f[1] |= 0x40 | 0x04 // protected and fragmented
	assert dropped(f) == .protected
	f[15] ^= 0x01 // and from another access point as well
	assert dropped(f) == .wrong_bss
	f[1] = 0x00 // and not even from the access point's direction
	assert dropped(f) == .wrong_direction
}

fn test_a_frame_too_big_for_the_slot_is_dropped_not_cut() {
	mut out := [100]u8{}
	f := rx_base([]u8{len: 100})
	_, why := data_to_ethernet(f.data, u32(f.len), bssid_arr(7), mac_arr(), &out[0], 100)
	assert why == .oversize
	_, ok := data_to_ethernet(f.data, u32(f.len), bssid_arr(7), mac_arr(), &out[0], 114)
	assert ok == .none
	// The biggest ordinary frame: a 1500-byte payload.
	big := rx_base([]u8{len: 1500})
	eth, w := rx_run(big)
	assert w == .none && eth.len == 1514
}

fn test_a_converter_writes_nothing_for_a_frame_it_drops() {
	mut out := [64]u8{}
	for i in 0 .. 64 { out[i] = 0x5a }
	mut f := rx_base([u8(1)])
	f[1] |= 0x40
	n, why := data_to_ethernet(f.data, u32(f.len), bssid_arr(7), mac_arr(), &out[0], 64)
	assert n == 0 && why == .protected
	for i in 0 .. 64 { assert out[i] == 0x5a }
}

// ---- Ethernet to the air ----

fn test_an_ethernet_frame_is_wrapped_for_the_access_point() {
	mut eth := bss(9) // the destination
	eth << model_mac[..] // the source: this station
	eth << [u8(0x08), 0x00, 0xde, 0xad]
	mut out := [data_scratch_bytes]u8{}
	n, why := ethernet_to_data(eth.data, u32(eth.len), bssid_arr(7), mac_arr(), &out[0], u32(data_scratch_bytes))
	assert why == .none
	// To the distribution system: control 0x0108, no duration, the access point, this station,
	// the destination, no sequence control (the card numbers the frame), then the LLC header.
	mut want := [u8(0x08), 0x01, 0, 0]
	want << bss(7)
	want << model_mac[..]
	want << bss(9)
	want << [u8(0), 0]
	want << [u8(0xaa), 0xaa, 3, 0, 0, 0, 0x08, 0x00]
	want << [u8(0xde), 0xad]
	assert out[..int(n)] == want
}

fn test_a_bare_ethernet_header_is_sent_with_no_payload() {
	mut eth := bss(9)
	eth << model_mac[..]
	eth << [u8(0x88), 0xb5]
	mut out := [data_scratch_bytes]u8{}
	n, why := ethernet_to_data(eth.data, u32(eth.len), bssid_arr(7), mac_arr(), &out[0], u32(data_scratch_bytes))
	assert why == .none && n == 32
	assert out[30] == 0x88 && out[31] == 0xb5
}

fn test_the_ethernet_side_refuses_what_cannot_be_sent() {
	mut out := [data_scratch_bytes]u8{}
	mut eth := bss(9)
	eth << model_mac[..]
	eth << [u8(0x08), 0x00, 1, 2, 3]
	_, short := ethernet_to_data(eth.data, 13, bssid_arr(7), mac_arr(), &out[0], u32(data_scratch_bytes))
	assert short == .short
	// A frame whose source is not this station cannot be carried by a station's own address.
	mut other := eth.clone()
	other[11] ^= 0x01
	_, source := ethernet_to_data(other.data, u32(other.len), bssid_arr(7), mac_arr(), &out[0], u32(data_scratch_bytes))
	assert source == .wrong_source
	// Too big for the buffer it is given: refused, never cut.
	// 17 bytes of Ethernet frame: a 3-byte payload, so 24 + 8 + 3 on the air.
	_, big := ethernet_to_data(eth.data, u32(eth.len), bssid_arr(7), mac_arr(), &out[0], 34)
	assert big == .oversize
	n, fits := ethernet_to_data(eth.data, u32(eth.len), bssid_arr(7), mac_arr(), &out[0], 35)
	assert fits == .none && n == 35
	// The biggest ordinary frame (a 1500-byte payload) fits the scratch buffer with room to spare.
	mut jumbo := bss(9)
	jumbo << model_mac[..]
	jumbo << []u8{len: 1502}
	n2, jw := ethernet_to_data(jumbo.data, u32(jumbo.len), bssid_arr(7), mac_arr(), &out[0], u32(data_scratch_bytes))
	assert jw == .none && n2 == 24 + 8 + 1500
}

fn test_a_null_frame_is_a_header_to_the_access_point() {
	mut out := [24]u8{}
	assert null_data_frame(bssid_arr(7), mac_arr(), &out[0]) == 24
	mut want := [u8(0x48), 0x01, 0, 0]
	want << bss(7)
	want << model_mac[..]
	want << bss(7)
	want << [u8(0), 0]
	assert out[..] == want
}

fn test_what_one_side_sends_the_other_reads_back() {
	// An Ethernet frame sent to the access point and relayed by it back (the destination is another
	// station, so the access point sends it from itself with the destination first) round-trips.
	mut eth := bss(9)
	eth << model_mac[..]
	eth << [u8(0x08), 0x00]
	eth << []u8{len: 120}
	mut sent := [data_scratch_bytes]u8{}
	n, _ := ethernet_to_data(eth.data, u32(eth.len), bssid_arr(7), mac_arr(), &sent[0], u32(data_scratch_bytes))
	// The access point's copy to bss(9): FromDS, the destination, the access point, the original source.
	mut relay := [u8(0x08), 0x02, 0, 0]
	relay << bss(9)
	relay << bss(7)
	relay << model_mac[..]
	relay << [u8(0), 0]
	relay << sent[24..int(n)]
	mut out := [eth_slot_bytes]u8{}
	// Heard by that other station, whose address is bss(9).
	m, why := data_to_ethernet(relay.data, u32(relay.len), bssid_arr(7), bssid_arr(9), &out[0], u32(eth_slot_bytes))
	assert why == .none
	assert out[..int(m)] == eth
}
