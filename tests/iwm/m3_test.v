// SPDX-License-Identifier: ISC
// M3: configuring the REGULAR image and scanning, against the card model in
// fake_card.v. What the model enforces about the order of commands comes from
// the reference driver's order, not from measurements of silicon, so a pass
// here shows the driver's logic and the shape of what it sends, nothing more.
// Each attacker below is the real input that guard exists for (a beacon whose
// element overruns its frame, a table that overflows, a scan that never ends),
// not a gentle variation of a good one.
module iwm

// ---- configuring ------------------------------------------------------------------

fn test_the_regular_image_is_configured_in_the_reference_order() {
	mut rig := regular_rig()
	before := rig.card.commands.len
	assert rig.nic.configure_regular()
	got := rig.card.commands[before..].clone()
	mut want := [cmd_tx_ant_config]
	for _ in 0 .. 15 { want << cmd_phy_db }
	want << [cmd_phy_config, cmd_bt_config, cmd_dqa_enable, cmd_scd_queue_cfg, cmd_add_sta]
	want << [cmd_phy_context, cmd_phy_context, cmd_phy_context, cmd_thermal_backoff, cmd_power_table]
	assert got == want
	assert rig.nic.cfg.failed_mask == 0 && rig.nic.cfg.first_failed == 0
	assert rig.nic.cfg.steps_run == 12
	assert rig.nic.cfg.add_sta_status & 0xff == 1
	assert rig.card.phy_ctx == 3 && rig.card.aux_sta && rig.card.dqa_enabled && rig.card.aux_enabled
	// Only the DQA switch has a group, and it is the data-path one.
	mut grouped := 0
	for g in rig.card.groups[before..] { if g != 0 { grouped++ } }
	assert grouped == 1
	assert rig.nic.lenient_misses == 0 && rig.nic.stray_responses == 0
	clean(rig)
}

fn test_the_dqa_command_carries_the_wide_header_and_its_queue_number() {
	mut rig := configured_rig()
	mut at := -1
	for i, c in rig.card.commands { if c == cmd_dqa_enable && rig.card.groups[i] == group_data_path { at = i } }
	assert at >= 0
	assert rig.card.bodies[at] == [u8(0), 0, 0, 0] // cmd queue 0
	clean(rig)
}

fn test_the_phy_database_comes_back_in_the_reference_order_whatever_order_it_arrived() {
	mut rig := new_rig()
	mut set := default_phy_db()
	set.reverse_in_place() // transmit power first, configuration last
	rig.card.phy_db_set = set
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	before := rig.card.commands.len
	assert rig.nic.configure_regular()
	mut sent := [][]u8{}
	for i in before .. rig.card.commands.len {
		if rig.card.commands[i] == cmd_phy_db { sent << rig.card.bodies[i] }
	}
	// Configuration, calibration, four PAPD groups, nine transmit-power groups,
	// each carrying exactly the bytes the INIT image sent.
	assert sent.len == 15
	want := default_phy_db()
	for i in 0 .. 15 { assert sent[i] == want[i], 'entry ${i}' }
	papd, txp := rig.nic.phy_db_counts_pair()
	assert papd == 4 && txp == 9
	clean(rig)
}

fn (n &Nic) phy_db_counts_pair() (u32, u32) {
	_, _, p, t := n.phy_db_counts()
	return p, t
}

fn test_phy_database_notifications_that_cannot_be_kept_are_counted_by_reason() {
	mut rig := new_rig()
	mut set := default_phy_db()
	// A type nobody defined, the unused 3, a group beyond the table, a length that
	// runs past the notification, and one longer than an entry can hold.
	set << [u8(9), 0, 2, 0, 1, 1]
	set << [u8(3), 0, 2, 0, 1, 1]
	set << [u8(4), 0, 4, 0, 12, 0, 1, 1]
	set << [u8(1), 0, 200, 0, 1, 2]
	rig.card.phy_db_set = set
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	// One section longer than an entry holds. No 4 KiB receive buffer can carry
	// it, so it is handed to the store directly, with a notification length that
	// would not stop it.
	mut huge := []u8{len: 4 + phy_db_entry_bytes + 1 + 8}
	huge[0] = 1
	huge[2] = u8((phy_db_entry_bytes + 1) & 0xff)
	huge[3] = u8((phy_db_entry_bytes + 1) >> 8)
	rig.nic.phy_db_store(huge.data, u32(huge.len))
	assert rig.nic.phy_db.rejected_type == 2
	assert rig.nic.phy_db.rejected_group == 1
	assert rig.nic.phy_db.rejected_length == 2
	assert rig.nic.phy_db.last_bad_size == phy_db_entry_bytes + 1
	assert rig.nic.phy_db.largest_seen == phy_db_entry_bytes + 1 // claims count even when refused
	// What was good is still there, and the bad entries did not displace it.
	_, _, papd, txp := rig.nic.phy_db_counts()
	assert papd == 4 && txp == 9
	assert rig.nic.phy_db.cfg.size == 8
}

fn test_a_command_too_big_for_its_slot_goes_through_a_large_buffer_intact() {
	mut rig := new_rig()
	mut set := default_phy_db()
	mut big := []u8{len: 4 + 1000}
	big[0] = 1
	big[2] = u8(1000 & 0xff)
	big[3] = u8(1000 >> 8)
	for i in 0 .. 1000 { big[4 + i] = u8(i * 7 + 3) }
	set[0] = big
	rig.card.phy_db_set = set
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	assert rig.nic.configure_regular()
	mut first := []u8{}
	for i, c in rig.card.commands { if c == cmd_phy_db && first.len == 0 { first = rig.card.bodies[i] } }
	assert first == big // 1004 bytes, byte for byte, plus a 4-byte header: 1008 > 512
	assert rig.nic.large_cur >= 1
	clean(rig) // the model faults a buffer outside the pool or a length that disagrees
}

// Hardware run 4: the INIT image's calibration sections were larger than the
// driver's guessed entry size, five were dropped, an empty calibration was replayed
// and the REGULAR image raised a firmware error. The largest section a 4 KiB
// receive buffer can hold must be kept and sent back byte for byte.
fn test_the_largest_section_a_receive_buffer_can_carry_is_kept_and_replayed_intact() {
	mut rig := new_rig()
	mut set := default_phy_db()
	mut big := []u8{len: 4 + phy_db_entry_bytes}
	big[0] = u8(phy_db_calib_nch)
	big[2] = u8(phy_db_entry_bytes & 0xff)
	big[3] = u8(phy_db_entry_bytes >> 8)
	for i in 0 .. phy_db_entry_bytes { big[4 + i] = u8(i * 13 + 5) }
	set[1] = big
	rig.card.phy_db_set = set
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	assert rig.nic.phy_db.rejected_length == 0 && rig.nic.phy_db.rejected_type == 0
	assert rig.nic.phy_db.nch.size == phy_db_entry_bytes
	assert rig.nic.phy_db.largest_seen == phy_db_entry_bytes
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	before := rig.card.commands.len
	assert rig.nic.configure_regular()
	mut sent := [][]u8{}
	for i in before .. rig.card.commands.len {
		if rig.card.commands[i] == cmd_phy_db { sent << rig.card.bodies[i] }
	}
	assert sent.len == 15
	for i in 0 .. 15 { assert sent[i] == set[i], 'entry ${i}' }
	clean(rig)
}

// The attacker for "an empty section is replayed": INIT gave no non-channel
// calibration at all. The REGULAR image must not be handed a zero-length one.
fn test_a_calibration_the_init_image_never_gave_is_not_replayed_empty() {
	mut rig := new_rig()
	mut set := default_phy_db()
	set.delete(1) // no non-channel calibration
	rig.card.phy_db_set = set
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	before := rig.card.commands.len
	assert rig.nic.configure_regular()
	mut kinds := []u16{}
	for i in before .. rig.card.commands.len {
		if rig.card.commands[i] == cmd_phy_db {
			kinds << u16(rig.card.bodies[i][0]) | u16(rig.card.bodies[i][1]) << 8
			assert rig.card.bodies[i].len > 4, 'a zero-length section was sent'
		}
	}
	assert phy_db_calib_nch !in kinds
	assert kinds.len == 14
	assert rig.nic.phy_db.skipped_empty == 1
	clean(rig)
}

// What the card says about its own crash must reach the log, and a table whose
// address was never learned must say "not read", not print zeros.
fn test_a_firmware_error_during_configuration_carries_the_firmware_error_table() {
	mut rig := regular_rig()
	table := rig.nic.error_table
	assert table != 0
	for i in 0 .. fw_err_words {
		rig.card.sram_writes[table + u32(i) * 4] = u32(0xe0000000) + u32(i)
	}
	rig.card.no_responses = true
	rig.card.regs[csr_int / 4] |= int_bit_sw_err
	assert !rig.nic.configure_regular()
	assert rig.nic.failure == .hardware_error
	assert rig.nic.fw_err_ok
	for i in 0 .. fw_err_words { assert rig.nic.fw_err[i] == u32(0xe0000000) + u32(i), 'word ${i}' }

	// Before alive the table's address is unknown: nothing is read.
	mut early := new_rig()
	early.card.raise_sw_error = true
	fw := cmd_firmware(true)
	assert !early.nic.boot(&fw, .init)
	assert early.nic.failure == .hardware_error
	assert !early.nic.fw_err_ok
}

// ---- configuration failures -------------------------------------------------------

fn test_a_refused_station_is_recorded_and_the_sequence_goes_on() {
	mut rig := regular_rig()
	rig.card.add_sta_status = 0x2 // anything but success
	assert rig.nic.configure_regular()
	assert rig.nic.stage == .configured
	assert rig.nic.cfg.first_failed == 7
	assert rig.nic.cfg.failed_mask == u32(1) << 6
	assert rig.nic.cfg.first_failure == .command_failed
	assert rig.nic.cfg.add_sta_status == 2
	assert rig.nic.cfg.steps_run == 12 // the three PHY contexts and the rest still ran
	assert rig.card.phy_ctx == 3
	// The card, having no station, refuses the scan, and the report says so.
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .command_failed
}

fn test_one_refused_step_reports_every_step_that_depended_on_it() {
	mut rig := regular_rig()
	rig.card.refuse_dqa = true
	assert rig.nic.configure_regular()
	// The DQA switch (5), then the queue (6) and the station (7), which the card
	// refuses without it. The steps before and after are unaffected.
	assert rig.nic.cfg.failed_mask == (u32(1) << 4) | (u32(1) << 5) | (u32(1) << 6)
	assert rig.nic.cfg.first_failed == 5
}

fn test_a_card_that_stops_answering_ends_the_sequence() {
	mut rig := regular_rig()
	rig.card.no_responses = true
	assert !rig.nic.configure_regular()
	assert rig.nic.failure == .command_timeout
	assert rig.nic.stage == .queue_ready // not configured
	assert rig.nic.locks == 0 && !rig.nic.pend_active
}

fn test_configuration_is_refused_before_the_queue_is_ready() {
	mut rig := new_rig()
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .regular)
	assert !rig.nic.configure_regular()
	assert rig.nic.failure == .response_malformed
	assert rig.card.commands.len == 0
}

fn test_a_firmware_without_the_dynamic_queue_layout_is_refused_by_name() {
	mut rig := new_rig()
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.post_alive()
	assert !rig.nic.configure_regular()
	assert rig.nic.failure == .unsupported_firmware
}

// ---- the channel list -------------------------------------------------------------

fn test_the_channel_list_comes_from_the_nvm_and_the_sku_gates_5ghz() {
	mut rig := regular_rig()
	low, high := rig.nic.usable_channels()
	// 1-13 (14 is not valid), 36-48 and 52-64, 100-144, 149-165.
	assert low == 13 && high == 4 + 4 + 12 + 5
	// The same NVM on a SKU with only 2.4 GHz.
	mut rig2 := new_rig()
	rig2.card.nvm_sw = nvm_sw_image(nvm_sku_band_24ghz)
	fw := cmd_firmware(true)
	assert rig2.nic.boot(&fw, .init)
	assert rig2.nic.run_init_commands()
	l2, h2 := rig2.nic.usable_channels()
	assert l2 == 13 && h2 == 0
}

fn test_an_unreadable_channel_list_is_reported_and_start_up_goes_on() {
	mut rig := new_rig()
	rig.card.nvm_sw = []u8{} // the card has nothing to say about the SW section
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	assert !rig.nic.chan_ok && rig.nic.chan_failure == .nvm_invalid
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	assert rig.nic.configure_regular()
	before := rig.card.commands.len
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .no_channel_list
	assert rig.card.commands.len == before // nothing was sent
}

// ---- the scan request -------------------------------------------------------------

fn test_the_scan_request_has_the_layout_the_firmware_expects() {
	mut rig := configured_rig()
	assert rig.nic.run_scan()
	assert rig.card.scan_requests.len == 1
	req := rig.card.scan_requests[0]
	// Literals from the reference headers: 764-byte fixed part, 40 channel entries of 12 bytes
	// (this firmware's N_SCAN_CHANNELS is 40), a 528-byte probe request.
	assert req.len == 764 + 40 * 12 + 528
	assert req.len == 1772
	assert req[4] == 38 // channels
	assert req[5] == 10 && req[6] == 110 && req[7] == 44 && req[8] == 90
	flags := rig.card.scan_flags
	assert flags & scan_flag_passive != 0 // nothing is transmitted
	assert flags & scan_flag_pass_all != 0 && flags & scan_flag_iter_complete != 0
	// No SSID is probed for.
	for i in 56 .. 736 { assert req[i] == 0, 'direct_scan byte ${i}' }
	// The channels in the NVM's order, each with the "partial" flag, one iteration.
	mut want := []int{}
	for i in 0 .. nvm_channel_count {
		if rig.nic.channel_usable(i) { want << int(nvm_channel_number(i)) }
	}
	assert want.len == 38
	assert rig.card.scan_channels == want
	for i in 0 .. 38 {
		at := 764 + i * 12
		assert u32(req[at]) | u32(req[at + 1]) << 8 | u32(req[at + 2]) << 16 | u32(req[at + 3]) << 24 == u32(1) << 28 // partial scan of this channel
		assert req[at + 6] == 1
	}
	// The slots past the last channel are empty.
	for i in 38 * 12 .. 40 * 12 { assert req[764 + i] == 0 }
	// The probe-request template follows all 40 slots (480 bytes), and the station is the aux one.
	tmpl := 764 + 40 * 12
	assert req[tmpl + 16] == 0x40 // probe request
	assert req[32 + 8] == aux_sta_id && req[32 + 12 + 8] == aux_sta_id
	assert rig.nic.scan.requested == 38
	clean(rig)
}

// ---- the scan itself --------------------------------------------------------------

fn test_a_scan_finds_the_networks_on_both_bands_and_only_those_on_listed_channels() {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'home24', 6, 52, true)
	rig.card.air << air_beacon(bss(2), 'home5', 36, 61, true)
	rig.card.air << air_beacon(bss(3), 'dfs', 100, 70, false)
	rig.card.air << air_beacon(bss(4), 'weak', 11, 88, false)
	// Control: channel 14 is not in the list, so a frame there is never heard.
	rig.card.air << air_beacon(bss(5), 'japan', 14, 30, false)
	assert rig.nic.run_scan()
	assert rig.nic.stage == .scanned && rig.nic.failure == .none
	assert rig.nic.scan.count == 4
	assert rig.nic.find_net(5) == -1
	i1 := rig.nic.find_net(1)
	i2 := rig.nic.find_net(2)
	assert i1 >= 0 && i2 >= 0
	assert rig.nic.ssid_at(i1) == 'home24' && rig.nic.scan.networks[i1].channel == 6
	assert rig.nic.scan.networks[i1].rssi == -52 && rig.nic.scan.networks[i1].secure
	assert rig.nic.ssid_at(i2) == 'home5' && rig.nic.scan.networks[i2].channel == 36
	assert rig.nic.scan.networks[rig.nic.find_net(3)].secure == false
	// Strongest first.
	order := [rig.nic.nth_strongest(0), rig.nic.nth_strongest(1), rig.nic.nth_strongest(2), rig.nic.nth_strongest(3)]
	assert order == [i1, i2, rig.nic.find_net(3), rig.nic.find_net(4)]
	assert rig.nic.nth_strongest(4) == -1 && rig.nic.nth_strongest(-1) == -1
	// The scan really waited out its dwell time rather than finishing at once.
	assert rig.nic.scan.elapsed_ms >= 4000
	assert rig.nic.scan.iter_done && rig.nic.scan.offload_done
	assert rig.nic.scan.phy_seen == 5 - 1 && rig.nic.scan.mpdu_seen == 4
	assert rig.nic.scan.scanned == 38
	clean(rig)
}

fn test_a_2ghz_only_sku_hears_nothing_on_5ghz() {
	mut rig := new_rig()
	rig.card.nvm_sw = nvm_sw_image(nvm_sku_band_24ghz)
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	assert rig.nic.configure_regular()
	rig.card.air << air_beacon(bss(1), 'near', 1, 50, false)
	rig.card.air << air_beacon(bss(2), 'far5', 36, 50, false)
	assert rig.nic.run_scan()
	assert rig.card.scan_requests[0][4] == 13
	assert rig.nic.scan.count == 1 && rig.nic.ssid_at(0) == 'near'
}

fn test_the_scan_works_when_frames_do_not_carry_the_origin_bit() {
	mut rig := configured_rig()
	rig.card.rx_plain = true
	rig.card.air << air_beacon(bss(1), 'plain', 1, 50, false)
	assert rig.nic.run_scan()
	assert rig.nic.scan.count == 1 && rig.nic.stray_responses == 0
}

fn test_the_offload_complete_notification_alone_ends_the_scan() {
	mut rig := configured_rig()
	rig.card.only_offload = true
	rig.card.air << air_beacon(bss(1), 'one', 1, 50, false)
	assert rig.nic.run_scan()
	assert rig.nic.scan.offload_done && !rig.nic.scan.iter_done
	assert rig.nic.scan.count == 1
}

fn test_a_scan_that_never_finishes_times_out_aborts_and_keeps_what_it_heard() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	rig.card.air << air_beacon(bss(1), 'heard', 1, 50, false)
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .scan_timeout
	assert rig.nic.scan.aborted && rig.card.scan_aborts == 1
	assert rig.nic.stage == .configured // not .scanned
	assert rig.nic.scan.count == 1 // what arrived before the deadline is kept
	assert rig.nic.locks == 0 && !rig.nic.pend_active
}

fn test_a_scan_request_the_card_refuses_is_a_failure_not_an_empty_result() {
	mut rig := configured_rig()
	rig.card.fail_code = cmd_scan_request
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .command_failed
	assert rig.nic.stage == .configured
	assert rig.nic.scan.count == 0 && !rig.nic.scan.active
}

fn test_the_scan_is_refused_before_configuration() {
	mut rig := regular_rig()
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .response_malformed
	assert counts_of(rig, cmd_scan_request) == 0
}

fn test_frames_between_command_answers_do_not_confuse_the_command_path() {
	mut rig := configured_rig()
	// A beacon's PHY info and frame arrive ahead of the answer to the next command,
	// with no scan running: the command path is not confused, and the stragglers are
	// counted but kept out of the network table.
	rig.card.deliver(notif_rx_phy, 0, 0, rx_origin_firmware, rig.card.phy_payload(AirFrame{ channel: 1, energy: 50 }))
	rig.card.deliver(notif_rx_mpdu, 0, 0, rx_origin_firmware, rig.card.mpdu_payload(air_beacon(bss(1), 'early', 1, 50, false)))
	assert rig.nic.send_bt_config()
	assert rig.nic.stray_responses == 0
	assert rig.nic.scan_idle_frames == 2
	assert rig.nic.scan.phy_seen == 0 && rig.nic.scan.mpdu_seen == 0 && rig.nic.scan.count == 0
}

// ---- running a scan without blocking: start, poll, settle --------------------------

fn test_a_scan_can_be_started_polled_and_finished_in_separate_steps() {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'home24', 6, 52, true)
	assert rig.nic.start_scan()
	assert rig.nic.scan.active && rig.nic.stage == .configured
	mut polls := 0
	for rig.nic.poll_scan() {
		rig.card.time += 1000000 // the caller, not the poll, lets time pass
		polls++
		assert polls < 100000
	}
	assert !rig.nic.scan.active && rig.nic.stage == .scanned
	assert rig.nic.settle_scan() // nothing to settle
	assert rig.nic.scan.count == 1 && rig.nic.ssid_at(0) == 'home24'
	clean(rig)
}

// poll_scan runs from the scheduler's device poll: no command, no sleep.
fn test_polling_a_scan_that_ran_out_of_time_sends_nothing_and_settling_aborts_it() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	assert rig.nic.start_scan()
	sent := rig.card.commands.len
	rig.card.time += u64(scan_deadline_ms + 1000) * 1000000
	slept := rig.card.time
	assert !rig.nic.poll_scan() // time is up: stop polling
	assert rig.nic.scan.expired && rig.nic.scan.active
	assert rig.card.commands.len == sent && rig.card.scan_aborts == 0 // the poll sent nothing
	assert rig.card.time == slept // and did not sleep
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .scan_timeout && !rig.nic.scan.active && rig.nic.scan.aborted
	assert rig.card.scan_aborts == 1
	assert rig.card.pending.len == 0 && rig.nic.scan_idle_frames == 1
	assert rig.nic.locks == 0 && !rig.nic.pend_active
}

fn test_an_abort_preserves_errors_that_break_the_command_path() {
	for failure in [Failure.command_timeout, .hardware_error, .nic_lock_timeout] {
		mut rig := configured_rig()
		rig.card.no_scan_done = true
		assert rig.nic.start_scan()
		rig.card.time += u64(scan_deadline_ms + 1) * 1000000
		assert !rig.nic.poll_scan()
		rig.card.no_responses = failure != .nic_lock_timeout
		if failure == .hardware_error { rig.card.regs[csr_int / 4] |= int_bit_sw_err }
		rig.card.never_clock = failure == .nic_lock_timeout
		assert !rig.nic.settle_scan()
		assert rig.nic.failure == failure, 'expected ${failure}, got ${rig.nic.failure}'
		assert !rig.nic.scan.active
		assert rig.nic.wlan_state(WlanView{radio: true}) == wlan_state_fault
		assert !rig.nic.start_scan()
		assert rig.nic.failure == failure && counts_of(rig, cmd_scan_request) == 1
	}
}

fn test_a_scan_cannot_restart_if_the_abort_was_never_confirmed() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	rig.card.no_abort_done = true
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .scan_abort_timeout && rig.nic.failure.path_broken() && !rig.nic.scan.active
	assert !rig.nic.start_scan()
	assert counts_of(rig, cmd_scan_request) == 1
}

fn test_a_card_error_during_a_scan_is_found_by_the_poll_and_failed_by_settling() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	assert rig.nic.start_scan()
	rig.card.regs[csr_int / 4] |= int_bit_sw_err
	assert !rig.nic.poll_scan()
	assert rig.nic.scan.hw_error && rig.nic.scan.active && rig.nic.failure == .none
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .hardware_error && !rig.nic.scan.active
	// A card that raised an error stays refused until it is restarted.
	assert !rig.nic.start_scan()
	assert rig.nic.failure == .hardware_error
}

fn test_a_hardware_error_in_the_completion_poll_fails_the_scan() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	assert rig.nic.start_scan()
	rig.card.deliver(notif_scan_iter_complete, 0, 0, rx_origin_firmware, [u8(1), 0, 0, 1])
	rig.card.regs[csr_int / 4] |= int_bit_hw_err
	assert !rig.nic.poll_scan()
	assert rig.nic.scan.iter_done && rig.nic.scan.hw_error
	assert rig.nic.scan.settle_until == 0
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .hardware_error && rig.nic.stage == .configured
	assert rig.nic.wlan_state(WlanView{radio: true}) == wlan_state_fault
}

fn test_a_firmware_error_at_the_end_of_settling_fails_the_scan() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	assert rig.nic.start_scan()
	rig.card.deliver(notif_scan_offload_complete, 0, 0, rx_origin_firmware, [u8(0), 0, 0, 0])
	assert rig.nic.poll_scan()
	assert rig.nic.scan.settle_until > rig.card.time
	rig.card.time = rig.nic.scan.settle_until
	rig.card.regs[csr_int / 4] |= int_bit_sw_err
	assert !rig.nic.poll_scan()
	assert rig.nic.scan.hw_error && rig.nic.scan.active
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .hardware_error && rig.nic.stage == .configured
	assert !rig.nic.start_scan()
	assert rig.nic.failure == .hardware_error && counts_of(rig, cmd_scan_request) == 1
}

// No scheduler poll runs between the previous scan's stragglers and the new request.
fn test_stragglers_between_scans_reach_neither_the_table_nor_the_next_scans_completion() {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'first', 1, 50, false)
	assert rig.nic.run_scan()
	assert rig.nic.scan.count == 1
	rig.card.deliver(notif_rx_phy, 0, 0, rx_origin_firmware, rig.card.phy_payload(AirFrame{ channel: 6, energy: 60 }))
	rig.card.deliver(notif_rx_mpdu, 0, 0, rx_origin_firmware, rig.card.mpdu_payload(air_beacon(bss(9), 'ghost', 6, 40, false)))
	rig.card.deliver(notif_scan_iter_complete, 0, 0, rx_origin_firmware, [u8(1), 1, 0, 13])
	rig.card.deliver(notif_scan_offload_complete, 0, 0, rx_origin_firmware, [u8(0), 0, 0, 0])
	rig.card.no_scan_done = true
	assert rig.nic.start_scan()
	assert rig.nic.scan_idle_frames == 4
	assert rig.nic.scan.count == 0
	assert !rig.nic.scan.iter_done && !rig.nic.scan.offload_done
}

fn test_a_second_scan_replaces_the_first_and_a_failed_one_does_not_block_the_next() {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'first', 1, 50, false)
	assert rig.nic.run_scan()
	assert rig.nic.stage == .scanned && rig.nic.ssid_at(0) == 'first'
	// The air changes; the second scan reports the new picture only.
	rig.card.air = [air_beacon(bss(2), 'second', 11, 45, false)]
	assert rig.nic.run_scan()
	assert rig.nic.scan.count == 1 && rig.nic.ssid_at(0) == 'second'
	// A scan that times out is a failure for that scan alone.
	rig.card.no_scan_done = true
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .scan_timeout
	rig.card.no_scan_done = false
	assert rig.nic.run_scan()
	assert rig.nic.failure == .none && rig.nic.stage == .scanned && rig.nic.ssid_at(0) == 'second'
	clean(rig)
}

fn test_a_scan_cannot_be_started_over_a_running_one() {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	assert rig.nic.start_scan()
	n := counts_of(rig, cmd_scan_request)
	assert !rig.nic.start_scan()
	assert counts_of(rig, cmd_scan_request) == n // no second request went out
}

// ---- attackers on the receive path ------------------------------------------------

fn header36(bssid []u8, subtype u8) []u8 {
	mut f := beacon_frame(bssid, [], 0, false, subtype)
	return f[..36].clone()
}

fn scan_with(frames []AirFrame) &Rig {
	mut rig := configured_rig()
	for f in frames { rig.card.air << f }
	assert rig.nic.run_scan(), '${rig.nic.failure}'
	return rig
}

fn aframe(channel u16, frame []u8) AirFrame {
	return AirFrame{ channel: channel, energy: 50, frame: frame, status: 3, claim: -1 }
}

fn test_an_element_that_runs_past_the_frame_is_dropped_not_read() {
	mut f := header36(bss(1), 8)
	// An SSID element claiming 20 bytes with 2 present: the claim is less than the
	// whole frame's length (40), so only a check against what is LEFT catches it.
	f << [u8(0), 20, 0x61, 0x62]
	mut g := header36(bss(2), 8)
	g << [u8(0), 4, 0x61, 0x62, 0x63, 0x64]
	g << [u8(48), 200, 1, 2, 3] // an RSN element that claims more than is there
	rig := scan_with([aframe(1, f), aframe(1, g)])
	assert rig.nic.scan.count == 0
	assert rig.nic.scan.dropped_bad == 2
}

fn test_an_ssid_longer_than_32_bytes_is_dropped() {
	mut f := header36(bss(1), 8)
	f << [u8(0), 33]
	for _ in 0 .. 33 { f << u8(0x41) }
	f << [u8(3), 1, 1]
	mut ok := header36(bss(2), 8)
	ok << [u8(0), 32]
	for _ in 0 .. 32 { ok << u8(0x42) }
	ok << [u8(3), 1, 1]
	rig := scan_with([aframe(1, f), aframe(1, ok)])
	assert rig.nic.scan.dropped_bad == 1
	assert rig.nic.scan.count == 1 && rig.nic.scan.networks[0].ssid_len == 32
}

fn test_a_hidden_network_is_reported_empty_and_a_later_hidden_beacon_does_not_erase_a_name() {
	mut hidden_zero := header36(bss(1), 8)
	hidden_zero << [u8(0), 6, 0, 0, 0, 0, 0, 0] // length 6, all zero
	hidden_zero << [u8(3), 1, 6]
	hidden_empty := beacon_frame(bss(2), [], 6, false, 8)
	named_resp := beacon_frame(bss(3), 'revealed'.bytes(), 6, false, 5)
	hidden_beacon := beacon_frame(bss(3), [], 6, false, 8)
	rig := scan_with([aframe(6, hidden_zero), aframe(6, hidden_empty), aframe(6, named_resp), aframe(6, hidden_beacon)])
	assert rig.nic.scan.count == 3
	assert rig.nic.scan.networks[rig.nic.find_net(1)].ssid_len == 0
	assert rig.nic.scan.networks[rig.nic.find_net(2)].ssid_len == 0
	i3 := rig.nic.find_net(3)
	assert rig.nic.ssid_at(i3) == 'revealed' && rig.nic.scan.networks[i3].heard == 2
}

fn test_truncated_and_lying_frames_are_dropped_by_reason() {
	good := beacon_frame(bss(1), 'x'.bytes(), 1, false, 8)
	mut trunc := aframe(1, beacon_frame(bss(2), 'trunc'.bytes(), 1, false, 8))
	trunc.trunc = 6 // the status word and some of the frame are gone
	mut claim := aframe(1, beacon_frame(bss(3), 'lies'.bytes(), 1, false, 8))
	claim.claim = 4000 // a length longer than the notification
	mut tiny := aframe(1, good[..20].clone()) // not even a management header
	tiny.claim = -1
	mut zero := aframe(1, good)
	zero.claim = 0
	rig := scan_with([trunc, claim, tiny, zero])
	assert rig.nic.scan.count == 0
	assert rig.nic.scan.dropped_short == 4
	assert rig.nic.scan.accepted == 0
}

fn test_frames_the_card_flags_as_bad_are_dropped() {
	mut bad_crc := aframe(1, beacon_frame(bss(1), 'crc'.bytes(), 1, false, 8))
	bad_crc.status = 2 // overrun ok, CRC not
	mut overrun := aframe(1, beacon_frame(bss(2), 'over'.bytes(), 1, false, 8))
	overrun.status = 1 // CRC ok, overrun not
	good := aframe(1, beacon_frame(bss(3), 'ok'.bytes(), 1, false, 8))
	rig := scan_with([bad_crc, overrun, good])
	assert rig.nic.scan.dropped_status == 2
	assert rig.nic.scan.count == 1 && rig.nic.find_net(3) >= 0
}

fn test_impossible_addresses_and_frame_types_are_dropped() {
	multicast := beacon_frame([u8(0x03), 1, 2, 3, 4, 5], 'mc'.bytes(), 1, false, 8)
	zero := beacon_frame([u8(0), 0, 0, 0, 0, 0], 'zero'.bytes(), 1, false, 8)
	mut data := beacon_frame(bss(1), 'data'.bytes(), 1, false, 8)
	data[0] = 0x08 // a data frame
	mut ctl := beacon_frame(bss(2), 'ctl'.bytes(), 1, false, 8)
	ctl[0] = 0x84 // protocol version 0, subtype 8, type control: still not a beacon
	mut ver := beacon_frame(bss(3), 'ver'.bytes(), 1, false, 8)
	ver[0] = 0x81 // protocol version 1
	rig := scan_with([aframe(1, multicast), aframe(1, zero), aframe(1, data), aframe(1, ctl), aframe(1, ver)])
	assert rig.nic.scan.count == 0
	assert rig.nic.scan.dropped_bad == 2
	assert rig.nic.scan.dropped_type == 3
}

fn test_an_mpdu_without_its_phy_info_is_not_given_the_previous_frames_channel() {
	// The second frame has no PHY info of its own. If the first one's were reused
	// it would be reported on channel 11 at the first one's strength.
	mut second := aframe(1, beacon_frame(bss(2), 'orphan'.bytes(), 0, false, 8))
	second.no_phy = true
	first := air_beacon(bss(1), 'first', 11, 40, false)
	rig := scan_with([first, second])
	assert rig.nic.scan.mpdu_no_phy == 1
	assert rig.nic.scan.count == 1 && rig.nic.find_net(2) == -1
}

fn test_the_channel_comes_from_the_beacon_not_from_where_it_was_heard() {
	// Heard on channel 5, but the access point says it is on 6.
	mut f := air_beacon(bss(1), 'neighbour', 6, 45, false)
	f.channel = 5
	// Without a DS element the channel it was heard on is the best there is.
	nods := aframe(1, beacon_frame(bss(2), 'nods'.bytes(), 0, false, 8))
	// A DS element naming a channel that does not exist.
	mut absurd := aframe(1, beacon_frame(bss(3), 'absurd'.bytes(), 0, false, 8))
	absurd.frame << [u8(3), 1, 250]
	rig := scan_with([f, nods, absurd])
	assert rig.nic.scan.networks[rig.nic.find_net(1)].channel == 6
	assert rig.nic.scan.networks[rig.nic.find_net(2)].channel == 1
	assert rig.nic.find_net(3) == -1 && rig.nic.scan.dropped_bad == 1
}

fn test_a_repeated_address_updates_one_entry_and_the_stronger_signal_wins() {
	weak := air_beacon(bss(1), 'ap', 6, 80, false)
	strong := air_beacon(bss(1), 'ap', 6, 40, false)
	weak_again := air_beacon(bss(1), 'ap', 6, 90, false)
	rig := scan_with([weak, strong, weak_again])
	assert rig.nic.scan.count == 1
	assert rig.nic.scan.networks[0].rssi == -40 && rig.nic.scan.networks[0].heard == 3
}

fn test_a_full_table_is_counted_and_nothing_is_overwritten() {
	mut frames := []AirFrame{}
	for i in 0 .. 40 {
		frames << air_beacon([u8(0x02), 0, 0, 0, 1, u8(i + 1)], 'n${i}', 1, 50, false)
	}
	rig := scan_with(frames)
	assert rig.nic.scan.count == scan_networks_max
	assert rig.nic.scan.table_full == 8
	assert rig.nic.ssid_at(0) == 'n0' && rig.nic.ssid_at(31) == 'n31'
}

fn test_a_flood_far_larger_than_the_receive_ring_loses_nothing() {
	mut frames := []AirFrame{}
	for i in 0 .. 900 {
		frames << air_beacon([u8(0x02), 0, 0, 1, u8(i / 250), u8(i % 250 + 1)], 'f', 1, 60, false)
	}
	rig := scan_with(frames)
	// 900 frames are 1800 notifications through a 256-buffer ring.
	assert rig.nic.scan.phy_seen == 900 && rig.nic.scan.mpdu_seen == 900
	assert rig.card.rx_dropped == 0
	assert rig.nic.scan.accepted + rig.nic.scan.table_full == 900
	clean(rig)
}

fn test_ranking_is_total_stable_and_never_repeats() {
	mut frames := []AirFrame{}
	// Equal strengths on purpose: ties keep table order.
	for i, dbm in [u8(60), 50, 50, 70, 50, 40] {
		frames << air_beacon(bss(u8(i + 1)), 'r${i}', 1, dbm, false)
	}
	rig := scan_with(frames)
	mut seen := []int{}
	mut last := i16(0)
	for r in 0 .. 6 {
		k := rig.nic.nth_strongest(r)
		assert k >= 0 && k !in seen, 'rank ${r}'
		if r > 0 { assert rig.nic.scan.networks[k].rssi <= last, 'rank ${r}' }
		last = rig.nic.scan.networks[k].rssi
		seen << k
	}
	// -40 first; the three -50s in table order; then -60, then -70.
	assert seen == [5, 1, 2, 4, 0, 3]
}

// ---- the request follows the firmware's slot count ------------------------------------

fn test_the_request_is_sized_by_the_firmwares_channel_count_and_the_template_follows_it() {
	// A firmware that names 20 slots gets 20 channel entries, with the probe
	// request right after them; sending 40 would put the template where it does
	// not look. The model checks the length and the template's position from
	// literals, so a driver that always reserved 40 would be refused.
	mut rig := configured_rig()
	rig.nic.scan_capa = 20
	rig.card.scan_slots = 20
	assert rig.nic.run_scan(), '${rig.nic.failure}'
	req := rig.card.scan_requests[0]
	assert req.len == 764 + 20 * 12 + 528
	assert req[4] == 20 // capped at what the firmware can scan
	assert rig.card.scan_channels.len == 20
	assert req[764 + 20 * 12 + 16] == 0x40
	clean(rig)
}

fn test_a_firmware_channel_count_the_driver_cannot_lay_out_is_refused_by_name() {
	for bad in [u32(0), 53, 1000] {
		mut rig := configured_rig()
		rig.nic.scan_capa = bad
		before := rig.card.commands.len
		assert !rig.nic.run_scan()
		assert rig.nic.failure == .unsupported_firmware, 'capa ${bad}'
		assert rig.card.commands.len == before // nothing was sent
	}
}

fn test_the_deadline_is_read_from_the_clock_not_counted_in_sleeps() {
	// On the machine a "1 ms" sleep can take a whole scheduler tick. Counting
	// 15000 of them would then hold start-up for far longer than 15 s.
	mut rig := configured_rig()
	rig.card.delay_stretch = 20 // every millisecond sleep really takes 20 ms
	rig.card.no_scan_done = true
	assert !rig.nic.run_scan()
	assert rig.nic.failure == .scan_timeout
	assert rig.nic.scan.elapsed_ms >= 15000 && rig.nic.scan.elapsed_ms < 15500, '${rig.nic.scan.elapsed_ms} ms'
}

// ---- the per-channel counts ---------------------------------------------------------

// What the histogram is for: telling "the other channels heard nothing" from "they
// heard things and the table files them under channel 1".

fn test_the_scan_counts_frames_by_the_channel_they_were_heard_on_and_the_channel_they_name() {
	mut orphan := aframe(9, beacon_frame(bss(9), 'orphan'.bytes(), 9, false, 8))
	orphan.no_phy = true // no PHY info: it has no receive channel, so it is heard nowhere
	rig := scan_with([
		air_beacon(bss(1), 'a', 1, 40, false),
		air_beacon(bss(2), 'b', 1, 45, false),
		air_beacon(bss(3), 'c', 6, 50, false),
		air_beacon(bss(4), 'd', 11, 55, false),
		orphan,
	])
	s := rig.nic.scan
	for ch, want in [0, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0] {
		assert s.chan_heard[ch] == u32(want), 'heard on ${ch}: ${s.chan_heard[ch]}'
		assert s.chan_beacons[ch] == u32(want), 'beacons naming ${ch}: ${s.chan_beacons[ch]}'
	}
	assert s.ds_differs == 0
	mut total := u32(0)
	for ch in 0 .. 15 { total += s.chan_heard[ch] }
	assert total == s.mpdu_seen - s.mpdu_no_phy, 'every frame with PHY info is heard somewhere'
}

fn test_a_beacon_heard_on_one_channel_and_naming_another_is_counted_under_each() {
	mut f := air_beacon(bss(1), 'neighbour', 6, 45, false)
	f.channel = 5 // heard on 5, says it is on 6
	rig := scan_with([f])
	s := rig.nic.scan
	assert s.chan_heard[5] == 1 && s.chan_heard[6] == 0
	assert s.chan_beacons[6] == 1 && s.chan_beacons[5] == 0
	assert s.ds_differs == 1
}

fn test_a_frame_dropped_before_the_table_is_still_counted_as_heard() {
	mut bad_crc := aframe(3, beacon_frame(bss(1), 'crc'.bytes(), 3, false, 8))
	bad_crc.status = 2
	mut short := aframe(3, beacon_frame(bss(2), 'short'.bytes(), 3, false, 8))
	short.claim = 5
	rig := scan_with([bad_crc, short])
	s := rig.nic.scan
	assert s.chan_heard[3] == 2 && s.dropped_status == 1 && s.dropped_short == 1
	for ch in 0 .. 15 { assert s.chan_beacons[ch] == 0 }
	assert s.count == 0
}

fn test_the_histogram_starts_again_with_each_scan() {
	mut rig := configured_rig()
	rig.card.air << air_beacon(bss(1), 'a', 1, 40, false)
	assert rig.nic.run_scan()
	assert rig.nic.scan.chan_heard[1] == 1
	rig.card.air = [air_beacon(bss(2), 'b', 11, 40, false)]
	assert rig.nic.run_scan()
	assert rig.nic.scan.chan_heard[1] == 0 && rig.nic.scan.chan_heard[11] == 1
	assert rig.nic.scan.chan_beacons[1] == 0 && rig.nic.scan.chan_beacons[11] == 1
}

fn test_channel_numbers_outside_2ghz_go_to_the_catch_all_slot() {
	assert chan_slot(0) == 0 && chan_slot(1) == 1 && chan_slot(14) == 14
	assert chan_slot(15) == 0 && chan_slot(36) == 0 && chan_slot(65535) == 0
}

// ---- supported rates (M4: the association request has to list them) --------------

fn test_the_supported_and_extended_rates_are_kept_in_the_order_sent() {
	mut f := header36(bss(1), 8)
	f << [u8(0), 2, 0x61, 0x62]
	f << [u8(1), 8, 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24]
	f << [u8(3), 1, 6]
	f << [u8(50), 4, 0x30, 0x48, 0x60, 0x6c]
	rig := scan_with([aframe(6, f)])
	n := rig.nic.scan.networks[rig.nic.find_net(1)]
	assert n.rate_count == 12
	want := [u8(0x82), 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24, 0x30, 0x48, 0x60, 0x6c]
	for i, w in want { assert n.rates[i] == w, 'rate ${i}: ${n.rates[i]:02x} is not ${w:02x}' }
}

fn test_rates_beyond_sixteen_are_dropped_not_written_past_the_array() {
	mut f := header36(bss(1), 8)
	f << [u8(1), 8, 1, 2, 3, 4, 5, 6, 7, 8]
	f << [u8(50), 12, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
	f << [u8(3), 1, 6]
	mut g := header36(bss(2), 8)
	g << [u8(50), 40] // an absurd extended-rates element: 40 bytes
	for i in 0 .. 40 { g << u8(0x40 + i) }
	g << [u8(3), 1, 6]
	rig := scan_with([aframe(6, f), aframe(6, g)])
	a := rig.nic.scan.networks[rig.nic.find_net(1)]
	assert a.rate_count == 16
	assert a.rates[15] == 16
	b := rig.nic.scan.networks[rig.nic.find_net(2)]
	assert b.rate_count == 16 && b.rates[0] == 0x40 && b.rates[15] == 0x4f
	// The neighbour entry is intact: nothing was written past the array.
	assert a.rates[0] == 1 && rig.nic.scan.count == 2
}

fn test_a_beacon_without_rates_reports_none_and_a_later_one_does_not_erase_them() {
	bare := header36(bss(1), 8) // no elements at all but the DS one
	mut with_ds := bare.clone()
	with_ds << [u8(3), 1, 6]
	first := aframe(6, beacon_frame(bss(1), 'ap'.bytes(), 6, false, 5)) // carries four rates
	second := aframe(6, with_ds) // the same address, no rates element
	only_bare := aframe(6, blank_with_ds(bss(2)))
	rig := scan_with([first, second, only_bare])
	a := rig.nic.scan.networks[rig.nic.find_net(1)]
	assert a.rate_count == 4 && a.rates[0] == 0x82 && a.heard == 2
	assert rig.nic.scan.networks[rig.nic.find_net(2)].rate_count == 0
}

fn blank_with_ds(bssid []u8) []u8 {
	mut f := header36(bssid, 8)
	f << [u8(3), 1, 6]
	return f
}
