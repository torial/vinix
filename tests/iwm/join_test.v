// SPDX-License-Identifier: ISC
// M4, part one: the contexts the firmware needs before it will talk to an access point.
// Every expected byte below is typed from the reference driver's structures (OpenBSD
// if_iwmreg.h, if_iwm.c) or worked out by hand from its code, not computed with the driver's
// own constants, so a wrong offset in the driver cannot also be wrong here. The card model
// accepts these commands in the reference's order; that the real firmware insists on the same
// order is not established, and the first run on hardware is what says so.
module iwm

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

fn w16(b []u8, at int) u32 { return u32(b[at]) | u32(b[at + 1]) << 8 }

fn w32(b []u8, at int) u32 { return w16(b, at) | w16(b, at + 2) << 16 }

fn joined_rig() (&Rig, int) {
	mut rig := configured_rig()
	before := rig.card.commands.len
	net := ap_net(6, 7, typical_rates, 100)
	assert rig.nic.join_contexts(&net), '${rig.nic.failure} ${rig.nic.join}'
	return rig, before
}

// ---- the acknowledgement-rate bitmaps -----------------------------------------------

fn test_ack_rates_follow_the_reference_for_the_access_points_people_have() {
	// rates as listed (bit 7 = basic), expected CCK bitmap, expected OFDM bitmap
	cases := [
		// 1, 2, 5.5, 11 basic and OFDM optional: all four CCK rates; OFDM only the 6 Mb/s floor
		[typical_rates.clone(), [u8(0x0f)], [u8(0x01)]],
		// a 802.11g-only network: 6, 12 and 24 Mb/s basic; no CCK, so only the 1 Mb/s floor
		[[u8(0x8c), 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c], [u8(0x01)], [u8(0x25)]],
		// only 24 Mb/s basic: 12 Mb/s and 6 Mb/s are added below it (bits 5, 2, 0)
		[[u8(0x0c), 0x12, 0x18, 0xb0, 0x48], [u8(0x01)], [u8(0x25)]],
		// only 54 Mb/s basic: 24 and 12 Mb/s are added below it, and 54 itself is bit 11
		[[u8(0x0c), 0x6c + 0x80], [u8(0x01)], [u8(0x25), 0x08]],
		// only 11 Mb/s basic: 5.5 and 2 Mb/s are added below it, and 1 Mb/s
		[[u8(0x02), 0x04, 0x0b, 0x96], [u8(0x0f)], [u8(0x01)]],
		// the first element naming a rate decides: 2 Mb/s listed plain, then again as basic
		[[u8(0x04), 0x84], [u8(0x01)], [u8(0x01)]],
		// ... and the other way round
		[[u8(0x84), 0x04], [u8(0x03)], [u8(0x01)]],
		// nothing listed: the two floors
		[[]u8{}, [u8(0x01)], [u8(0x01)]],
	]
	for i, c in cases {
		net := ap_net(1, 1, c[0], 100)
		cck, ofdm := ack_rate_masks(&net)
		want_ofdm := u32(c[2][0]) | (if c[2].len > 1 { u32(c[2][1]) << 8 } else { u32(0) })
		assert cck == u32(c[1][0]), 'case ${i}: CCK ${cck:x}, wanted ${c[1][0]:x}'
		assert ofdm == want_ofdm, 'case ${i}: OFDM ${ofdm:x}, wanted ${want_ofdm:x}'
	}
}

// ---- the whole chain -----------------------------------------------------------------

fn test_the_join_contexts_are_added_in_the_reference_order() {
	mut rig, before := joined_rig()
	assert rig.card.commands[before..] == [cmd_scd_queue_cfg, cmd_scd_queue_cfg, cmd_scd_queue_cfg, cmd_scd_queue_cfg, cmd_phy_context, cmd_mac_context, cmd_binding, cmd_add_sta, cmd_time_event]
	j := rig.nic.join
	assert j.steps_run == 6 && j.failed_mask == 0 && j.first_failed == 0 && j.complete
	assert j.refused == .none
	assert rig.nic.join_active && rig.nic.failure == .none && rig.nic.stage == .configured
	assert rig.card.mac_ctx && rig.card.binding && rig.card.ap_sta && rig.card.time_event
	assert rig.card.phy_channel[0] == 6
	clean(rig)
}

fn test_the_phy_context_moves_to_the_access_points_channel() {
	rig, before := joined_rig()
	b := rig.card.bodies[before + 4]
	assert b.len == 36
	assert w32(b, 0) == 0 // PHY context 0, colour 0
	assert w32(b, 4) == 2 // action MODIFY
	assert b[16] == 1 && b[17] == 6 && b[18] == 0 // 2.4 GHz band, channel 6, 20 MHz
}

fn test_the_mac_context_has_the_reference_fields() {
	rig, before := joined_rig()
	b := rig.card.bodies[before + 5]
	assert b.len == 148
	assert w32(b, 0) == 0 && w32(b, 4) == 1 // MAC 0, action ADD
	assert w32(b, 8) == 5 && w32(b, 12) == 0 // BSS station, TSF A
	assert b[16..22] == model_mac // our own address
	assert b[24..30] == bss(7) // the access point
	assert w32(b, 32) == 0x0f && w32(b, 36) == 0x01 // acknowledgement rates
	assert w32(b, 40) == 0 && w32(b, 44) == 0 && w32(b, 48) == 0 // protection, preamble, slot
	assert w32(b, 52) == 0x44 // accept group frames, and beacons while not associated
	assert w32(b, 56) == 0 // no EDCA update asked for
	// The access-category table is indexed by transmit FIFO: background 0, best effort 1,
	// video 2, voice 3. Each row is cw_min, cw_max, aifsn, FIFO mask, TXOP in microseconds.
	want := [
		[15, 1023, 7, 1, 0], // background
		[15, 1023, 3, 2, 0], // best effort
		[7, 15, 2, 4, 3008], // video
		[3, 7, 2, 8, 1504], // voice
	]
	for fifo, row in want {
		at := 60 + 8 * fifo
		got := [int(w16(b, at)), int(w16(b, at + 2)), int(b[at + 4]), int(b[at + 5]), int(w16(b, at + 6))]
		assert got == row, 'FIFO ${fifo}: ${got} is not ${row}'
	}
	// 60 + 5*8 = 100: the station block, all zero while not associated (is_assoc 0).
	for i in 100 .. 148 { assert b[i] == 0, 'byte ${i} of the unassociated station block is ${b[i]}' }
}

fn test_the_binding_names_the_mac_and_the_phy_context_and_nothing_else() {
	rig, before := joined_rig()
	b := rig.card.bodies[before + 6]
	assert b.len == 24 // version 1: no LMAC id
	assert w32(b, 0) == 0 && w32(b, 4) == 1
	assert w32(b, 8) == 0 // macs[0]: MAC 0
	assert w32(b, 12) == 0xffffffff && w32(b, 16) == 0xffffffff // no other MACs
	assert w32(b, 20) == 0 // PHY context 0
}

fn test_the_access_point_station_has_the_reference_fields() {
	rig, before := joined_rig()
	b := rig.card.bodies[before + 7]
	assert b.len == 44
	assert b[0] == 0 // add, not modify
	assert w16(b, 2) == 0xffff // no aggregation sessions
	assert w32(b, 4) == 0 // MAC 0, colour 0
	assert b[8..14] == bss(7)
	assert b[16] == 0 // station 0
	assert w32(b, 24) == 0x3c000000 // station_flags_msk: 20 MHz, single stream
	assert w32(b, 40) == 0x1e0 // queues 5 to 8
}

fn test_the_time_event_protects_two_beacon_intervals() {
	rig, before := joined_rig()
	b := rig.card.bodies[before + 8]
	assert b.len == 36
	assert w32(b, 0) == 0 && w32(b, 4) == 1 && w32(b, 8) == 0 // MAC 0, ADD, BSS-station association
	assert w32(b, 12) == 0 // apply now
	assert w32(b, 16) == 50 // max delay: half an interval of 100
	assert w32(b, 20) == 0 && w32(b, 24) == 1
	assert w32(b, 28) == 200 // duration: two intervals
	assert b[32] == 1 && b[33] == 0
	assert w16(b, 34) == 0x0803 // host notification on start and end, start immediately
	j := rig.nic.join
	assert j.te_len == 16 && j.te_status == 0 && j.te_unique == 1
}

fn test_an_access_point_that_does_not_say_its_interval_gets_a_second_not_zero() {
	mut rig := configured_rig()
	before := rig.card.commands.len
	net := ap_net(1, 3, typical_rates, 0)
	assert rig.nic.join_contexts(&net)
	b := rig.card.bodies[before + 8]
	assert w32(b, 28) == 1024 && w32(b, 16) == 0
}

// ---- what is refused before anything is sent -----------------------------------------

fn test_an_impossible_target_is_turned_away_and_nothing_is_sent() {
	mut rig := configured_rig()
	before := rig.card.commands.len
	good := ap_net(6, 7, typical_rates, 100)
	mut bad_targets := []Network{}
	for ch in [u16(0), 15, 36, 65535] {
		mut t := good
		t.channel = ch
		bad_targets << t
	}
	for addr in [[u8(0), 0, 0, 0, 0, 0], [u8(0xff), 0xff, 0xff, 0xff, 0xff, 0xff], [u8(0x03), 0x11, 0x22, 0x33, 0x44, 0x55]] {
		mut t := good
		for i in 0 .. 6 { t.bssid[i] = addr[i] }
		bad_targets << t
	}
	for t in bad_targets {
		assert !rig.nic.join_contexts(&t)
		assert rig.nic.join.refused == .join_target_invalid, 'channel ${t.channel} ${t.bssid}'
		assert rig.nic.failure == .none && !rig.nic.join_active
	}
	assert rig.card.commands.len == before
	// The instrument can go green: the good target, asked for next, is joined.
	assert rig.nic.join_contexts(&good)
	assert rig.nic.join.refused == .none && rig.nic.join.complete
	clean(rig)
}

fn test_a_join_before_configuration_or_during_a_scan_is_turned_away() {
	mut early := regular_rig()
	before := early.card.commands.len
	net := ap_net(6, 7, typical_rates, 100)
	assert !early.nic.join_contexts(&net)
	assert early.nic.join.refused == .join_not_ready && early.card.commands.len == before
	mut scanning := configured_rig()
	scanning.card.air << air_beacon(bss(1), 'busy', 6, 52, true)
	assert scanning.nic.start_scan()
	n := scanning.card.commands.len
	assert !scanning.nic.join_contexts(&net)
	assert scanning.nic.join.refused == .join_not_ready && scanning.card.commands.len == n
	assert scanning.nic.scan.active // the scan was not disturbed
}

fn test_a_second_join_is_turned_away_and_does_not_touch_the_first_ones_report() {
	mut rig, before := joined_rig()
	n := rig.card.commands.len
	other := ap_net(11, 9, typical_rates, 100)
	assert !rig.nic.join_contexts(&other)
	assert rig.nic.join.refused == .join_already_active
	assert rig.card.commands.len == n // nothing sent
	assert rig.nic.join.complete && rig.nic.join.steps_run == 6 // the first join's report is intact
	assert rig.card.phy_channel[0] == 6
	_ = before
}

fn test_restarting_the_image_clears_the_join_so_another_network_can_be_joined() {
	mut rig, _ := joined_rig()
	fw := cmd_firmware(true)
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	rig.card.mac_ctx = false // a restarted card holds no contexts (the model does not reset itself)
	rig.card.binding = false
	rig.card.ap_sta = false
	rig.card.time_event = false
	assert rig.nic.configure_regular()
	assert !rig.nic.join_active && !rig.nic.join.complete
	other := ap_net(11, 9, typical_rates, 100)
	assert rig.nic.join_contexts(&other), '${rig.nic.failure} ${rig.nic.join}'
	assert rig.card.phy_channel[0] == 11
}

// ---- what the firmware may answer ---------------------------------------------------

fn test_a_refused_step_stops_the_chain_and_is_a_report_not_a_card_fault() {
	// code the card refuses, the step that is then the first failure, commands the card saw
	// (the four queue commands come first; the first refused one ends the chain)
	cases := [
		[int(cmd_scd_queue_cfg), 1, 1],
		[int(cmd_phy_context), 2, 5],
		[int(cmd_mac_context), 3, 6],
		[int(cmd_binding), 4, 7],
		[int(cmd_add_sta), 5, 8],
	]
	for c in cases {
		mut rig := configured_rig()
		rig.card.fail_code = u8(c[0])
		before := rig.card.commands.len
		net := ap_net(6, 7, typical_rates, 100)
		assert !rig.nic.join_contexts(&net), 'step ${c[1]}'
		j := rig.nic.join
		assert j.first_failed == u32(c[1]) && j.first_failure == .command_failed
		assert j.failed_mask == u32(1) << u32(c[1] - 1)
		assert j.steps_run == u32(c[1]) && !j.complete
		assert rig.card.commands.len - before == c[2], 'step ${c[1]} sent ${rig.card.commands.len - before}'
		assert rig.nic.failure == .none // the card still answers; it is not a fault
		// Once any command has gone out the firmware may hold state: the join is
		// marked active so that the caller restarts the image rather than adding it twice.
		assert rig.nic.join_active
		clean(rig)
	}
}

fn test_a_binding_answer_that_carries_no_status_is_not_read_as_success() {
	// Status 0 means success for a binding, so "no answer words" must not look like it.
	mut rig := configured_rig()
	rig.card.binding_short = true
	net := ap_net(6, 7, typical_rates, 100)
	assert !rig.nic.join_contexts(&net)
	assert rig.nic.join.first_failed == 4 && rig.nic.join.first_failure == .response_malformed
	assert !rig.nic.join.complete
}

fn test_a_binding_status_other_than_zero_is_a_refusal_and_is_kept() {
	mut rig := configured_rig()
	rig.card.binding_status = 3
	net := ap_net(6, 7, typical_rates, 100)
	assert !rig.nic.join_contexts(&net)
	assert rig.nic.join.first_failed == 4 && rig.nic.join.binding_status == 3
}

fn test_a_station_status_other_than_success_is_a_refusal_and_is_kept() {
	mut rig := configured_rig()
	rig.card.add_sta_status = 2
	net := ap_net(6, 7, typical_rates, 100)
	assert !rig.nic.join_contexts(&net)
	assert rig.nic.join.first_failed == 5 && rig.nic.join.add_sta_status == 2 && !rig.nic.join.complete
}

fn test_a_refused_time_event_is_recorded_and_the_join_goes_on() {
	// The reference accepts status 0; whether that is the real polarity is open, so the raw
	// word is kept and the join still counts as complete: the event only protects the
	// association.
	for status in [u32(1), 2, 0x80000000] {
		mut rig := configured_rig()
		rig.card.te_status = status
		net := ap_net(6, 7, typical_rates, 100)
		assert rig.nic.join_contexts(&net)
		j := rig.nic.join
		assert j.complete && j.steps_run == 6 && j.first_failed == 6 && j.failed_mask == 0x20
		assert j.te_status == status && j.te_len == 16 && j.te_unique == 1
		assert rig.nic.failure == .none
	}
	mut rig := configured_rig()
	rig.card.fail_code = cmd_time_event
	net := ap_net(6, 7, typical_rates, 100)
	assert rig.nic.join_contexts(&net)
	assert rig.nic.join.complete && rig.nic.join.first_failed == 6 && rig.nic.join.te_len == 0
}

fn test_a_time_event_answer_that_is_too_short_is_malformed_and_its_words_are_not_read() {
	mut rig := configured_rig()
	rig.card.te_short = true
	rig.card.te_status = 0x77
	net := ap_net(6, 7, typical_rates, 100)
	assert rig.nic.join_contexts(&net)
	j := rig.nic.join
	assert j.first_failed == 6 && j.first_failure == .response_malformed
	assert j.te_len == 8 && j.te_status == 0 // nothing was read out of an answer that was not whole
}

fn test_a_card_that_stops_answering_is_a_fault_and_ends_the_join() {
	mut rig := configured_rig()
	rig.card.no_responses = true
	net := ap_net(6, 7, typical_rates, 100)
	assert !rig.nic.join_contexts(&net)
	assert rig.nic.failure == .command_timeout // this one is a fault: the path is gone
	assert rig.nic.join.first_failed == 1 && rig.nic.join.steps_run == 1
}

// ---- the model can say no ------------------------------------------------------------

fn test_the_card_model_refuses_the_chain_out_of_order() {
	// If the model accepted anything, every test above would pass for any driver.
	mut rig := configured_rig()
	mut binding := binding_cmd(fw_ctxt_action_add)
	assert !rig.nic.send_cmd(cmd_binding, &binding[0], binding_cmd_bytes) // no MAC context yet
	assert rig.nic.failure == .command_failed
	rig.nic.failure = .none
	net := ap_net(6, 7, typical_rates, 100)
	mut sta := ap_station_cmd(&net)
	assert !rig.nic.send_cmd(cmd_add_sta, &sta[0], add_sta_cmd_bytes) // no MAC context or binding
	rig.nic.failure = .none
	mut te := protect_session_cmd(&net)
	assert !rig.nic.send_cmd(cmd_time_event, &te[0], time_event_cmd_bytes) // no station
}

fn test_each_station_queue_is_enabled_for_station_zero_with_its_own_fifo() {
	rig, before := joined_rig()
	// queue, FIFO: best effort 1, background 0, video 2, voice 3
	want := [[5, 1], [6, 0], [7, 2], [8, 3]]
	for i, w in want {
		b := rig.card.bodies[before + i]
		assert b.len == 12
		assert b[0] == 0 && b[1] == 0 && b[2] == 0, 'queue ${w[0]}: token, station, TID'
		assert b[3] == u8(w[0]) && b[4] == 1 && b[5] == 0, 'queue ${w[0]}: queue, enable, aggregate'
		assert b[6] == u8(w[1]), 'queue ${w[0]}: FIFO ${b[6]}, wanted ${w[1]}'
		assert b[7] == 64 && w32(b, 8) == 0 // the reference's frame limit; no starting sequence number
	}
	assert rig.card.station_queues == 0x1e0
}
