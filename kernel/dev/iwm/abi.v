// SPDX-License-Identifier: ISC
// The /dev/wlan0 ABI the desktop's Settings reads: a 256-byte status, and a
// 1552-byte network list (16-byte header, then 32 entries of 48 bytes). It is
// shared with the Broadcom and ath10k drivers, so the layout is theirs, not this
// driver's. These functions only fill buffers from a Nic; the device node and the
// ioctl plumbing are in platform_amd64.v, which holds no logic of its own.
//
// The desktop's parser (desktop/wifi_client.v, parse_wifi_status and
// parse_wifi_networks) throws away the WHOLE answer if any one field is out of
// range, so a single odd entry would hide every network. Nothing is packed that
// the desktop would reject: such an entry is left out, and a value that can only
// be slightly out of range is clamped.
module iwm

pub const wlan_status_bytes = 256
pub const wlan_networks_bytes = 1552
pub const wlan_network_entries = 32
pub const wlan_chip_id = u32(0x7260) // status offset 8; the desktop names the adapter from it

// Driver states, as the desktop and wifi-ctl know them from the Broadcom chip.
pub const wlan_state_chip = u32(1) // no firmware: there is nothing to run
pub const wlan_state_booting = u32(2)
pub const wlan_state_ready = u32(3)
pub const wlan_state_connected = u32(5)
pub const wlan_state_fault = u32(6)

// What the glue knows that the Nic does not.
pub struct WlanView {
pub:
	firmware_missing bool // the microcode image was not found or not usable
	radio            bool // the radio is switched on (the card is up)
	connected        bool // associated, and the data path is up and has not been dropped
}

// A failure that says the scan went wrong, not the card: the card is still up and
// the next scan may work. Everything else (a start-up step, a firmware error, a
// command that got no answer) leaves the card unusable until it is restarted.
fn (f Failure) belongs_to_one_scan() bool {
	return f == .scan_timeout || f == .no_channel_list || f == .unsupported_firmware
}

pub fn (n &Nic) wlan_state(v WlanView) u32 {
	if v.firmware_missing { return wlan_state_chip }
	if n.failure != .none && !n.failure.belongs_to_one_scan() { return wlan_state_fault }
	if !v.radio || n.radio_blocked { return wlan_state_ready } // initialised, radio switched off (by the user or the hardware switch)
	if v.connected { return wlan_state_connected }
	if n.stage != .configured && n.stage != .scanned { return wlan_state_booting }
	return wlan_state_ready
}

// The status's error word: 0, or a negative errno-style number.
fn (n &Nic) wlan_error(v WlanView) i32 {
	if v.firmware_missing { return -2 }
	if n.failure == .none { return 0 }
	if n.failure == .scan_timeout { return -110 }
	return -5
}

// The status's scan error: what the last scan ended with.
fn (n &Nic) wlan_scan_error() i32 {
	if n.failure == .none { return 0 }
	if n.failure == .scan_timeout { return -110 }
	return -5
}

fn wlan_clear(data &u8, bytes u32) {
	unsafe { C.memset(voidptr(data), 0, bytes) }
}

// Fill the 256-byte status. Offsets are the shared ABI's; the ones the desktop
// reads are 0 (state), 4 (error), 8 (chip), 160 (radio), 164 (scanning), 168 (how
// many networks), 172 (scan error), and 176/200 only for the Qualcomm card. The
// counters from 184 are this driver's own, for whoever reads them; 212 to 232 describe the last join
// (steps run, refused-step mask, 0 or 1 + the association result, the two statuses, the id).
pub fn (n &Nic) pack_wlan_status(v WlanView, data &u8) {
	wlan_clear(data, wlan_status_bytes)
	store_word(data, 0, n.wlan_state(v))
	store_word(data, 4, u32(n.wlan_error(v)))
	store_word(data, 8, wlan_chip_id)
	store_word(data, 12, u32(n.stage))
	for i in 0 .. 6 { unsafe { data[32 + u32(i)] = n.mac[i] } }
	store_word(data, 160, if v.radio && !n.radio_blocked { u32(1) } else { u32(0) })
	store_word(data, 164, if n.scan.active { u32(1) } else { u32(0) })
	store_word(data, 168, n.wlan_listed())
	store_word(data, 172, u32(n.wlan_scan_error()))
	store_word(data, 176, 0) // the station phase is the Qualcomm card's; this driver reports none
	store_word(data, 180, if v.connected && v.radio { u32(1) } else { u32(0) }) // link
	store_word(data, 184, n.commands_sent)
	store_word(data, 188, n.scan.mpdu_seen)
	store_word(data, 192, n.scan.accepted)
	store_word(data, 196, n.scan_idle_frames)
	store_word(data, 200, 0)
	store_word(data, 208, u32(n.failure))
	// The last join, as this driver's own counters (the desktop reads none of them). A status
	// that was never received is 0xffffffff, never 0: a refusal status of 0 means "accepted".
	store_word(data, 212, n.join.steps_run)
	store_word(data, 216, n.join.failed_mask)
	store_word(data, 220, n.assoc_code())
	store_word(data, 224, if n.assoc.auth_seen { u32(n.assoc.auth_status) } else { u32(0xffffffff) })
	store_word(data, 228, if n.assoc.assoc_seen { u32(n.assoc.assoc_status) } else { u32(0xffffffff) })
	store_word(data, 232, u32(n.assoc.aid))
}

// Could the desktop take this network?
fn wlan_listable(net &Network) bool {
	return net.channel >= 1 && net.channel <= 233
}

// How many networks pack_wlan_networks will list: the table's, less any the
// desktop would reject.
fn (n &Nic) wlan_listed() u32 {
	mut listed := u32(0)
	for i in 0 .. n.scan.count {
		if wlan_listable(&n.scan.networks[i]) { listed++ }
	}
	return if listed > wlan_network_entries { u32(wlan_network_entries) } else { listed }
}

// Fill the 1552-byte network list, strongest first. The count in the header is
// the number of entries actually written, so a skipped one cannot leave a hole.
pub fn (n &Nic) pack_wlan_networks(data &u8) {
	wlan_clear(data, wlan_networks_bytes)
	store_word(data, 0, 1) // layout version
	store_word(data, 8, if n.scan.active { u32(1) } else { u32(0) })
	store_word(data, 12, u32(n.wlan_scan_error()))
	mut written := u32(0)
	for rank in 0 .. n.scan.count {
		if written >= wlan_network_entries { break }
		i := n.nth_strongest(rank)
		if i < 0 { break }
		net := &n.scan.networks[i]
		if !wlan_listable(net) { continue }
		offset := 16 + written * 48
		len := if net.ssid_len > 32 { u8(32) } else { net.ssid_len }
		unsafe { data[offset] = len }
		unsafe { data[offset + 1] = if net.secure { u8(1) } else { u8(0) } }
		store_half(data, offset + 2, net.channel)
		mut rssi := int(net.rssi)
		if rssi > 0 { rssi = 0 }
		if rssi < -127 { rssi = -127 }
		store_half(data, offset + 4, u16(i16(rssi)))
		for k in 0 .. 6 { unsafe { data[offset + 8 + u32(k)] = net.bssid[k] } }
		for k in 0 .. int(len) { unsafe { data[offset + 16 + u32(k)] = net.ssid[k] } }
		written++
	}
	store_word(data, 4, written)
}

// 0 when no exchange has been tried since the image started; otherwise 1 + the result, so
// "associated" (the first result) is 1 and a refusal is never mistaken for "nothing tried".
fn (n &Nic) assoc_code() u32 {
	if !n.assoc.attempted { return 0 }
	return 1 + u32(n.assoc.result)
}

pub enum JoinCommand {
	invalid
	open         // "join NAME": an open network
	open_bare    // "join-bare NAME": the same, without the MAC context update after the association
	refusal_test // "refusal-test NAME": a secured network, sent an open exchange to see it refused
	report       // "report": write the data path's counters to /proc/bootlog (no name)
}

fn text_starts_with(text &u8, len u32, word string) bool {
	if len < u32(word.len) { return false }
	for i in 0 .. word.len {
		if unsafe { text[i] } != word[i] { return false }
	}
	return true
}

// A line written to /dev/wlan0: a command word, one space, then the network's name, up to 32
// printable characters (spaces allowed), followed by any number of line ends. Returns the
// command and where the name starts and how long it is. Anything else is `.invalid`: there is
// no default command, and an empty or oversized name is never shortened to fit.
pub fn parse_join_command(text &u8, len u32) (JoinCommand, u32, u32) {
	mut end := len
	for end > 0 && (unsafe { text[end - 1] } == 0x0a || unsafe { text[end - 1] } == 0x0d) { end-- }
	mut command := JoinCommand.invalid
	mut start := u32(0)
	if end == 6 && text_starts_with(text, end, 'report') {
		return .report, 0, 0
	}
	if text_starts_with(text, end, 'join ') {
		command = .open
		start = 5
	} else if text_starts_with(text, end, 'join-bare ') {
		command = .open_bare
		start = 10
	} else if text_starts_with(text, end, 'refusal-test ') {
		command = .refusal_test
		start = 13
	} else {
		return .invalid, 0, 0
	}
	length := end - start
	if length == 0 || length > 32 { return .invalid, 0, 0 }
	for i in start .. end {
		ch := unsafe { text[i] }
		if ch < 0x20 || ch > 0x7e { return .invalid, 0, 0 }
	}
	return command, start, length
}
