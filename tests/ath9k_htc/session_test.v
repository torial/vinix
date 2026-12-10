// SPDX-License-Identifier: ISC
module ath9k_htc

// The whole host side (firmware plan, HTC setup, WMI) against the model of the chip. The model
// reads and writes its bytes with its own helpers, so these tests also check that the driver's
// framing and the model's agree. They cannot check that either agrees with the real chip.

fn test_bring_up() {
	mut s := Session{ t: new_fake() }
	assert s.bring_up(pattern(51008, 1))
	assert s.htc.stage == .started
	assert s.t.started
	assert s.t.credits == 33 // what the host offered
	// nine services, each on its own endpoint
	assert s.t.svc_ep.len == 9
	for svc in [svc_wmi_control, svc_wmi_beacon, svc_wmi_cab, svc_wmi_uapsd, svc_wmi_mgmt,
		svc_wmi_data_be, svc_wmi_data_bk, svc_wmi_data_vi, svc_wmi_data_vo] {
		assert s.htc.endpoint_of(svc) == s.t.svc_ep[int(svc)]
	}
	assert s.htc.bad_responses == 0
}

fn test_the_target_says_nothing_before_the_firmware_runs() {
	mut s := Session{ t: new_fake() }
	// no download: no READY, and the target refuses HTC traffic
	assert s.pump().len == 0
	assert s.htc.stage == .idle
	frame := hex('00 00 00 0a 00 00 00 00  00 02 01 00 00 00 03 04 00 00')
	assert !s.t.interrupt_out(frame)
}

fn test_start_is_only_accepted_after_credits() {
	mut s := Session{ t: new_fake() }
	assert s.load_firmware(pattern(51008, 2))
	s.pump()
	assert !s.t.interrupt_out(hex('00 00 00 02 00 00 00 00  00 04')) // SETUP_COMPLETE too early
	assert !s.t.started
}

fn test_wmi_echo_and_version() {
	mut s := Session{ t: new_fake() }
	assert s.bring_up(pattern(51008, 3))
	e := s.wmi_call(wmi_echo, hex('01 02 03 04 05')) or { []u8{} }
	assert e == hex('01 02 03 04 05')
	v := s.wmi_call(wmi_get_fw_version, []u8{}) or { []u8{} }
	assert v == hex('00 01 00 04') // major 1, minor 4
}

fn test_registers_through_wmi() {
	mut s := Session{ t: new_fake() }
	assert s.bring_up(pattern(51008, 4))
	mut a := []u8{len: 16}
	n := wmi_args_reg_write(a.data, 0x0000a000, 0x00ff00f0)
	assert s.wmi_call(wmi_reg_write, a[..n]) != none
	assert s.t.regs[u32(0xa000)] == 0x00ff00f0
	n2 := wmi_args_reg_read(a.data, 0x0000a000)
	r := s.wmi_call(wmi_reg_read, a[..n2]) or { []u8{} }
	assert r == hex('00 ff 00 f0')
	// read-modify-write: set 0x0000000f, clear 0x000000f0
	n3 := wmi_args_reg_rmw(a.data, 0x0000a000, 0x0000000f, 0x000000f0)
	assert s.wmi_call(wmi_reg_rmw, a[..n3]) != none
	assert s.t.regs[u32(0xa000)] == 0x00ff000f
	// several addresses in one read come back in order
	s.t.regs[u32(0x10)] = 0x11111111
	s.t.regs[u32(0x14)] = 0x22222222
	r2 := s.wmi_call(wmi_reg_read, hex('00 00 00 10 00 00 00 14')) or { []u8{} }
	assert r2 == hex('11 11 11 11 22 22 22 22')
}

fn test_an_answer_for_the_wrong_sequence_is_not_accepted() {
	mut s := Session{ t: new_fake() }
	assert s.bring_up(pattern(51008, 5))
	s.t.seq_skew = 1 // every answer carries sequence + 1
	assert s.wmi_call(wmi_echo, hex('aa')) == none
	assert s.wmi.stale == 1
	assert s.wmi.pending != 0 // still waiting; the glue's timeout calls abandon()
	s.wmi.abandon()
	s.t.seq_skew = 0
	assert s.wmi_call(wmi_echo, hex('bb')) != none // and the next command works
}

fn test_no_answer_leaves_the_command_pending_until_abandoned() {
	mut s := Session{ t: new_fake() }
	assert s.bring_up(pattern(51008, 6))
	s.t.drop_answers = true
	assert s.wmi_call(wmi_echo, hex('aa')) == none
	assert s.wmi.pending != 0
	assert s.wmi.begin(wmi_echo) == 0 // refuses to start another on top
	s.wmi.abandon()
	s.t.drop_answers = false
	assert s.wmi_call(wmi_echo, hex('cc')) != none
}

fn test_a_refused_service_stops_the_bring_up() {
	mut s := Session{ t: new_fake() }
	s.t.refuse_service = int(svc_wmi_cab)
	assert !s.bring_up(pattern(51008, 7))
	assert s.htc.stage == .ready // never reached configured
	assert s.htc.last_status == 1
}

fn test_a_registered_command_the_target_does_not_know() {
	mut s := Session{ t: new_fake() }
	assert s.bring_up(pattern(51008, 8))
	// the model implements only the commands U0 needs; it refuses the rest instead of inventing answers
	assert s.wmi_call(wmi_ath_init, []u8{}) == none
}
