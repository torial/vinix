// SPDX-License-Identifier: ISC
// Joining a network, part one: the contexts the firmware wants before it will send or
// receive anything for an access point. Follows OpenBSD's iwm_auth (PHY context update, MAC
// context ADD, binding ADD, station ADD, then a time event that keeps the firmware on the
// channel while the association is made). Everything is built as plain bytes by functions
// that read only their arguments, so a test can read each field back at the offset the
// reference gives it.
//
// What this file does NOT do, on purpose, each written down so a hardware result can be read
// against it:
//   - Send authentication or association frames (the TX path and frame builders come next).
//   - Send the station update, the MAC context MODIFY with the association id, the quotas, or
//     the rate table (`LQ_CMD`) that the reference sends after association.
//   - Tear anything down. A failed or finished join is recovered by restarting the radio,
//     which boots the image again and leaves it with no contexts (the recovery the card's
//     radio switch already proves).
//   - Fill in the access point's own EDCA, short-preamble and short-slot settings: it uses the
//     standard's default EDCA set, long preamble and long slots, which every access point
//     accepts.
// Steps that depend on the one before them (queues, channel, MAC context, binding, station) stop the
// sequence at the first refusal. The time event only protects the association from the
// firmware wandering off the channel, so its refusal is recorded and the join goes on.
module iwm

// ---- Pure builders -----------------------------------------------------------------

// 802.11 default EDCA parameter set: windows of 2^ECW - 1, and the shorter windows and non-zero TXOP of the OFDM PHY for video and voice. By access
// category in the reference's order: best effort, background, video, voice. `txop` is in
// microseconds (the reference stores the limit in 32 us units and multiplies).
const edca_ecw_min = [u8(4), 4, 3, 2]!
const edca_ecw_max = [u8(10), 10, 4, 3]!
const edca_aifsn = [u8(3), 7, 2, 2]!
const edca_txop = [u16(0), 0, 3008, 1504]!
const edca_fifo = [u8(1), 0, 2, 3]! // tx_fifo_be, tx_fifo_bk, tx_fifo_vi, tx_fifo_vo

// The rates a station may answer with, as two bitmaps (CCK by reference index, OFDM by index
// minus the first OFDM index): the basic rates the access point listed, plus the mandatory
// rates below the lowest of them, because an acknowledgement has to go out at a rate the
// sender can hear. A rate is looked up by value, ignoring its basic-rate bit, and the first
// element naming it decides, as in the reference's iwm_ridx2rate. Only the legacy rows of the
// reference's table are considered; the HT rows between them are not rates an access point
// lists in its supported-rates elements.
fn ack_rate_masks(net &Network) (u32, u32) {
	mut cck := u32(0)
	mut ofdm := u32(0)
	mut lowest_cck := -1
	mut lowest_ofdm := -1
	for ridx in 0 .. last_legacy_rate + 1 {
		want := legacy_rate_by_index[ridx]
		if want == 0 { continue }
		mut basic := false
		for k in 0 .. int(net.rate_count) {
			r := net.rates[k]
			if r & 0x7f == want {
				basic = r & rate_basic_bit != 0
				break
			}
		}
		if !basic { continue }
		if ridx < first_ofdm_rate {
			cck |= u32(1) << u32(ridx)
			if lowest_cck == -1 || lowest_cck > ridx { lowest_cck = ridx }
		} else {
			ofdm |= u32(1) << u32(ridx - first_ofdm_rate)
			if lowest_ofdm == -1 || lowest_ofdm > ridx { lowest_ofdm = ridx }
		}
	}
	// 24 and 12 Mb/s indices are 9 and 6; 11, 5.5 and 2 Mb/s are 3, 2 and 1.
	if 9 < lowest_ofdm { ofdm |= u32(1) << u32(9 - first_ofdm_rate) }
	if 6 < lowest_ofdm { ofdm |= u32(1) << u32(6 - first_ofdm_rate) }
	ofdm |= u32(1) << 0 // 6 Mb/s is always allowed
	if 3 < lowest_cck { cck |= u32(1) << 3 }
	if 2 < lowest_cck { cck |= u32(1) << 2 }
	if 1 < lowest_cck { cck |= u32(1) << 1 }
	cck |= u32(1) << 0 // 1 Mb/s is always allowed
	return cck, ofdm
}

fn mac_context_cmd(mac [6]u8, net &Network, action u32) [mac_context_cmd_bytes]u8 {
	mut b := [mac_context_cmd_bytes]u8{}
	cck, ofdm := ack_rate_masks(net)
	p := unsafe { &b[0] }
	store_word(p, 0, bss_mac_index) // id and colour 0
	store_word(p, 4, action)
	store_word(p, 8, fw_mac_type_bss_sta)
	store_word(p, 12, 0) // TSF A
	unsafe {
		for i in 0 .. 6 {
			p[16 + i] = mac[i] // our address
			p[24 + i] = net.bssid[i] // the access point's
		}
	}
	store_word(p, 32, cck)
	store_word(p, 36, ofdm)
	// protection flags (40), short preamble (44), short slot (48): none, see above.
	// Not associated yet, so beacons must reach the host as well as group frames.
	store_word(p, 52, mac_filter_accept_grp | mac_filter_in_beacon)
	// qos flags (56) stay clear: the access point's own EDCA update is not asked for.
	for ac in 0 .. 4 {
		fifo := u32(edca_fifo[ac])
		at := 60 + fifo * 8 // the table is indexed by FIFO, not by category
		store_half(p, at, (u16(1) << edca_ecw_min[ac]) - 1)
		store_half(p, at + 2, (u16(1) << edca_ecw_max[ac]) - 1)
		unsafe {
			p[at + 4] = edca_aifsn[ac]
			p[at + 5] = u8(1) << u8(fifo)
		}
		store_half(p, at + 6, edca_txop[ac])
	}
	// The station block (from 100) stays zero until the association: is_assoc 0.
	return b
}

fn binding_cmd(action u32) [binding_cmd_bytes]u8 {
	mut b := [binding_cmd_bytes]u8{}
	p := unsafe { &b[0] }
	store_word(p, 0, bss_phy_context) // the binding takes its id from the PHY context
	store_word(p, 4, action)
	store_word(p, 8, bss_mac_index) // macs[0]
	for i in u32(1) .. u32(max_macs_in_binding) {
		store_word(p, 8 + i * 4, fw_ctxt_invalid)
	}
	store_word(p, 20, bss_phy_context)
	return b
}

fn ap_station_cmd(net &Network) [add_sta_cmd_bytes]u8 {
	mut b := [add_sta_cmd_bytes]u8{}
	p := unsafe { &b[0] }
	// add_modify (0) is 0: add. No aggregation sessions yet: every TID off.
	store_half(p, 2, 0xffff)
	store_word(p, 4, bss_mac_index)
	unsafe {
		for i in 0 .. 6 { p[8 + i] = net.bssid[i] }
		p[16] = bss_sta_id
	}
	store_word(p, 24, sta_flg_fat_en_msk | sta_flg_mimo_en_msk) // station_flags_msk; flags stay 20 MHz SISO
	// The four access-category queues, best effort first (queues 5 to 8).
	store_word(p, 40, u32(0xf) << dqa_min_mgmt_queue)
	return b
}

// Hold the channel for two beacon intervals (a second if the interval is unknown) so the
// firmware does not leave while the exchange is in flight.
fn protect_session_cmd(net &Network) [time_event_cmd_bytes]u8 {
	mut b := [time_event_cmd_bytes]u8{}
	p := unsafe { &b[0] }
	bi := u32(net.beacon_interval)
	duration := if bi != 0 { bi * 2 } else { u32(1024) }
	store_word(p, 0, bss_mac_index)
	store_word(p, 4, fw_ctxt_action_add)
	store_word(p, 8, te_bss_sta_aggressive_assoc)
	store_word(p, 12, 0) // apply immediately
	store_word(p, 16, bi / 2) // max delay
	store_word(p, 20, 0) // depends on nothing
	store_word(p, 24, 1) // interval: the reference writes 1 for an event that does not repeat
	store_word(p, 28, duration)
	unsafe {
		p[32] = 1 // repeat
		p[33] = 0 // no fragmentation
	}
	store_half(p, 34, te_notif_host_event_start | te_notif_host_event_end | te_start_immediately)
	return b
}

// ---- The sequence ---------------------------------------------------------------------

fn (mut n Nic) join_refuse(why Failure) bool {
	n.join.refused = why
	return false
}

// Count a step; a refusal is recorded and, unless the command path itself is gone, cleared
// from the card's own failure: an access point or firmware that says no is an answer to
// report, not a card that has stopped working.
fn (mut n Nic) join_step(ok bool) bool {
	n.join.steps_run++
	if ok { return true }
	n.join.failed_mask |= u32(1) << (n.join.steps_run - 1)
	if n.join.first_failed == 0 {
		n.join.first_failed = n.join.steps_run
		n.join.first_failure = n.failure
	}
	if !n.failure.path_broken() { n.failure = .none }
	return false
}

// The four station queues (5 to 8, one per access category), each fed by its own FIFO and
// named for station 0, as the reference's iwm_init_hw does before it authenticates. Stops at
// the first one the firmware refuses.
fn (mut n Nic) enable_station_queues() bool {
	for ac in 0 .. 4 {
		if !n.enable_tx_queue(bss_sta_id, dqa_min_mgmt_queue + u32(ac), tid_non_qos, edca_fifo[ac]) { return false }
	}
	// Each queue's write pointer was set to slot 0 just before its command: the host's own
	// cursor starts there too, with nothing in flight.
	n.tx_cur = 0
	n.tx_busy = 0
	n.station_queue_ready = true
	return true
}

fn (mut n Nic) add_bss_binding() bool {
	mut body := binding_cmd(fw_ctxt_action_add)
	if !n.send_cmd(cmd_binding, &body[0], binding_cmd_bytes) { return false }
	// Status 0 is success here, so an answer too short to hold a status must not be read as one.
	if n.resp_len < 4 { return n.fail(.response_malformed) }
	n.join.binding_status = n.resp_word()
	if n.join.binding_status != 0 { return n.fail(.command_failed) }
	return true
}

fn (mut n Nic) add_ap_station(net &Network) bool {
	mut body := ap_station_cmd(net)
	if !n.send_cmd(cmd_add_sta, &body[0], add_sta_cmd_bytes) { return false }
	if n.resp_len < 4 { return n.fail(.response_malformed) }
	n.join.add_sta_status = n.resp_word()
	if n.join.add_sta_status & add_sta_status_mask != add_sta_success { return n.fail(.command_failed) }
	return true
}

// The answer's own words are kept whatever they say: whether `status` 0 or 1 means success is
// the open question the first hardware run settles. The reference accepts 0.
fn (mut n Nic) protect_session(net &Network) bool {
	mut body := protect_session_cmd(net)
	if !n.send_cmd(cmd_time_event, &body[0], time_event_cmd_bytes) { return false }
	n.join.te_len = n.resp_len
	if n.resp_len >= time_event_answer_bytes {
		r := n.resp.virt
		n.join.te_status = n.frame_word(r, 0)
		n.join.te_id = n.frame_word(r, 4)
		n.join.te_unique = n.frame_word(r, 8)
		n.join.te_color = n.frame_word(r, 12)
	}
	if n.resp_len != time_event_answer_bytes { return n.fail(.response_malformed) }
	if n.join.te_status != 0 { return n.fail(.command_failed) }
	return true
}

// Give the firmware what it needs to talk to `net`. Returns true when the station for the
// access point exists (steps 1 to 5 succeeded; `n.join.complete`), false when the request was
// turned away (`n.join.refused`), a step was refused (`n.join.first_failed`) or the command
// path is gone (`n.failure`). A refused request sends nothing and touches nothing else.
pub fn (mut n Nic) join_contexts(net &Network) bool {
	if n.join_active { return n.join_refuse(.join_already_active) }
	if (n.stage != .configured && n.stage != .scanned) || n.scan.active {
		return n.join_refuse(.join_not_ready)
	}
	if net.channel < 1 || net.channel > 14 || !mac_plausible(net.bssid) {
		return n.join_refuse(.join_target_invalid)
	}
	n.join = JoinReport{}
	n.join.bssid = net.bssid
	ridx := min_basic_ridx(net)
	n.join.tx_ridx = u32(ridx)
	n.tx_rate_n_flags = tx_rate_n_flags(ridx, n.tx_antennas())
	// From the first command on, the firmware may hold state (a queue, a MAC context),
	// whatever it answers: a second join needs the image restarted.
	n.join_active = true
	if !n.join_step(n.enable_station_queues()) { return false } // 1
	if !n.join_step(n.send_phy_context(bss_phy_context, fw_ctxt_action_modify, u8(net.channel))) { return false } // 2
	mut mac := mac_context_cmd(n.mac, net, fw_ctxt_action_add)
	if !n.join_step(n.send_cmd(cmd_mac_context, &mac[0], mac_context_cmd_bytes)) { return false } // 3
	if !n.join_step(n.add_bss_binding()) { return false } // 4
	if !n.join_step(n.add_ap_station(net)) { return false } // 5
	n.join.complete = true
	_ = n.join_step(n.protect_session(net)) // 6: advisory, see the header
	// The time event's refusal is recorded; only a dead command path ends the join here.
	return !n.failure.path_broken()
}

// Names for the report, in step order.
pub fn join_step_name(step u32) &char {
	return match step {
		1 { c'station TX queues' }
		2 { c'PHY context channel' }
		3 { c'MAC context' }
		4 { c'binding' }
		5 { c'access point station' }
		6 { c'protecting time event' }
		else { c'unknown step' }
	}
}

// A time event notification (the firmware sent it on its own): timestamp 0, session 4, unique id
// 8, id and colour 12, action 16, status 20. Only counted and kept raw: the reference ignores it,
// and a log of when it came and what it said tells "the firmware never got onto the channel"
// from "the access point ignored us".
fn (mut n Nic) take_time_event(payload &u8, plen u32) {
	n.join.te_note_count++
	if plen >= 24 {
		n.join.te_note_action = n.frame_word(payload, 16)
		n.join.te_note_status = n.frame_word(payload, 20)
	}
}
