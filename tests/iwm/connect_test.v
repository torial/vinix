// SPDX-License-Identifier: ISC
// M4, part three: authentication and association against a modelled access point. The model
// checks the frames' addresses and bodies from the standard's layout and answers; expected
// bytes below are typed by hand from that layout, not read back from the driver's builders. A
// pass shows the driver's two frames and its reading of the two answers agree with the standard;
// what a real access point does with them is for the first hardware run to say.
module iwm

fn try_assoc(rig &Rig, net &Network) AssocResult {
	mut r := unsafe { rig }
	return r.nic.associate(net)
}

fn test_the_exchange_succeeds_and_the_frames_are_what_the_standard_says() {
	mut rig, net := ap_rig()
	assert try_assoc(rig, &net) == .associated, '${rig.nic.assoc} ${rig.card.ap_ignored_why}'
	a := rig.nic.assoc
	assert a.auth_sent == 1 && a.auth_acked == 1 && a.auth_seen && a.auth_status == 0
	assert a.auth_alg == 0 && a.auth_seq == 2
	assert a.assoc_sent == 1 && a.assoc_acked == 1 && a.assoc_seen && a.assoc_status == 0
	assert a.aid_raw == 0xc005 && a.aid == 5 // the top two bits of the field are not part of the id
	assert a.result == .associated && a.waiting == 0
	assert rig.card.ap_ignored == 0
	// Authentication: header (control 0x00b0, no duration, three addresses, no sequence), then
	// algorithm 0, sequence 1, status 0.
	mut want := [u8(0xb0), 0, 0, 0]
	want << bss(7)
	want << model_mac[..]
	want << bss(7)
	want << [u8(0), 0, 0, 0, 1, 0, 0, 0]
	assert rig.card.tx_frames[0] == want
	// Association: capabilities (ESS), listen interval 10, the SSID element, then the rates in two elements.
	mut req := [u8(0), 0, 0, 0]
	req << bss(7)
	req << model_mac[..]
	req << bss(7)
	req << [u8(0), 0, 0x01, 0x00, 0x0a, 0x00]
	req << [u8(0), 5, `g`, `u`, `e`, `s`, `t`]
	req << [u8(1), 8, 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24]
	req << [u8(50), 4, 0x30, 0x48, 0x60, 0x6c]
	assert req.len == 51
	assert rig.card.tx_frames[1] == req
	// The association request waited a little longer for its answer; the authentication did not.
	assert w16(rig.card.tx_cmds[0], 52) == 2 && w16(rig.card.tx_cmds[1], 52) == 3
	clean(rig)
}

fn test_the_capabilities_sent_keep_only_what_the_station_does() {
	mut rig, mut net := ap_rig()
	net.capabilities = 0x0431 // ESS, privacy, short preamble, short slot
	assert try_assoc(rig, &net) == .associated, '${rig.card.ap_ignored_why}'
	assert w16(rig.card.tx_frames[1], 24) == 0x0011 // ESS and privacy; the short preamble and slot bits are not claimed
	clean(rig)
}

fn test_a_refused_authentication_is_reported_alone() {
	mut rig, net := ap_rig()
	rig.card.ap_auth_status = 13 // the algorithm is not supported
	assert try_assoc(rig, &net) == .auth_rejected
	a := rig.nic.assoc
	assert a.auth_seen && a.auth_status == 13
	assert a.assoc_sent == 0 && !a.assoc_seen // the association was never tried
	assert rig.nic.failure == .none // a refusal is a report, not a fault
	clean(rig)
}

fn test_a_refused_association_keeps_the_authentication_status_apart() {
	mut rig, net := ap_rig()
	rig.card.ap_assoc_status = 17 // the access point cannot handle another station
	assert try_assoc(rig, &net) == .assoc_rejected
	a := rig.nic.assoc
	assert a.auth_seen && a.auth_status == 0 // authentication was accepted
	assert a.assoc_seen && a.assoc_status == 17 // and the association was not
	assert a.aid == 0
	assert rig.nic.failure == .none
	clean(rig)
}

fn test_an_authentication_nobody_answers_is_retried_then_reported() {
	mut rig, net := ap_rig()
	rig.card.ap_auth_silent = true
	t0 := rig.card.time
	assert try_assoc(rig, &net) == .auth_unanswered
	a := rig.nic.assoc
	assert a.auth_sent == 3 && a.auth_acked == 3 && !a.auth_seen
	assert rig.card.ap_auth_count == 3
	assert rig.card.time - t0 >= u64(3 * 300) * 1000000 // each request waited its full time
	assert rig.nic.failure == .none
	clean(rig)
}

fn test_an_association_nobody_answers_is_reported_after_a_good_authentication() {
	mut rig, net := ap_rig()
	rig.card.ap_assoc_silent = true
	assert try_assoc(rig, &net) == .assoc_unanswered
	a := rig.nic.assoc
	assert a.auth_status == 0 && a.auth_seen
	assert a.assoc_sent == 3 && a.assoc_acked == 3 && !a.assoc_seen
	clean(rig)
}

fn test_frames_the_access_point_never_acknowledged_are_told_from_unanswered_ones() {
	mut rig, net := ap_rig()
	rig.card.tx_status = 4 // sent, but never acknowledged (any status but success)
	assert try_assoc(rig, &net) == .auth_not_acked
	a := rig.nic.assoc
	assert a.auth_sent == 3 && a.auth_acked == 0 && a.auth_tx == .failed
	assert rig.card.ap_auth_count == 0 // the access point heard nothing
	clean(rig)
}

fn test_a_deauthentication_while_waiting_ends_the_exchange() {
	mut rig, net := ap_rig()
	rig.card.ap_deauth_after_auth = true
	rig.card.ap_auth_silent = false
	assert try_assoc(rig, &net) == .deauthenticated
	a := rig.nic.assoc
	assert a.drop_seen && a.drop_kind == 0xc0 && a.drop_reason == 3
	clean(rig)
}

fn test_an_answer_addressed_to_another_station_is_not_taken() {
	mut rig, net := ap_rig()
	rig.card.ap_to_other = true
	assert try_assoc(rig, &net) == .auth_unanswered
	a := rig.nic.assoc
	assert !a.auth_seen && a.rx_not_ours >= 3 && a.rx_seen >= 3
	clean(rig)
}

fn test_an_answer_the_card_flags_as_damaged_is_not_taken() {
	mut rig, net := ap_rig()
	rig.card.ap_bad_crc = true
	assert try_assoc(rig, &net) == .auth_unanswered
	a := rig.nic.assoc
	assert !a.auth_seen && a.rx_status >= 3
	clean(rig)
}

fn test_an_authentication_answer_of_another_algorithm_or_sequence_is_not_an_answer() {
	mut rig, net := ap_rig()
	rig.card.ap_auth_alg = 3 // not open system
	assert try_assoc(rig, &net) == .auth_unanswered
	assert rig.nic.assoc.rx_bad >= 3 && !rig.nic.assoc.auth_seen
	assert rig.nic.assoc.auth_alg == 3 && rig.nic.assoc.auth_seq == 2 // kept raw, so it shows in the log
	mut rig2, net2 := ap_rig()
	rig2.card.ap_auth_seq = 4
	assert try_assoc(rig2, &net2) == .auth_unanswered
	assert rig2.nic.assoc.rx_bad >= 3 && rig2.nic.assoc.auth_seq == 4
}

fn test_an_impossible_association_id_is_not_an_association() {
	mut rig, net := ap_rig()
	rig.card.ap_aid = 0xc000 // id 0
	assert try_assoc(rig, &net) == .assoc_bad_aid
	assert rig.nic.assoc.aid == 0 && rig.nic.assoc.assoc_status == 0
	mut rig2, net2 := ap_rig()
	rig2.card.ap_aid = 0xc000 | 2008 // one past the largest an access point hands out
	assert try_assoc(rig2, &net2) == .assoc_bad_aid
	mut rig3, net3 := ap_rig()
	rig3.card.ap_aid = 0xc000 | 2007
	assert try_assoc(rig3, &net3) == .associated
	assert rig3.nic.assoc.aid == 2007
}

fn test_the_exchange_runs_once_per_join_and_only_for_the_joined_access_point() {
	mut rig := configured_rig()
	net := ap_net(6, 7, typical_rates, 100)
	// No join yet.
	assert try_assoc(rig, &net) == .refused_state
	assert rig.card.tx_frames.len == 0 && !rig.nic.assoc.attempted
	assert rig.nic.join_contexts(&net)
	start_ap(mut rig, &net)
	// Another access point than the one the contexts were made for.
	other := ap_net(6, 9, typical_rates, 100)
	assert try_assoc(rig, &other) == .refused_state
	assert rig.card.tx_frames.len == 0
	// The right one, then a second attempt.
	assert try_assoc(rig, &net) == .associated
	sent := rig.card.tx_frames.len
	assert try_assoc(rig, &net) == .refused_state
	assert rig.card.tx_frames.len == sent
	clean(rig)
}

fn test_a_network_that_cannot_be_described_gets_no_association_request() {
	mut rig, mut net := ap_rig()
	net.rate_count = 0
	assert try_assoc(rig, &net) == .refused_state
	assert rig.nic.assoc.auth_seen && rig.nic.assoc.assoc_sent == 0 // it authenticated, then stopped
	clean(rig)
}

fn test_frames_that_are_not_for_an_exchange_are_not_counted_as_one() {
	mut rig, _ := ap_rig()
	// An answer arriving with nothing waiting is a straggler, as before.
	rig.card.ap_authed = true
	rig.card.ap_send(0xb0, [u8(0), 0, 2, 0, 0, 0])
	rig.card.pump()
	before := rig.nic.scan_idle_frames
	rig.nic.drain_rx(5)
	assert rig.nic.scan_idle_frames == before + 2 // its PHY info and the frame itself, as before this change
	assert rig.nic.assoc.rx_seen == 0 && !rig.nic.assoc.auth_seen
}

fn test_the_request_builders_refuse_what_cannot_be_described() {
	mut net := ap_net(6, 7, typical_rates, 100)
	mut out := [assoc_frame_max]u8{}
	assert assoc_request(mac6(), &net, &out[0]) == 51
	net.ssid_len = 0
	assert assoc_request(mac6(), &net, &out[0]) == 0
	net.ssid_len = 33
	assert assoc_request(mac6(), &net, &out[0]) == 0
	net.ssid_len = 5
	net.rate_count = 0
	assert assoc_request(mac6(), &net, &out[0]) == 0
	// The longest it can be: a 32-byte name and 16 rates still fit the buffer.
	net.ssid_len = 32
	net.rate_count = 16
	assert assoc_request(mac6(), &net, &out[0]) == 24 + 4 + 2 + 32 + 2 + 8 + 2 + 8
}

fn mac6() [6]u8 {
	mut m := [6]u8{}
	for i in 0 .. 6 { m[i] = model_mac[i] }
	return m
}

fn test_an_answer_from_another_access_point_is_not_taken() {
	mut rig, net := ap_rig()
	rig.card.ap_from_other = true
	assert try_assoc(rig, &net) == .auth_unanswered
	assert !rig.nic.assoc.auth_seen && rig.nic.assoc.rx_not_ours >= 3
	clean(rig)
}

fn test_a_lost_request_is_sent_again() {
	mut rig, net := ap_rig()
	rig.card.ap_auth_skip = 2 // the first two requests are lost on the air
	assert try_assoc(rig, &net) == .associated
	assert rig.nic.assoc.auth_sent == 3 && rig.nic.assoc.auth_acked == 3 && rig.nic.assoc.assoc_sent == 1
	// Three requests is all it sends: a fourth loss ends the exchange.
	mut rig2, net2 := ap_rig()
	rig2.card.ap_auth_skip = 3
	assert try_assoc(rig2, &net2) == .auth_unanswered
	assert rig2.nic.assoc.auth_sent == 3
}

fn test_a_stray_answer_of_the_wrong_kind_does_not_overwrite_the_real_one() {
	mut rig, net := ap_rig()
	rig.card.ap_stray_after_assoc = true // an authentication answer arrives right behind the association answer
	assert try_assoc(rig, &net) == .associated
	assert rig.nic.assoc.assoc_status == 0 && rig.nic.assoc.aid == 5
	assert rig.nic.assoc.rx_other >= 1
	clean(rig)
}

fn status_words(rig &Rig) []u32 {
	mut data := [wlan_status_bytes]u8{}
	rig.nic.pack_wlan_status(WlanView{ radio: true }, unsafe { &data[0] })
	mut out := []u32{}
	for at in [212, 216, 220, 224, 228, 232] { out << w32(data[..], at) }
	return out
}

fn test_the_status_says_what_the_last_join_did_and_never_a_zero_for_unseen() {
	// Nothing tried: no statuses (0xffffffff), not 0, which would read as "accepted".
	mut rig, net := ap_rig()
	mut st := status_words(rig)
	assert st[2] == 0 && st[3] == 0xffffffff && st[4] == 0xffffffff && st[5] == 0
	assert st[0] == 6 && st[1] == 0 // the six join steps ran, none refused
	// Rejected association: its status, the accepted authentication's status, and a code that is
	// not "nothing tried" (1 + assoc_rejected).
	rig.card.ap_assoc_status = 17
	assert try_assoc(rig, &net) == .assoc_rejected
	st = status_words(rig)
	assert st[2] == 1 + u32(AssocResult.assoc_rejected) && st[3] == 0 && st[4] == 17 && st[5] == 0
	// Accepted.
	mut rig2, net2 := ap_rig()
	assert try_assoc(rig2, &net2) == .associated
	st = status_words(rig2)
	assert st[2] == 1 && st[3] == 0 && st[4] == 0 && st[5] == 5
	// An authentication nobody answers: neither status was seen.
	mut rig3, net3 := ap_rig()
	rig3.card.ap_auth_silent = true
	assert try_assoc(rig3, &net3) == .auth_unanswered
	st = status_words(rig3)
	assert st[2] == 1 + u32(AssocResult.auth_unanswered) && st[3] == 0xffffffff && st[4] == 0xffffffff
}

fn parse_of(s string) (JoinCommand, string) {
	b := s.bytes()
	cmd, at, n := parse_join_command(b.data, u32(b.len))
	return cmd, if cmd == .invalid { '' } else { s[int(at)..int(at + n)] }
}

fn test_a_line_written_to_the_device_names_one_command_and_one_network() {
	lines := ['join Guest', 'join Guest\n', 'join Guest\r\n', 'join My Home Net', 'refusal-test Torial\n',
		'join ' + 'a'.repeat(32)]
	commands := [JoinCommand.open, .open, .open, .open, .refusal_test, .open]
	names := ['Guest', 'Guest', 'Guest', 'My Home Net', 'Torial', 'a'.repeat(32)] // spaces belong to the name
	for i, line in lines {
		cmd, got := parse_of(line)
		assert cmd == commands[i], 'command for ${line.bytes()}'
		assert got == names[i], 'name for ${line.bytes()}'
	}
}

fn test_a_line_that_names_nothing_clear_is_invalid_and_never_trimmed_to_fit() {
	for line in ['', '\n', 'join', 'join ', 'join \n', 'joinGuest', 'Join Guest', 'join  ', 'connect Guest',
		'refusal-test', 'refusal-test ', 'join ' + 'a'.repeat(33), 'join Gu\x01est', 'join Gu\x7fest',
		'join Guest\nrefusal-test Torial', ' join Guest'] {
		cmd, _ := parse_of(line)
		// 'join  ' is a command with a one-space name: it is a name, not an error; every other line here is not.
		if line == 'join  ' { continue }
		assert cmd == .invalid, 'accepted: ${line.bytes()}'
	}
	cmd, name := parse_of('join  ')
	assert cmd == .open && name == ' '
}

fn test_the_bare_join_and_the_report_are_their_own_commands() {
	cmd, name := parse_of('join-bare Torial-guest\n')
	assert cmd == .open_bare && name == 'Torial-guest'
	// "join-bare" is not "join" with a name that starts with "-bare".
	cmd2, name2 := parse_of('join -bare x')
	assert cmd2 == .open && name2 == '-bare x'
	for line in ['report', 'report\n', 'report\r\n'] {
		c, got := parse_of(line)
		assert c == .report && got == '', 'report line ${line.bytes()}'
	}
	// Anything that is not exactly the word is refused; the report takes no name.
	for line in ['join-bare', 'join-bare ', 'reports', 'report ', 'report now', 'Report', ' report',
		'report\nreport', 'reportjoin Guest', 'join-bareGuest'] {
		c, _ := parse_of(line)
		assert c == .invalid, 'accepted: ${line.bytes()}'
	}
}
