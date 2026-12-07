// SPDX-License-Identifier: ISC
// A passive scan with the LMAC scan command, and what comes back: PHY info and
// MPDU notifications for every frame the radio hears, then a completion
// notification. Follows OpenBSD's iwm_lmac_scan, iwm_rx_rx_phy_cmd, iwm_rx_mpdu
// and iwm_get_signal_strength. Passive means nothing is transmitted: the probe
// request template is filled in as the firmware requires but never sent, which
// keeps the transmit path out of the first scan and cannot break the
// regulatory rules for channels the NVM marks passive-only.
//
// Everything received here is radio input anyone nearby can send. Lengths are
// checked against the frame before any byte is read, an element that overruns
// ends the frame, and nothing here allocates.
module iwm

fn put_half(buffer &u8, offset u32, value u16) { store_half(buffer, offset, value) }

// ---- Building the request ---------------------------------------------------------

// The request reserves one channel entry per channel the firmware can scan
// (n.scan_capa); the probe request follows ALL of them, used or not.
const scan_request_max_bytes = scan_req_fixed_bytes + scan_slots_max * scan_channel_cfg_bytes +
	scan_probe_req_bytes

fn scan_request_len(slots u32) u32 {
	return u32(scan_req_fixed_bytes) + slots * scan_channel_cfg_bytes + scan_probe_req_bytes
}

fn (n &Nic) scan_rx_chain() u32 {
	rx := n.rx_antennas()
	return (rx << phy_rx_chain_valid_pos) | (rx << phy_rx_chain_force_mimo_sel_pos) |
		(rx << phy_rx_chain_force_sel_pos) | (u32(1) << phy_rx_chain_driver_force_pos)
}

// Rate and antenna for a scan frame's (never sent, here) transmission. The
// reference rotates through the valid transmit antennas.
fn (mut n Nic) scan_rate() u32 {
	tx := n.tx_antennas()
	mut ind := n.scan_last_antenna
	mut pick := n.scan_last_antenna
	for _ in 0 .. 3 {
		ind = (ind + 1) % 3
		if tx & (u32(1) << ind) != 0 {
			pick = ind
			break
		}
	}
	n.scan_last_antenna = pick
	// The reference asks for "no CCK" on both bands (its call passes no_cck = 1), so
	// both get the 6 Mb/s OFDM rate.
	return rate_6m_plcp | ((u32(1) << pick) << rate_mcs_ant_pos)
}

fn put_rates(frame &u8, at u32, rates &u8, count u32) u32 {
	unsafe {
		frame[at] = 1
		frame[at + 1] = u8(count)
		for i in u32(0) .. count { frame[at + 2 + i] = rates[i] }
	}
	return at + 2 + count
}

// The probe request the firmware would send on an active scan. It is laid out
// as the firmware wants (header, SSID element, then per-band rates) even though
// a passive scan transmits nothing. `base` is the template: four segment
// descriptors (offset, length), then up to 512 bytes of frame.
fn (n &Nic) fill_probe_request(base &u8) {
	frame := unsafe { base + 16 }
	unsafe {
		frame[0] = 0x40 // management, probe request
		for i in 0 .. 6 {
			frame[4 + i] = 0xff // destination
			frame[10 + i] = n.mac[i] // source
			frame[16 + i] = 0xff // BSSID
		}
		frame[24] = 0 // SSID element, empty: the firmware inserts the SSID
		frame[25] = 0
	}
	put_half(base, 0, 0) // mac header: offset 0, length 26
	put_half(base, 2, 26)
	mut at := u32(26)
	// 2.4 GHz: eight rates, then the rest as extended rates.
	put_half(base, 4, u16(at))
	rates24 := [u8(0x82), 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24]!
	ext24 := [u8(0x30), 0x48, 0x60, 0x6c]!
	after := put_rates(frame, at, &rates24[0], 8)
	unsafe {
		frame[after] = 50
		frame[after + 1] = 4
		for i in u32(0) .. 4 { frame[after + 2 + i] = ext24[i] }
	}
	put_half(base, 6, u16(after + 6 - at))
	at = after + 6
	// 5 GHz: eight rates.
	put_half(base, 8, u16(at))
	rates5 := [u8(0x8c), 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c]!
	after5 := put_rates(frame, at, &rates5[0], 8)
	put_half(base, 10, u16(after5 - at))
	at = after5
	// Common part (HT capabilities in the reference): none.
	put_half(base, 12, u16(at))
	put_half(base, 14, 0)
}

// Build the LMAC scan request in `req`, which must hold scan_request_len(slots)
// bytes. `slots` is the number of channel entries the firmware wants (it can scan
// at most that many channels); the probe request template follows all of them.
// Returns how many channels it asks for.
fn (mut n Nic) build_scan_request(req &u8, slots u32) int {
	unsafe { C.memset(req, 0, scan_request_len(slots)) }
	mut count := 0
	for i in 0 .. nvm_channel_count {
		if u32(count) >= slots { break }
		if !n.channel_usable(i) { continue }
		entry := u32(scan_req_fixed_bytes) + u32(count) * scan_channel_cfg_bytes
		store_word(req, entry, scan_channel_partial)
		put_half(req, entry + 4, u16(nvm_channel_number(i)))
		put_half(req, entry + 6, 1) // iterations on this channel
		count++
	}
	unsafe {
		req[4] = u8(count)
		req[5] = 10 // active dwell
		req[6] = 110 // passive dwell
		req[7] = 44 // fragmented dwell
		req[8] = 90 // extended dwell
	}
	put_half(req, 10, u16(n.scan_rx_chain()))
	store_word(req, 12, scan_flag_pass_all | scan_flag_passive | scan_flag_iter_complete |
		scan_flag_extended_dwell)
	// max_out_time (16) and suspend_time (20) stay 0: a foreground scan.
	// RXON flags: the reference ORs in the 2.4 GHz band value (1) and, when the
	// SKU allows 5 GHz, the 5 GHz one (0), so the word is 1 either way.
	store_word(req, 24, u32(phy_band_24))
	store_word(req, 28, mac_filter_accept_grp | mac_filter_in_beacon)
	// tx_cmd[0] (2.4 GHz) and tx_cmd[1] (5 GHz): flags, rate and antenna, station.
	for band in u32(0) .. u32(2) {
		at := u32(32) + band * 12
		store_word(req, at, tx_cmd_flg_seq_ctl | tx_cmd_flg_bt_dis)
		store_word(req, at + 4, n.scan_rate())
		unsafe { req[at + 8] = aux_sta_id }
	}
	// direct_scan[20] (at 56) stays empty: no SSID is probed for.
	store_word(req, 736, scan_priority_high)
	store_word(req, 740, 1) // iterations
	// delay (744) stays 0. schedule[0] (748): one iteration, full scan each time.
	unsafe {
		req[748 + 2] = 1
		req[748 + 3] = 1
	}
	// channel_opt[0] and [1] (756, 760): extended beacon scan off, ratio 1.
	put_half(req, 756 + 2, 1)
	put_half(req, 760 + 2, 1)
	// The probe request template follows every channel slot, used or not.
	n.fill_probe_request(unsafe {
		req + u32(scan_req_fixed_bytes) + u32(slots) * scan_channel_cfg_bytes
	})
	return count
}

// ---- Receiving --------------------------------------------------------------------

fn (mut n Nic) scan_phy(payload &u8, plen u32) {
	n.scan.phy_seen++
	if plen < rx_phy_info_bytes {
		n.scan.phy_malformed++
		n.scan.have_phy = false
		return
	}
	n.scan.phy_channel = load_half(payload, rx_phy_channel_offset)
	n.scan.phy_flags = load_half(payload, rx_phy_flags_offset)
	n.scan.phy_energy = n.frame_word(payload, rx_phy_energy_offset)
	n.scan.have_phy = true
}

fn chain_level(energy u32, shift u32) i16 {
	v := i16((energy >> shift) & 0xff)
	return if v != 0 { -v } else { i16(-256) }
}

// The firmware reports energy per receive chain as a positive number; zero
// means no signal from that chain. The best chain wins, as in the reference.
fn signal_strength(energy u32) i16 {
	mut best := chain_level(energy, 0)
	b := chain_level(energy, 8)
	c := chain_level(energy, 16)
	if b > best { best = b }
	if c > best { best = c }
	if best < -127 { return -127 }
	return best
}

// The histogram slot of a channel number: 1..14 are themselves, anything else is slot 0.
fn chan_slot(channel u16) int {
	return if channel >= 1 && channel <= 14 { int(channel) } else { 0 }
}

fn (mut n Nic) scan_mpdu(payload &u8, plen u32) {
	n.scan.mpdu_seen++
	// A PHY notification describes exactly the one MPDU after it. Using it for a
	// second frame would report that frame on the wrong channel at the wrong
	// strength, so it is spent here whatever becomes of the frame.
	had_phy := n.scan.have_phy
	n.scan.have_phy = false
	if !had_phy {
		n.scan.mpdu_no_phy++
		return
	}
	n.scan.chan_heard[chan_slot(n.scan.phy_channel)]++
	if plen < rx_mpdu_header_bytes {
		n.scan.dropped_short++
		return
	}
	length := u32(load_half(payload, 0))
	// A management frame is at least a header and the fixed fields; the frame
	// and the status word after it must lie inside what was received.
	if length < mgmt_header_bytes + mgmt_fixed_bytes || rx_mpdu_header_bytes + length + 4 > plen {
		n.scan.dropped_short++
		return
	}
	status := n.frame_word(payload, rx_mpdu_header_bytes + length)
	if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {
		n.scan.dropped_status++
		return
	}
	n.take_beacon(unsafe { payload + rx_mpdu_header_bytes }, length, n.scan.phy_channel,
		signal_strength(n.scan.phy_energy))
}

fn valid_channel_number(channel u16) bool {
	if channel >= 1 && channel <= 14 { return true }
	return channel >= 32 && channel <= 196
}

// A beacon or probe response becomes (or refreshes) a table entry. `length` is
// the frame's length, already known to hold the 36 bytes of header and fixed
// fields.
fn (mut n Nic) take_beacon(frame &u8, length u32, phy_channel u16, rssi i16) {
	control := unsafe { frame[0] }
	// Protocol version 0, management type, subtype beacon (8) or probe response (5).
	subtype := control >> 4
	if control & 0x0f != 0 || (subtype != 8 && subtype != 5) {
		n.scan.dropped_type++
		return
	}
	mut found := Network{
		rssi:            rssi
		capabilities:    load_half(frame, 34)
		beacon_interval: load_half(frame, 32)
		channel:         phy_channel
	}
	found.secure = found.capabilities & 0x10 != 0
	mut zero_address := true
	for i in 0 .. 6 {
		found.bssid[i] = unsafe { frame[16 + i] }
		if found.bssid[i] != 0 { zero_address = false }
	}
	if found.bssid[0] & 1 != 0 || zero_address {
		n.scan.dropped_bad++
		return
	}
	mut at := u32(mgmt_header_bytes + mgmt_fixed_bytes)
	mut ds_channel := u16(0)
	for at + 2 <= length {
		id := unsafe { frame[at] }
		size := u32(unsafe { frame[at + 1] })
		at += 2
		if size > length - at { // the element runs past the frame
			n.scan.dropped_bad++
			return
		}
		match id {
			0 {
				if size > 32 {
					n.scan.dropped_bad++
					return
				}
				found.ssid_len = u8(size)
				for i in u32(0) .. size { found.ssid[i] = unsafe { frame[at + i] } }
			}
			3 {
				if size == 1 { ds_channel = u16(unsafe { frame[at] }) }
			}
			1, 50 { // supported rates, then extended supported rates
				for i in u32(0) .. size {
					if found.rate_count >= 16 { break }
					found.rates[found.rate_count] = unsafe { frame[at + i] }
					found.rate_count++
				}
			}
			48 {
				if size + 2 <= 96 {
					found.rsn[0] = 48
					found.rsn[1] = u8(size)
					found.rsn_len = u8(size + 2)
					for i in u32(0) .. size { found.rsn[2 + i] = unsafe { frame[at + i] } }
				}
			}
			else {}
		}
		at += size
	}
	// A receiver hears neighbouring channels; the beacon's own DS element is
	// the channel the access point is on.
	if ds_channel != 0 { found.channel = ds_channel }
	if !valid_channel_number(found.channel) {
		n.scan.dropped_bad++
		return
	}
	n.scan.chan_beacons[chan_slot(found.channel)]++
	if found.channel != phy_channel { n.scan.ds_differs++ }
	// An all-zero SSID is how a hidden network is advertised; report it as empty.
	mut blank := true
	for i in 0 .. int(found.ssid_len) {
		if found.ssid[i] != 0 { blank = false }
	}
	if blank { found.ssid_len = 0 }
	for i in 0 .. n.scan.count {
		if n.scan.networks[i].bssid == found.bssid {
			// A probe response can reveal what a beacon hid; the reverse must not
			// erase it. The stronger reception wins.
			old := n.scan.networks[i]
			if found.ssid_len == 0 && old.ssid_len != 0 {
				found.ssid = old.ssid
				found.ssid_len = old.ssid_len
			}
			if found.rate_count == 0 && old.rate_count != 0 {
				found.rates = old.rates
				found.rate_count = old.rate_count
			}
			if old.rssi > found.rssi { found.rssi = old.rssi }
			found.heard = old.heard + 1
			n.scan.networks[i] = found
			n.scan.accepted++
			return
		}
	}
	if n.scan.count >= scan_networks_max {
		n.scan.table_full++
		return
	}
	found.heard = 1
	n.scan.networks[n.scan.count] = found
	n.scan.count++
	n.scan.accepted++
}

fn (mut n Nic) scan_iter_complete(payload &u8, plen u32) {
	n.scan.iter_done = true
	if plen >= 4 {
		unsafe {
			n.scan.scanned = payload[0]
			n.scan.status = payload[1]
			n.scan.last_channel = payload[3]
		}
	}
}

fn (mut n Nic) scan_offload_complete(payload &u8, plen u32) {
	n.scan.offload_done = true
	if plen >= 1 { n.scan.offload_status = unsafe { payload[0] } }
}

// ---- Running it -------------------------------------------------------------------

// A scan is three steps so that it can run without blocking anyone:
//   start_scan  sends the request (it waits for the card's answer, so it needs a
//               context that may sleep: a system call, not the scheduler);
//   poll_scan   one non-blocking look at the receive ring, with no command and no
//               sleep, so the scheduler's device poll can call it;
//   settle_scan sends the abort a timed-out scan needs, back in a context that
//               may sleep, and turns a flagged scan into a failure.
// run_scan is all three in a loop, for the boot-time scan.

// How long to keep reading after the completion notification: frames that came
// with it can still be behind it in the ring.
const scan_settle_ms = 100
const scan_abort_wait_ns = u64(1_000_000_000)

// Begin one passive scan over every usable channel. Returns false (with the
// failure set) if the card cannot scan now, there was no channel list, or the
// request was refused. A later scan may follow an earlier one: the stage may be
// configured or scanned.
pub fn (mut n Nic) start_scan() bool {
	// A card that raised an error or stopped answering stays that way until it is
	// restarted; anything else (a timed-out scan, say) is per scan.
	if n.failure.path_broken() { return false }
	if n.stage != .configured && n.stage != .scanned { return n.fail(.response_malformed) }
	if n.scan.active { return n.fail(.response_malformed) }
	n.failure = .none
	if !n.chan_ok { return n.fail(.no_channel_list) }
	// One channel entry per channel the firmware says it can scan; the probe
	// request template sits after all of them, so a wrong count would put it
	// where the firmware does not look.
	slots := n.scan_capa
	if slots == 0 || slots > scan_slots_max { return n.fail(.unsupported_firmware) }
	mut req := [scan_request_max_bytes]u8{}
	count := n.build_scan_request(&req[0], slots)
	if count == 0 { return n.fail(.no_channel_list) }
	// A previous scan's notifications may still be queued when the next ioctl arrives.
	_ = n.poll_rx()
	unsafe { C.memset(voidptr(&n.scan), 0, sizeof(ScanState)) }
	n.scan.active = true
	n.scan.requested = u32(count)
	if !n.send_cmd(cmd_scan_request, &req[0], scan_request_len(slots)) {
		n.scan.active = false
		return false
	}
	n.scan.answer_status = n.resp_word()
	n.scan.started_ns = n.hw.clock(n.hw.cookie)
	// The deadline is read from the clock, not counted in sleeps: a sleep of "1 ms"
	// that rounds up to a scheduler tick must not stretch 15 s into minutes.
	n.scan.deadline_ns = n.scan.started_ns + u64(scan_deadline_ms) * 1000000
	return true
}

// One non-blocking step of a running scan: read what the card sent, notice
// completion, the deadline, and a card error. It sends no command and never
// sleeps, because the scheduler's device poll calls it. What needs a command (the
// abort after a timeout) or sets a failure is left for settle_scan. Does nothing
// when no scan runs. Returns whether to keep polling: false once the scan is over
// or flagged for settle_scan.
pub fn (mut n Nic) poll_scan() bool {
	if !n.scan.active { return false }
	now := n.hw.clock(n.hw.cookie)
	_ = n.poll_rx()
	// A fatal interrupt can arrive with completion or while the final frames drain.
	if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 {
		n.scan.hw_error = true
		return false
	}
	if n.scan.expired || n.scan.hw_error { return false } // nothing left to read; settle_scan finishes it
	if n.scan.settle_until != 0 {
		if now >= n.scan.settle_until {
			n.scan.elapsed_ms = u32((now - n.scan.started_ns) / 1000000)
			n.scan.active = false
			n.stage = .scanned
			return false
		}
		return true
	}
	if n.scan.iter_done || n.scan.offload_done {
		n.scan.settle_until = now + u64(scan_settle_ms) * 1000000
		return true
	}
	if now >= n.scan.deadline_ns {
		n.scan.expired = true
		return false
	}
	return true
}

// Finish a scan that poll_scan flagged: tell the card to stop one that ran past
// its deadline, and record the failure. May sleep. Returns false if the scan
// failed; true if there was nothing to settle.
pub fn (mut n Nic) settle_scan() bool {
	if !n.scan.active { return true }
	now := n.hw.clock(n.hw.cookie)
	if n.scan.hw_error {
		n.scan.active = false
		n.scan.elapsed_ms = u32((now - n.scan.started_ns) / 1000000)
		return n.fail(.hardware_error)
	}
	if n.scan.expired {
		n.scan.active = false
		n.scan.elapsed_ms = u32((now - n.scan.started_ns) / 1000000)
		if n.scan.offload_done { return n.fail(.scan_timeout) }
		// The abort command can answer before the firmware reports completion.
		// Keep discarding scan frames until the terminal offload notification.
		n.scan.abort_pending = true
		defer { n.scan.abort_pending = false }
		aborted := n.send_cmd(cmd_scan_abort, unsafe { nil }, 0)
		if !aborted && n.failure.path_broken() { return false }
		deadline := n.hw.clock(n.hw.cookie) + scan_abort_wait_ns
		for n.scan.abort_pending {
			_ = n.poll_rx()
			if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 { return n.fail(.hardware_error) }
			if !n.scan.abort_pending { break }
			if n.hw.clock(n.hw.cookie) >= deadline { return n.fail(.scan_abort_timeout) }
			n.delay(1000)
		}
		n.scan.aborted = aborted
		return n.fail(.scan_timeout)
	}
	return true
}

// Run one passive scan and wait for it to finish. Returns false (with the failure
// set) if there was no channel list, the request was refused, or the firmware
// never said it was done; whatever was heard before that is still in n.scan.
pub fn (mut n Nic) run_scan() bool {
	if !n.start_scan() { return false }
	for n.poll_scan() {
		n.delay(1000)
	}
	return n.settle_scan() && n.stage == .scanned
}

// The index (into n.scan.networks) of the network with the given rank by signal
// strength, 0 being the strongest; -1 if there are not that many. Selection, not
// sorting: the table is small and this needs no memory.
pub fn (n &Nic) nth_strongest(rank int) int {
	if rank < 0 || rank >= n.scan.count { return -1 }
	mut chosen := -1
	mut previous := -1 // index chosen at the previous rank
	for r in 0 .. rank + 1 {
		mut best := -1
		for i in 0 .. n.scan.count {
			// Already taken at an earlier rank: it sorts before this one.
			if r > 0 && n.rank_before(i, previous) { continue }
			if best == -1 || n.scan.networks[i].rssi > n.scan.networks[best].rssi {
				best = i
			}
		}
		chosen = best
		previous = best
	}
	return chosen
}

// Does network `a` sort at or before `b` (the one chosen at the last rank)?
// Equal signal keeps table order, so ranks are stable and unique.
fn (n &Nic) rank_before(a int, b int) bool {
	ra := n.scan.networks[a].rssi
	rb := n.scan.networks[b].rssi
	return ra > rb || (ra == rb && a <= b)
}
