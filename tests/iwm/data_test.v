// SPDX-License-Identifier: ISC
// M4, part four: the data path against the modelled card and access point. The commands that
// follow the association are checked by the model against the reference driver's layouts (typed
// there from the reference, not from the driver's constants), the frames the access point hears
// are decoded from the standard's layouts, and every way a received frame can be set aside has a
// counter that a frame built to hit it moves. That the real firmware and access point agree is for
// a hardware run to say.
module iwm

fn clean_up(rig &Rig) {
	assert rig.card.rejected == 0, rig.card.reject_why
	assert rig.card.locked_prph == 0
	assert rig.nic.locks == 1 // the data path keeps the card awake
	assert rig.card.rx_dropped == 0
}

fn front_bytes(rig &Rig) []u8 {
	f, n := rig.nic.eth_front()
	mut out := []u8{}
	for i in 0 .. int(n) { out << unsafe { f[i] } }
	return out
}

fn eth_frame(dest []u8, kind u16, payload []u8) []u8 {
	mut e := dest.clone()
	e << model_mac[..]
	e << [u8(kind >> 8), u8(kind & 0xff)]
	e << payload
	return e
}

fn send_eth(rig &Rig, e []u8) DataSend {
	mut r := unsafe { rig }
	return r.nic.data_send(e.data, u32(e.len))
}

fn tick(rig &Rig, now u64) {
	mut r := unsafe { rig }
	r.nic.data_tick(now)
}

fn take_front(rig &Rig) {
	mut r := unsafe { rig }
	r.nic.eth_pop()
}

// ---- after the association ----

fn test_finishing_the_association_sends_what_the_reference_sends_and_starts_the_data_path() {
	mut rig, _ := data_rig()
	p := rig.nic.post
	assert p.attempted && p.modify && p.up
	assert p.steps_run == 4 && p.failed_mask == 0 && p.first_failed == 0
	assert p.timed && p.beacon_waited == 0 // the beacon was heard during the exchange
	assert rig.nic.data.up && rig.nic.data.holds_awake
	assert rig.nic.failure == .none
	// The order the reference sends them in, straight after the protecting time event.
	n := rig.card.commands.len
	assert rig.card.commands[n - 5..] == [u8(0x29), 0x28, 0xd0, 0xa9, 0x2c]
	// The MAC context update: associated, the id without its top bits, the beacon timing.
	b := rig.card.mac_modify_body
	assert rig.card.mac_modified == 1
	assert w32(b, 100) == 1 && w32(b, 136) == 5 // is_assoc, assoc_id
	assert w32(b, 116) == 100 && w32(b, 124) == 200 // beacon interval, DTIM interval (period 2)
	assert w32(b, 132) == 10 // listen interval
	assert b[52] == 0x04 // group frames only: the foreign-beacon filter is gone
	// Power saving off, and a keep-alive of the 25-second minimum.
	assert w16(rig.card.power_body, 4) == 0 && w16(rig.card.power_body, 6) == 25
	assert p.keep_alive_s == 25
	// This firmware image has no low-latency quota word: the 48-byte layout.
	assert rig.card.quota_body.len == 48 && p.quota_bytes == 48 && !p.quota_skipped
	// The card is awake for as long as the path is up.
	assert rig.card.nic_awake
	clean_up(rig)
}

fn test_without_a_beacon_it_waits_and_falls_back_to_the_context_as_it_was() {
	mut rig, net := ap_rig()
	assert associate_rig(rig, &net) == .associated
	t0 := rig.card.time
	assert finish_rig(rig, &net, true)
	p := rig.nic.post
	assert p.beacon_waited == 300 && !p.timed
	assert rig.card.time - t0 >= u64(300) * 1000000
	assert rig.card.mac_modified == 1 // the model checked: beacons still passed, no station block
	assert rig.card.mac_modify_body[52] & 0x40 != 0 && w32(rig.card.mac_modify_body, 100) == 0
	assert p.steps_run == 4 && p.failed_mask == 0 && rig.nic.data.up
	clean_up(rig)
}

fn test_a_beacon_that_arrives_during_the_wait_is_used() {
	mut rig, net := ap_rig()
	assert associate_rig(rig, &net) == .associated
	rig.card.ap_stamp = 424242
	rig.card.ap_send_beacon()
	assert finish_rig(rig, &net, true)
	assert rig.nic.post.timed && rig.nic.post.beacon_waited <= 2
	assert rig.nic.beacon.rstamp == 424242 && rig.nic.beacon.dtim_period == 2 && rig.nic.beacon.dtim_count == 1
	assert rig.nic.beacon.tsf == 0x0000000100000000 && rig.nic.beacon.interval == 100
	clean_up(rig)
}

fn test_a_beacon_with_no_tim_gives_no_station_block() {
	mut rig, net := ap_rig()
	rig.card.ap_no_tim = true
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated
	assert finish_rig(rig, &net, true)
	assert rig.nic.beacon.seen && rig.nic.beacon.dtim_period == 0
	assert !rig.nic.post.timed
	assert w32(rig.card.mac_modify_body, 100) == 0
	clean_up(rig)
}

fn test_the_bare_variant_skips_the_mac_update_and_nothing_else() {
	mut rig, net := ap_rig()
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated
	assert finish_rig(rig, &net, false)
	n := rig.card.commands.len
	assert rig.card.commands[n - 4..] == [u8(0x29), 0xd0, 0xa9, 0x2c]
	assert rig.card.mac_modified == 0
	assert !rig.nic.post.modify && rig.nic.post.steps_run == 4 && rig.nic.data.up
	clean_up(rig)
}

fn test_a_step_the_firmware_refuses_is_recorded_and_the_data_path_still_starts() {
	mut rig, net := ap_rig()
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated
	rig.card.fail_code = 0xd0 // the multicast filter
	assert finish_rig(rig, &net, true)
	p := rig.nic.post
	assert p.failed_mask == 0b10 && p.first_failed == 2 && p.steps_run == 4
	assert rig.nic.data.up && rig.nic.failure == .none
	clean_up(rig)
}

fn test_a_dead_command_path_stops_before_the_data_path() {
	mut rig, net := ap_rig()
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated
	rig.card.no_responses = true
	assert !finish_rig(rig, &net, true)
	assert rig.nic.failure.path_broken()
	assert !rig.nic.data.up && !rig.nic.post.up
	assert rig.nic.locks == 0 // nothing was left holding the card awake
}

fn test_a_firmware_that_shares_time_itself_gets_no_quota_command() {
	mut rig, net := ap_rig()
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated
	rig.nic.fw_dynamic_quota = true
	assert finish_rig(rig, &net, true)
	assert rig.card.quota_body.len == 0 && rig.nic.post.quota_skipped && rig.nic.post.steps_run == 3
	assert counts_of(rig, 0x2c) == 0
}

fn test_the_low_latency_firmware_gets_the_longer_quota_layout() {
	mut rig, net := ap_rig()
	rig.card.ap_send_beacon()
	assert associate_rig(rig, &net) == .associated
	rig.nic.fw_quota_v2 = true
	assert finish_rig(rig, &net, true)
	assert rig.card.quota_body.len == 64 && rig.nic.post.quota_bytes == 64
}

fn test_finishing_is_refused_unless_an_association_was_accepted_for_this_network() {
	mut rig, net := ap_rig()
	before := rig.card.commands.len
	assert !finish_rig(rig, &net, true) // nothing was associated yet
	assert rig.card.commands.len == before && !rig.nic.post.attempted && !rig.nic.data.up
	rig.card.ap_assoc_status = 17
	assert associate_rig(rig, &net) == .assoc_rejected
	assert !finish_rig(rig, &net, true)
	// An accepted association, but for another access point's description.
	mut rig2, net2 := ap_rig()
	assert associate_rig(rig2, &net2) == .associated
	other := ap_net(6, 8, typical_rates, 100)
	assert !finish_rig(rig2, &other, true)
	assert rig2.nic.locks == 0 && !rig2.nic.data.up
	// And once is all: a second finish sends nothing.
	rig2.card.ap_send_beacon()
	assert finish_rig(rig2, &net2, true)
	sent := rig2.card.commands.len
	assert !finish_rig(rig2, &net2, true)
	assert rig2.card.commands.len == sent && rig2.nic.locks == 1
}

fn test_the_power_table_keep_alive_is_three_dtim_periods_when_that_is_longer() {
	mut out := [mac_power_cmd_bytes]u8{}
	assert mac_power_cmd(1, 100, &out[0]) == 25
	assert mac_power_cmd(3, 100, &out[0]) == 25 // 900 ms: under the minimum
	assert mac_power_cmd(10, 1000, &out[0]) == 30 // 30000 ms
	assert w16(out[..], 6) == 30 && w16(out[..], 4) == 0
	assert mac_power_cmd(0, 100, &out[0]) == 25 // an unknown period counts as 1
	assert mac_power_cmd(1, 8300, &out[0]) == 25 // 24900 ms rounds up from below the minimum
	assert mac_power_cmd(1, 8400, &out[0]) == 26 // 25200 ms rounds up to 26
}

// ---- sending ----

fn test_a_data_frame_goes_out_without_waiting_and_the_access_point_hears_it() {
	mut rig, _ := data_rig()
	e := eth_frame(bss(9), 0x0800, [u8(0xde), 0xad, 0xbe, 0xef])
	t0 := rig.card.time
	sent0 := rig.nic.tx.sent
	assert send_eth(rig, e) == .queued
	assert rig.card.time == t0 // no sleep, no polling loop
	assert rig.nic.tx.sent == sent0 + 1 && rig.nic.data.tx_queued == 1
	assert rig.nic.tx_busy != 0 // the slot waits for its answer
	assert rig.card.ap_eth_rx == [e]
	assert rig.card.ap_ignored == 0
	// The TX command: data TID 0, no PM timeout, retry limit 7, acknowledged.
	cmd := rig.card.tx_cmds[rig.card.tx_cmds.len - 1]
	assert cmd[51] == 0 && w16(cmd, 52) == 0 && cmd[50] == 7 && w32(cmd, 4) & 8 != 0
	// The answer, read by the poll, frees the slot.
	_ = rig.nic.poll_rx()
	assert rig.nic.tx_busy == 0 && rig.nic.tx.acked >= 1 && rig.nic.tx.failed == 0
	clean_up(rig)
}

fn test_data_goes_at_the_rate_management_frames_did() {
	mut rig, _ := data_rig()
	assert send_eth(rig, eth_frame(bss(9), 0x0800, [u8(1)])) == .queued
	last := rig.card.tx_cmds.len - 1
	assert w32(rig.card.tx_cmds[last], 12) == w32(rig.card.tx_cmds[0], 12)
}

fn test_a_frame_the_access_point_did_not_acknowledge_is_counted_as_failed() {
	mut rig, _ := data_rig()
	rig.card.tx_status = 4
	assert send_eth(rig, eth_frame(bss(9), 0x0800, [u8(1)])) == .queued
	failed0 := rig.nic.tx.failed
	_ = rig.nic.poll_rx()
	assert rig.nic.tx.failed == failed0 + 1
	assert rig.card.ap_eth_rx.len == 0 // never heard
}

fn test_the_transmit_slots_run_out_and_the_reaper_gives_them_back() {
	mut rig, _ := data_rig()
	rig.card.tx_no_answer = true
	e := eth_frame(bss(9), 0x0800, [u8(1)])
	for _ in 0 .. 32 { assert send_eth(rig, e) == .queued }
	assert send_eth(rig, e) == .no_slot
	assert rig.nic.data.tx_no_slot == 1 && rig.nic.tx.refused_full == 1
	assert rig.card.ap_eth_rx.len == 32 // all 32 went out, the 33rd did not
	// Not yet overdue: nothing is freed.
	tick(rig, rig.card.time + u64(2) * 1000000000)
	assert rig.nic.data.tx_reaped == 0 && send_eth(rig, e) == .no_slot
	// Overdue: all 32 are freed and counted.
	tick(rig, rig.card.time + u64(4) * 1000000000)
	assert rig.nic.data.tx_reaped == 32 && rig.nic.tx_busy == 0
	assert send_eth(rig, e) == .queued
}

fn test_a_late_answer_to_a_reaped_slot_is_a_stray_not_a_second_free() {
	mut rig, _ := data_rig()
	rig.card.tx_no_answer = true
	e := eth_frame(bss(9), 0x0800, [u8(1)])
	assert send_eth(rig, e) == .queued
	tick(rig, rig.card.time + u64(4) * 1000000000)
	assert rig.nic.data.tx_reaped == 1
	stray0 := rig.nic.tx.stray
	// The answer arrives after all.
	rig.card.tx_no_answer = false
	mut p := []u8{len: 44}
	p[0] = 1
	put16(p.data, 36, 1)
	idx := u8(rig.nic.tx_cur - 1)
	rig.card.deliver(0x1c, 0, idx, 5, p)
	_ = rig.nic.poll_rx()
	assert rig.nic.tx.stray == stray0 + 1 && rig.nic.tx_busy == 0
}

fn test_sending_is_refused_for_what_cannot_be_sent_and_nothing_goes_out() {
	mut rig, net := ap_rig()
	e := eth_frame(bss(9), 0x0800, [u8(1)])
	// Associated, but the data path is not up.
	assert associate_rig(rig, &net) == .associated
	assert send_eth(rig, e) == .not_up && rig.nic.data.tx_not_up == 1
	rig.card.ap_send_beacon()
	assert finish_rig(rig, &net, true)
	frames := rig.card.tx_frames.len
	assert send_eth(rig, e[..13]) == .short
	mut other := e.clone()
	other[11] ^= 1
	assert send_eth(rig, other) == .wrong_source
	big := eth_frame(bss(9), 0x0800, []u8{len: 1586}) // 1600 bytes of Ethernet: 1618 on the air
	assert send_eth(rig, big) == .oversize
	assert rig.nic.data.tx_short == 1 && rig.nic.data.tx_source == 1 && rig.nic.data.tx_oversize == 1
	assert rig.card.tx_frames.len == frames
	// The biggest ordinary frame is fine.
	assert send_eth(rig, eth_frame(bss(9), 0x0800, []u8{len: 1500})) == .queued
	clean_up(rig)
}

fn test_an_idle_association_is_kept_alive_with_a_null_frame() {
	mut rig, _ := data_rig()
	start := rig.card.time
	tick(rig, start + u64(29) * 1000000000)
	assert rig.nic.data.tx_keepalive == 0
	tick(rig, start + u64(31) * 1000000000)
	assert rig.nic.data.tx_keepalive == 1
	last := rig.card.ap_data_heard[rig.card.ap_data_heard.len - 1]
	assert last.len == 24 && last[0] == 0x48 && last[1] == 0x01
	assert rig.card.ap_eth_rx.len == 0 // a null frame carries nothing
	// Not again straight away, and not at all after the access point dropped us.
	tick(rig, start + u64(32) * 1000000000)
	assert rig.nic.data.tx_keepalive == 1
	rig.nic.data.dropped = true
	tick(rig, start + u64(100) * 1000000000)
	assert rig.nic.data.tx_keepalive == 1
	_ = rig.nic.poll_rx()
}

fn test_traffic_postpones_the_keep_alive() {
	mut rig, _ := data_rig()
	start := rig.card.time
	rig.card.time = start + u64(25) * 1000000000
	assert send_eth(rig, eth_frame(bss(9), 0x0800, [u8(1)])) == .queued
	tick(rig, start + u64(40) * 1000000000) // 15 s after the last frame
	assert rig.nic.data.tx_keepalive == 0
	tick(rig, start + u64(56) * 1000000000)
	assert rig.nic.data.tx_keepalive == 1
}

// ---- receiving ----

fn test_a_frame_from_the_access_point_arrives_as_the_ethernet_frame_it_carried() {
	mut rig, _ := data_rig()
	rig.card.ap_send_data(model_mac[..], bss(9), 0x0800, [u8(1), 2, 3])
	deliver_rig(rig)
	assert rig.nic.eth_pending() && rig.nic.data.rx_queued == 1
	mut want := model_mac[..].clone()
	want << bss(9)
	want << [u8(0x08), 0x00, 1, 2, 3]
	assert front_bytes(rig) == want
	take_front(rig)
	assert !rig.nic.eth_pending()
	f, n := rig.nic.eth_front()
	assert isnil(f) && n == 0
	// While the path is up the card's frames are not stragglers of a scan.
	assert rig.nic.scan_idle_frames == 0
	clean_up(rig)
}

fn test_a_broadcast_is_taken_and_our_own_broadcast_relayed_back_is_not() {
	mut rig, _ := data_rig()
	bcast := [u8(0xff), 0xff, 0xff, 0xff, 0xff, 0xff]
	rig.card.ap_send_data(bcast, bss(9), 0x0806, [u8(7)])
	rig.card.ap_send_data(bcast, model_mac[..], 0x0806, [u8(8)]) // the access point relays our own ARP
	deliver_rig(rig)
	assert rig.nic.data.rx_queued == 1
	assert rig.nic.data.rx_drop[int(RxDrop.own_source)] == 1
	assert front_bytes(rig)[..6] == bcast
}

fn test_every_way_of_setting_a_received_frame_aside_moves_its_own_counter() {
	mut rig, _ := data_rig()
	mut f := rig.card.ap_data_frame(model_mac[..], bss(9), 0x0800, [u8(1)])
	// Encrypted.
	mut p := f.clone()
	p[1] |= 0x40
	rig.card.ap_emit(p)
	// From another access point.
	mut o := f.clone()
	o[15] ^= 1
	rig.card.ap_emit(o)
	// For another station.
	mut s := f.clone()
	s[9] ^= 1
	rig.card.ap_emit(s)
	// A null frame, and one that is not a data frame at all (a control frame).
	mut nul := f.clone()
	nul[0] = 0x48
	rig.card.ap_emit(nul)
	mut ctl := f.clone()
	ctl[0] = 0xd4
	rig.card.ap_emit(ctl)
	// A fragment, an LLC header that is not SNAP, and one that is too short.
	mut fr := f.clone()
	fr[22] = 0x01
	rig.card.ap_emit(fr)
	mut llc := f.clone()
	llc[24] = 0x42
	rig.card.ap_emit(llc)
	rig.card.ap_emit(f[..20])
	deliver_rig(rig)
	d := rig.nic.data
	assert d.rx_frames == 8
	assert d.rx_drop[int(RxDrop.protected)] == 1
	assert d.rx_drop[int(RxDrop.wrong_bss)] == 1
	assert d.rx_drop[int(RxDrop.not_for_us)] == 1
	assert d.rx_drop[int(RxDrop.other_subtype)] == 1
	assert d.rx_ctrl == 1
	assert d.rx_drop[int(RxDrop.fragment)] == 1
	assert d.rx_drop[int(RxDrop.no_snap)] == 1
	assert d.rx_drop[int(RxDrop.short)] == 1 // 20 bytes: longer than the notification's minimum, shorter than a data header
	assert d.rx_queued == 0 && !rig.nic.eth_pending()
}

fn test_a_frame_the_card_flags_as_bad_is_counted_and_not_delivered() {
	mut rig, _ := data_rig()
	rig.card.ap_bad_crc = true
	rig.card.ap_send_data(model_mac[..], bss(9), 0x0800, [u8(1)])
	deliver_rig(rig)
	assert rig.nic.data.rx_status == 1 && rig.nic.data.rx_queued == 0
}

fn test_a_full_ring_drops_the_newest_and_counts_it() {
	mut rig, _ := data_rig()
	for i in 0 .. 17 {
		rig.card.ap_send_data(model_mac[..], bss(9), 0x0800, [u8(i)])
	}
	deliver_rig(rig)
	assert rig.nic.data.rx_queued == 16 && rig.nic.data.rx_ring_full == 1
	// In order, oldest first.
	for i in 0 .. 16 {
		assert front_bytes(rig)[14] == u8(i)
		take_front(rig)
	}
	assert !rig.nic.eth_pending()
	// Room again.
	rig.card.ap_send_data(model_mac[..], bss(9), 0x0800, [u8(99)])
	deliver_rig(rig)
	assert front_bytes(rig)[14] == 99
}

fn test_a_retransmission_is_dropped_but_a_new_frame_with_the_same_number_is_not() {
	mut rig, _ := data_rig()
	mut f := rig.card.ap_data_frame(model_mac[..], bss(9), 0x0800, [u8(1)])
	f[22] = 0x50 // sequence number 5
	rig.card.ap_emit(f)
	mut retry := f.clone()
	retry[1] |= 0x08
	rig.card.ap_emit(retry) // the same frame again, marked as a retry
	mut again := f.clone() // the same number without the retry bit: a new frame
	rig.card.ap_emit(again)
	mut next := f.clone()
	next[22] = 0x60
	next[1] |= 0x08
	rig.card.ap_emit(next) // a retry of a different number
	deliver_rig(rig)
	assert rig.nic.data.rx_duplicate == 1 && rig.nic.data.rx_queued == 3
}

fn test_group_frames_are_never_taken_for_retransmissions() {
	mut rig, _ := data_rig()
	bcast := [u8(0xff), 0xff, 0xff, 0xff, 0xff, 0xff]
	mut f := rig.card.ap_data_frame(bcast, bss(9), 0x0806, [u8(1)])
	f[22] = 0x50
	rig.card.ap_emit(f)
	mut retry := f.clone()
	retry[1] |= 0x08
	rig.card.ap_emit(retry)
	deliver_rig(rig)
	assert rig.nic.data.rx_duplicate == 0 && rig.nic.data.rx_queued == 2
}

// ---- the access point's management frames while the path is up ----

fn test_a_deauthentication_is_noticed_with_its_reason() {
	mut rig, _ := data_rig()
	assert !rig.nic.data.dropped
	rig.card.ap_send(0xc0, [u8(7), 0])
	deliver_rig(rig)
	assert rig.nic.data.dropped && rig.nic.data.drop_kind == 0xc0 && rig.nic.data.drop_reason == 7
	// A disassociation is the same.
	mut rig2, _ := data_rig()
	rig2.card.ap_send(0xa0, [u8(8), 0])
	deliver_rig(rig2)
	assert rig2.nic.data.dropped && rig2.nic.data.drop_kind == 0xa0 && rig2.nic.data.drop_reason == 8
}

fn test_a_deauthentication_that_is_not_ours_does_not_drop_the_link() {
	mut rig, _ := data_rig()
	rig.card.ap_to_other = true // addressed to another station
	rig.card.ap_send(0xc0, [u8(7), 0])
	deliver_rig(rig)
	assert !rig.nic.data.dropped
	rig.card.ap_to_other = false
	rig.card.ap_from_other = true // from another access point
	rig.card.ap_send(0xc0, [u8(7), 0])
	deliver_rig(rig)
	assert !rig.nic.data.dropped && rig.nic.data.rx_mgmt_other == 1
}

fn test_beacons_while_the_path_is_up_update_the_timing_and_deliver_nothing() {
	mut rig, _ := data_rig()
	before := rig.nic.beacon.count
	rig.card.ap_stamp = 9000
	rig.card.ap_send_beacon()
	deliver_rig(rig)
	assert rig.nic.data.rx_beacons == 1 && rig.nic.beacon.count == before + 1
	assert rig.nic.beacon.rstamp == 9000
	assert !rig.nic.eth_pending()
}

// ---- stopping ----

fn test_stopping_lets_the_card_sleep_and_the_path_stop_taking_frames() {
	mut rig, _ := data_rig()
	assert rig.card.nic_awake
	rig.nic.data_stop()
	assert !rig.nic.data.up && rig.nic.locks == 0 && !rig.card.nic_awake
	rig.nic.data_stop() // twice is harmless
	assert rig.nic.locks == 0
	// ...including when something else holds the card awake: a second stop is not its release.
	assert rig.nic.nic_lock()
	rig.nic.data_stop()
	assert rig.nic.locks == 1
	rig.nic.nic_unlock()
	assert send_eth(rig, eth_frame(bss(9), 0x0800, [u8(1)])) == .not_up
	// Frames are stragglers again.
	rig.card.ap_send_data(model_mac[..], bss(9), 0x0800, [u8(1)])
	idle := rig.nic.scan_idle_frames
	deliver_rig(rig)
	assert rig.nic.scan_idle_frames == idle + 2 && !rig.nic.eth_pending()
}

fn test_stopping_after_the_card_was_reset_does_not_release_a_lock_that_is_gone() {
	mut rig, _ := data_rig()
	rig.nic.stop_device() // clears the lock count along with everything else
	assert rig.nic.locks == 0
	rig.nic.data_stop()
	assert rig.nic.locks == 0 && !rig.nic.data.up && !rig.nic.data.holds_awake
}

fn test_a_fresh_image_forgets_the_last_session() {
	mut rig, _ := data_rig()
	rig.card.ap_send_data(model_mac[..], bss(9), 0x0800, [u8(1)])
	deliver_rig(rig)
	assert rig.nic.data.rx_queued == 1
	rig.nic.data_reset()
	d := rig.nic.data
	assert !d.up && d.rx_queued == 0 && d.ring_head == 0 && d.ring_tail == 0 && d.tx_queued == 0
	assert !rig.nic.eth_pending() && !rig.nic.beacon.seen && !rig.nic.post.attempted
}
