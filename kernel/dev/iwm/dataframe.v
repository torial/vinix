// SPDX-License-Identifier: ISC
// Data frames between the air and the network stack: an 802.11 data frame with an LLC/SNAP
// header becomes an Ethernet frame, and the other way round. Pure functions that read their
// arguments and write one buffer, so a test can feed them any bytes and read the answer back.
//
// Only what an open (unencrypted) infrastructure station sees and sends:
//   - From the access point: ToDS 0, FromDS 1. Address 1 is the destination, address 2 the
//     access point, address 3 the original source. Plain data (subtype 0) or QoS data (subtype 8).
//   - To the access point: ToDS 1, FromDS 0. Address 1 is the access point, address 2 this
//     station, address 3 the destination. Always plain data (no QoS control field).
// Everything else is dropped, and each way of being dropped has its own name so a counter can say
// which one is happening (see RxDrop): silence and "heard but set aside" must not look alike.
//
// Left out on purpose, each a counted drop rather than a guess: protected frames (there is no
// key), fragments, A-MSDU aggregates, and anything whose LLC header is not RFC 1042 / 802.1H.
module iwm

pub const eth_header_bytes = 14
// One Ethernet frame as the network stack hands it over or takes it: a 1500-byte payload, a header
// and room for a VLAN tag, rounded up.
pub const eth_slot_bytes = 1536
const dot11_data_header = 24
const llc_snap_bytes = 8
const fc0_data = u8(0x08)
const fc0_qos_data = u8(0x88)
const fc0_null_function = u8(0x48)
const fc1_to_ds = u8(0x01)
const fc1_from_ds = u8(0x02)
const fc1_more_fragments = u8(0x04)
const fc1_retry = u8(0x08)
const fc1_protected = u8(0x40)
const fc1_order = u8(0x80)
const qos_amsdu_present = u8(0x80)

pub enum RxDrop {
	none            // the frame was converted
	short           // shorter than its own headers, or without a payload
	not_data        // another version or type: management and control frames are handled elsewhere
	other_subtype   // a data frame with no payload or a contention-free form: null, CF-poll and the like
	wrong_direction // not from a distribution system to a station (ToDS and FromDS must be 0 and 1)
	not_for_us      // addressed to another station (a group address or ours is expected)
	wrong_bss       // not sent by the access point we joined
	own_source      // our own frame, sent back by the access point (a broadcast it relayed)
	protected       // encrypted: there is no key
	fragment        // part of a fragmented frame
	amsdu           // an aggregate of several frames
	no_snap         // the LLC header is not an encapsulated Ethernet frame
	oversize        // the Ethernet frame would not fit the slot
}

pub const rx_drop_kinds = 13

pub enum EthRefuse {
	none
	short        // not even an Ethernet header
	oversize     // would not fit an 802.11 data frame slot
	wrong_source // the Ethernet source is not this station: a station frame carries its own address
}

fn same6(a &u8, at u32, b [6]u8) bool {
	for i in u32(0) .. 6 {
		if unsafe { a[at + i] } != b[i] { return false }
	}
	return true
}

fn copy6(dst &u8, at u32, src &u8, from u32) {
	for i in u32(0) .. 6 { unsafe { dst[at + i] = src[from + i] } }
}

// Convert the 802.11 data frame `f` (`flen` bytes, no FCS) from the access point `bssid`, received
// by the station `mac`, into an Ethernet frame in `out` (at most `out_max` bytes). Returns the
// Ethernet length and `.none`, or 0 and the reason it was dropped. The checks run in the order of
// the enum so the same bad frame always gets the same name.
pub fn data_to_ethernet(f &u8, flen u32, bssid [6]u8, mac [6]u8, out &u8, out_max u32) (u32, RxDrop) {
	if flen < dot11_data_header { return 0, .short }
	fc0 := unsafe { f[0] }
	fc1 := unsafe { f[1] }
	// Protocol version 0 (the low two bits) and type 2, data (the next two): a low nibble of 8.
	if fc0 & 0x0f != fc0_data { return 0, .not_data }
	qos := fc0 & 0xf0 == 0x80
	if fc0 & 0xf0 != 0x00 && !qos { return 0, .other_subtype }
	if fc1 & (fc1_to_ds | fc1_from_ds) != fc1_from_ds { return 0, .wrong_direction }
	group := unsafe { f[4] } & 1 != 0
	if !group && !same6(f, 4, mac) { return 0, .not_for_us }
	if !same6(f, 10, bssid) { return 0, .wrong_bss }
	if same6(f, 16, mac) { return 0, .own_source }
	if fc1 & fc1_protected != 0 { return 0, .protected }
	if fc1 & fc1_more_fragments != 0 || unsafe { f[22] } & 0x0f != 0 { return 0, .fragment }
	mut hdr := u32(dot11_data_header)
	if qos {
		hdr += 2
		if flen < hdr { return 0, .short }
		if unsafe { f[24] } & qos_amsdu_present != 0 { return 0, .amsdu }
		if fc1 & fc1_order != 0 { hdr += 4 } // an HT control field follows the QoS control
	}
	if flen < hdr + llc_snap_bytes { return 0, .short }
	// LLC: DSAP and SSAP 0xaa, control 3, then an organisation code of 0 (RFC 1042) or 0xf8 in the
	// last byte (802.1H bridge tunnel), then the Ethernet type.
	if unsafe { f[hdr] } != 0xaa || unsafe { f[hdr + 1] } != 0xaa || unsafe { f[hdr + 2] } != 0x03 ||
		unsafe { f[hdr + 3] } != 0 || unsafe { f[hdr + 4] } != 0 ||
		(unsafe { f[hdr + 5] } != 0 && unsafe { f[hdr + 5] } != 0xf8) {
		return 0, .no_snap
	}
	payload := flen - hdr - llc_snap_bytes
	total := u32(eth_header_bytes) + payload
	if total > out_max { return 0, .oversize }
	copy6(out, 0, f, 4)
	copy6(out, 6, f, 16)
	unsafe {
		out[12] = f[hdr + 6]
		out[13] = f[hdr + 7]
		if payload > 0 { C.memcpy(out + eth_header_bytes, f + hdr + llc_snap_bytes, payload) }
	}
	return total, .none
}

// Wrap the Ethernet frame `eth` (`elen` bytes) sent by the station `mac` in an 802.11 data frame
// for the access point `bssid`, in `out` (at most `out_max` bytes). The header is 24 bytes (so no
// padding is needed), the card numbers the frame, and the payload follows an RFC 1042 LLC header.
// Returns the length and `.none`, or 0 and why not.
pub fn ethernet_to_data(eth &u8, elen u32, bssid [6]u8, mac [6]u8, out &u8, out_max u32) (u32, EthRefuse) {
	if elen < eth_header_bytes { return 0, .short }
	if !same6(eth, 6, mac) { return 0, .wrong_source }
	payload := elen - eth_header_bytes
	total := u32(dot11_data_header) + llc_snap_bytes + payload
	if total > out_max { return 0, .oversize }
	unsafe {
		C.memset(out, 0, dot11_data_header + llc_snap_bytes)
		out[0] = fc0_data
		out[1] = fc1_to_ds
		for i in 0 .. 6 {
			out[4 + i] = bssid[i] // the access point
			out[10 + i] = mac[i] // this station
			out[16 + i] = eth[i] // the destination
		}
		// Duration and sequence control stay zero: the card numbers the frame.
		out[24] = 0xaa
		out[25] = 0xaa
		out[26] = 0x03
		out[30] = eth[12]
		out[31] = eth[13]
		if payload > 0 { C.memcpy(out + dot11_data_header + llc_snap_bytes, eth + eth_header_bytes, payload) }
	}
	return total, .none
}

// A null-function data frame (no payload) to the access point: what keeps an idle station
// associated. 24 bytes; power management stays off.
pub fn null_data_frame(bssid [6]u8, mac [6]u8, out &u8) u32 {
	unsafe {
		C.memset(out, 0, dot11_data_header)
		out[0] = fc0_null_function
		out[1] = fc1_to_ds
		for i in 0 .. 6 {
			out[4 + i] = bssid[i]
			out[10 + i] = mac[i]
			out[16 + i] = bssid[i]
		}
	}
	return dot11_data_header
}

pub fn rx_drop_name(d RxDrop) &char {
	return match d {
		.none { c'converted' }
		.short { c'too short' }
		.not_data { c'not a data frame' }
		.other_subtype { c'a data subtype without a payload' }
		.wrong_direction { c'not from the access point to a station' }
		.not_for_us { c'for another station' }
		.wrong_bss { c'from another access point' }
		.own_source { c'our own frame sent back' }
		.protected { c'encrypted' }
		.fragment { c'a fragment' }
		.amsdu { c'an A-MSDU aggregate' }
		.no_snap { c'no encapsulated Ethernet type' }
		.oversize { c'too big for a slot' }
	}
}
