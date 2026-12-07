// SPDX-License-Identifier: ISC
// The /dev/wlan0 packing (kernel/dev/iwm/abi.v), checked against an oracle that
// is a literal copy of the DESKTOP's own validation (desktop/wifi_client.v,
// parse_wifi_status and parse_wifi_networks), with its numbers written out here
// and not taken from the driver's constants. The desktop throws away a whole
// answer for one bad field, so "the oracle accepts it" is the property that
// matters; "the packer agrees with itself" proves nothing.
module iwm

fn le16_at(b []u8, o int) int { return int(u16(b[o]) | u16(b[o + 1]) << 8) }

fn le32_at(b []u8, o int) u32 {
	return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24
}

// parse_wifi_status's checks.
fn desktop_takes_status(b []u8) bool {
	if b.len != 256 { return false }
	state := int(le32_at(b, 0))
	radio := le32_at(b, 160)
	scanning := le32_at(b, 164)
	count := int(le32_at(b, 168))
	return !(state < 0 || state > 6 || radio > 1 || scanning > 1 || count < 0 || count > 32)
}

// parse_wifi_networks's checks. Returns the number of entries it would accept, or
// -1 if it would reject the whole answer.
fn desktop_takes_networks(b []u8) int {
	if b.len != 16 + 32 * 48 || le32_at(b, 0) != 1 { return -1 }
	count := int(le32_at(b, 4))
	scanning := le32_at(b, 8)
	if count < 0 || count > 32 || scanning > 1 { return -1 }
	for i in 0 .. count {
		o := 16 + i * 48
		ssid_len := int(b[o])
		secure := b[o + 1]
		channel := le16_at(b, o + 2)
		rssi := int(i16(le16_at(b, o + 4)))
		if ssid_len < 0 || ssid_len > 32 || secure > 1 || channel < 1 || channel > 233 || rssi < -127 || rssi > 0 {
			return -1
		}
	}
	return count
}

fn wlan_status(rig &Rig, v WlanView) []u8 {
	mut b := []u8{len: 256, init: 0xaa} // poisoned: every byte must be written by the packer
	rig.nic.pack_wlan_status(v, b.data)
	return b
}

fn wlan_networks(rig &Rig) []u8 {
	mut b := []u8{len: 16 + 32 * 48, init: 0xaa}
	rig.nic.pack_wlan_networks(b.data)
	return b
}

const up = WlanView{ radio: true }

fn scanned_rig() &Rig {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'near', 1, 40, true)
	rig.card.air << air_beacon(bss(2), 'far', 11, 80, false)
	rig.card.air << air_beacon(bss(3), 'mid', 6, 60, true)
	assert rig.nic.run_scan()
	return rig
}

// ---- status -----------------------------------------------------------------------

fn test_the_status_has_the_shared_layout_and_names_the_chip() {
	rig := scanned_rig()
	b := wlan_status(rig, up)
	assert desktop_takes_status(b)
	assert le32_at(b, 0) == 3 // ready
	assert le32_at(b, 4) == 0 // no error
	assert le32_at(b, 8) == 0x7260 // how the desktop recognises the adapter
	for i in 0 .. 6 { assert b[32 + i] == rig.nic.mac[i] }
	assert le32_at(b, 160) == 1 && le32_at(b, 164) == 0 && le32_at(b, 168) == 3
	assert le32_at(b, 172) == 0 // the last scan's error
	assert le32_at(b, 176) == 0 // no station phase: the Qualcomm-only rule never fires
	// Bytes 40-42 are how the desktop recognises Apple's N1 ("N", "1", 0).
	assert !(b[40] == `N` && b[41] == `1` && b[42] == 0)
	// Every byte was written (the buffer was poisoned with 0xaa).
	for i in 0 .. 256 { assert b[i] != 0xaa, 'byte ${i} left as it was' }
	clean(rig)
}

fn test_the_state_says_what_the_card_can_do() {
	mut rig := scanned_rig()
	// No microcode: nothing can run.
	m := wlan_status(rig, WlanView{ radio: true, firmware_missing: true })
	assert le32_at(m, 0) == 1 && int(i32(le32_at(m, 4))) == -2 && desktop_takes_status(m)
	// Radio switched off: initialised, not working.
	off := wlan_status(rig, WlanView{ radio: false })
	assert le32_at(off, 0) == 3 && le32_at(off, 160) == 0
	// A scan that timed out is that scan's failure; the card is still ready.
	rig.nic.failure = .scan_timeout
	t := wlan_status(rig, up)
	assert le32_at(t, 0) == 3 && int(i32(le32_at(t, 172))) == -110
	// A start-up step or the card itself failing is a fault.
	for why in [Failure.command_timeout, .hardware_error, .response_malformed, .alive_timeout] {
		rig.nic.failure = why
		f := wlan_status(rig, up)
		assert le32_at(f, 0) == 6 && int(i32(le32_at(f, 4))) == -5, '${why}'
		assert desktop_takes_status(f)
	}
	// Still bringing the card up: booting.
	rig.nic.failure = .none
	rig.nic.stage = .queue_ready
	assert le32_at(wlan_status(rig, up), 0) == 2
	// A scan under way is "scanning", and the card is ready, not joining (4).
	rig.nic.stage = .scanned
	rig.nic.scan.active = true
	s := wlan_status(rig, up)
	assert le32_at(s, 164) == 1 && le32_at(s, 0) == 3
}

fn test_a_connected_card_reports_state_5_and_a_link_and_only_while_it_is() {
	rig := scanned_rig()
	idle := wlan_status(rig, up)
	assert le32_at(idle, 0) == 3 && le32_at(idle, 180) == 0
	c := wlan_status(rig, WlanView{ radio: true, connected: true })
	assert le32_at(c, 0) == 5 && le32_at(c, 180) == 1 && desktop_takes_status(c)
	// Connected means nothing with the radio off or the firmware missing, and a fault wins.
	off := wlan_status(rig, WlanView{ radio: false, connected: true })
	assert le32_at(off, 0) == 3 && le32_at(off, 180) == 0
	m := wlan_status(rig, WlanView{ radio: true, connected: true, firmware_missing: true })
	assert le32_at(m, 0) == 1
	mut bad := scanned_rig()
	bad.nic.failure = .hardware_error
	f := wlan_status(bad, WlanView{ radio: true, connected: true })
	assert le32_at(f, 0) == 6
}

// ---- networks ---------------------------------------------------------------------

fn test_the_networks_are_packed_strongest_first_in_the_shared_layout() {
	rig := scanned_rig()
	b := wlan_networks(rig)
	assert desktop_takes_networks(b) == 3
	assert le32_at(b, 4) == 3 && le32_at(b, 8) == 0 && le32_at(b, 12) == 0
	// -40 dBm 'near' ch 1 secure; -60 'mid' ch 6 secure; -80 'far' ch 11 open.
	names := ['near', 'mid', 'far']
	chans := [1, 6, 11]
	rssis := [-40, -60, -80]
	secure := [1, 1, 0]
	for i in 0 .. 3 {
		o := 16 + i * 48
		assert int(b[o]) == names[i].len
		assert b[o + 16..o + 16 + names[i].len] == names[i].bytes(), 'entry ${i}'
		assert le16_at(b, o + 2) == chans[i]
		assert int(i16(le16_at(b, o + 4))) == rssis[i]
		assert int(b[o + 1]) == secure[i]
	}
	// The addresses are where the shared layout puts them (offset 8, 6 bytes), each
	// with its own network: near=1, mid=3, far=2 by the last octet.
	for i, last in [u8(1), 3, 2] {
		for k in 0 .. 5 { assert b[16 + i * 48 + 8 + k] == bss(last)[k] }
		assert b[16 + i * 48 + 13] == last
	}
	first := rig.nic.find_net(1)
	for k in 0 .. 6 { assert b[16 + 8 + k] == rig.nic.scan.networks[first].bssid[k] }
	// Unused entries are zero, not poison or stale.
	for i in 16 + 3 * 48 .. b.len { assert b[i] == 0 }
	clean(rig)
}

// The attacker: entries the desktop would reject, planted straight into the table
// (a frame can reach it with no channel at all, and a corrupted value must not
// hide every network).
fn test_an_entry_the_desktop_would_reject_cannot_hide_the_rest() {
	mut rig := scanned_rig()
	mut n := &rig.nic
	// Table: 0..2 are the real three. Add one with channel 0, one with channel
	// 234, one whose signal is positive, one far below -127, one with an
	// impossible SSID length.
	base := n.scan.count
	mut add := fn [mut n] (channel u16, rssi i16, ssid_len u8, secure bool, tag u8) {
		mut net := Network{}
		net.channel = channel
		net.rssi = rssi
		net.ssid_len = ssid_len
		net.secure = secure
		net.bssid = [u8(2), 0, 0, 0, 0, tag]!
		for k in 0 .. 32 { net.ssid[k] = u8(0x41 + k) }
		n.scan.networks[n.scan.count] = net
		n.scan.count++
	}
	add(0, -50, 4, false, 0x10) // channel 0
	add(234, -50, 4, false, 0x11) // channel past 233
	add(6, 5, 4, false, 0x12) // +5 dBm
	add(6, -200, 4, false, 0x13) // -200 dBm
	add(6, -50, 200, false, 0x14) // SSID length 200 (corrupt)
	assert n.scan.count == base + 5
	b := wlan_networks(rig)
	accepted := desktop_takes_networks(b)
	assert accepted >= 0, 'the desktop would reject the whole list'
	// Three real + the three that can be clamped; the two channel failures are out.
	assert accepted == 3 + 3
	st := wlan_status(rig, up)
	assert desktop_takes_status(st) && int(le32_at(st, 168)) == accepted
	// The clamped values are the nearest legal ones.
	mut found := map[u8]int{}
	for i in 0 .. accepted {
		o := 16 + i * 48
		found[b[o + 13]] = int(i16(le16_at(b, o + 4)))
		if b[o + 13] == 0x14 { assert b[o] == 32 }
	}
	assert found[u8(0x12)] == 0 && found[u8(0x13)] == -127
	assert u8(0x10) !in found && u8(0x11) !in found
}

fn test_a_full_table_fills_the_list_and_never_passes_it() {
	mut rig := configured_rig()
	for k in 0 .. 32 {
		rig.card.air << air_beacon(bss(u8(k + 1)), 'n${k}', u8(1 + k % 11), u8(30 + k), false)
	}
	assert rig.nic.run_scan()
	assert rig.nic.scan.count == 32
	b := wlan_networks(rig)
	assert desktop_takes_networks(b) == 32
	// Strongest first, all the way down.
	mut last := 1
	for i in 0 .. 32 {
		r := int(i16(le16_at(b, 16 + i * 48 + 4)))
		assert r <= last
		last = r
	}
}

fn test_a_scan_in_progress_is_reported_as_scanning_with_what_it_has_so_far() {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'early', 1, 50, false)
	assert rig.nic.start_scan()
	b := wlan_networks(rig)
	assert desktop_takes_networks(b) == 0 && le32_at(b, 8) == 1
	for rig.nic.poll_scan() { rig.card.time += 1000000 }
	b2 := wlan_networks(rig)
	assert desktop_takes_networks(b2) == 1 && le32_at(b2, 8) == 0
}
