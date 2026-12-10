// SPDX-License-Identifier: ISC
module ath9k_htc

// HTC frames. Every expected byte string is written out by hand from the packed structs in
// htc_hst.h (all multi-byte fields big-endian), not produced by the code under test.


fn test_connect_wmi_control_by_hand() {
	mut buf := []u8{len: 64}
	n := htc_build_connect_service(buf.data, buf.len, svc_wmi_control, 0)
	// frame header: endpoint 0, flags 0, payload length 8, control 00 00 00 00
	// message: id 0002, service 0100, flags 0000, dl pipe 3, ul pipe 4, meta 0, pad 0
	assert buf[..n] == hex('00 00 00 0a 00 00 00 00  00 02 01 00 00 00 03 04 00 00')
}

fn test_connect_a_data_service_uses_the_bulk_pipes() {
	mut buf := []u8{len: 64}
	n := htc_build_connect_service(buf.data, buf.len, svc_wmi_beacon, 0)
	assert buf[..n] == hex('00 00 00 0a 00 00 00 00  00 02 01 01 00 00 02 01 00 00') // dl 2, ul 1
	n2 := htc_build_connect_service(buf.data, buf.len, svc_wmi_data_vo, 0)
	assert buf[..n2] == hex('00 00 00 0a 00 00 00 00  00 02 01 05 00 00 02 01 00 00')
}

fn test_config_pipe_by_hand() {
	mut buf := []u8{len: 64}
	n := htc_build_config_pipe(buf.data, buf.len, 33)
	// message id 0005, pipe 1 (bulk out), credits 0x21
	assert buf[..n] == hex('00 00 00 04 00 00 00 00  00 05 01 21')
}

fn test_setup_complete_by_hand() {
	mut buf := []u8{len: 64}
	n := htc_build_setup_complete(buf.data, buf.len)
	assert buf[..n] == hex('00 00 00 02 00 00 00 00  00 04')
}

fn test_builders_refuse_a_buffer_that_is_too_small() {
	mut buf := []u8{len: 64}
	assert htc_build_connect_service(buf.data, 17, svc_wmi_control, 0) == 0
	assert htc_build_connect_service(buf.data, 18, svc_wmi_control, 0) == 18
	assert htc_build_config_pipe(buf.data, 11, 33) == 0
	assert htc_build_setup_complete(buf.data, 9) == 0
}

fn test_parse_ready() {
	// message id 0001, credits 0x0021, credit size 0x0600, max endpoints 4, pad
	f := hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00')
	r := htc_parse(f.data, f.len)
	assert r.kind == .ready
	assert r.credits == 0x21
	assert r.credit_size == 0x0600
	assert r.max_endpoints == 4
}

// Linux tests the length of a READY message against the size of the message alone (8), so a frame
// holding only part of it is read as if whole. Here every field must be present.
fn test_ready_cut_short_is_not_ready() {
	f := hex('00 00 00 08 00 00 00 00  00 01 00 21 06')
	assert htc_parse(f.data, f.len).kind != .ready
}

fn test_parse_connect_response() {
	// id 0003, service 0100, status 0, endpoint 1, max message length 0x05dc, meta 0, pad 0
	f := hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 01 05 dc 00 00')
	r := htc_parse(f.data, f.len)
	assert r.kind == .connect_response
	assert r.service_id == 0x0100
	assert r.status == 0
	assert r.conn_endpoint == 1
	assert r.max_msg_len == 0x05dc
}

fn test_connect_response_cut_short() {
	f := hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 01 05')
	assert htc_parse(f.data, f.len).kind != .connect_response
}

fn test_unknown_control_message_is_not_an_error() {
	f := hex('00 00 00 04 00 00 00 00  00 06 00 00') // CONFIG_PIPE_RESPONSE: Linux ignores it
	r := htc_parse(f.data, f.len)
	assert r.kind == .other_control
}

fn test_service_data_frame() {
	f := hex('03 00 00 04 00 00 00 00  de ad be ef')
	r := htc_parse(f.data, f.len)
	assert r.kind == .service_data
	assert r.endpoint == 3
	assert r.payload_off == 8
	assert r.payload_len == 4
}

fn test_trailer_is_cut_from_service_data() {
	// flags 0x02 = receive trailer; control[0] = 3 trailer bytes at the end
	f := hex('02 02 00 08 03 00 00 00  01 02 03 04 05 aa bb cc')
	r := htc_parse(f.data, f.len)
	assert r.kind == .service_data
	assert r.payload_len == 5
	// a trailer longer than the payload is a broken frame
	g := hex('02 02 00 04 09 00 00 00  01 02 03 04')
	assert htc_parse(g.data, g.len).kind == .invalid
}

fn test_watchdog_pattern_shifts_the_header() {
	// the 4 bytes 00 c6 00 00 lead; the real header and message follow
	f := hex('00 c6 00 00  00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00')
	r := htc_parse(f.data, f.len)
	assert r.kind == .ready
	assert r.credits == 0x21
	assert r.payload_off == 12
}

fn test_panic_frame_and_impossible_endpoints() {
	f := hex('99 00 00 10 00 00 00 00  33 22 11 99 00 00 00 00')
	assert htc_parse(f.data, f.len).kind == .panic_report
	g := hex('16 00 00 00 00 00 00 00') // endpoint 22 does not exist (ENDPOINT_MAX)
	assert htc_parse(g.data, g.len).kind == .invalid
	h := hex('15 00 00 00 00 00 00 00') // 21 is the last
	assert htc_parse(h.data, h.len).kind == .service_data
	short := hex('00 00 00')
	assert htc_parse(short.data, short.len).kind == .invalid
}

// ---- the host side of the setup

fn feed_host(mut h HtcHost, f []u8) HtcRx {
	return h.on_frame(f.data, f.len)
}

fn test_host_follows_the_setup_order() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	// before READY nothing may be sent
	assert h.connect(svc_wmi_control, buf.data, buf.len) == 0
	assert h.config_pipe(buf.data, buf.len) == 0
	assert h.setup_complete(buf.data, buf.len) == 0
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	assert h.stage == .ready
	// one request at a time
	assert h.connect(svc_wmi_control, buf.data, buf.len) == 18
	assert h.connect(svc_wmi_beacon, buf.data, buf.len) == 0
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 01 05 dc 00 00'))
	assert h.endpoint_of(svc_wmi_control) == 1
	assert h.ul_pipe[1] == 4 && h.dl_pipe[1] == 3
	assert h.max_msg_len[1] == 0x05dc
	// credits only after the control service is up; start only after credits
	assert h.setup_complete(buf.data, buf.len) == 0
	assert h.config_pipe(buf.data, buf.len) == 12
	assert h.stage == .configured
	assert h.connect(svc_wmi_beacon, buf.data, buf.len) == 0 // no more services once configured
	assert h.setup_complete(buf.data, buf.len) == 10
	assert h.stage == .started
}

fn test_host_refused_service_assigns_nothing() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	assert h.connect(svc_wmi_cab, buf.data, buf.len) > 0
	// status 1 = not found, endpoint 5 named anyway
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 02 01 05 05 dc 00 00'))
	assert h.endpoint_of(svc_wmi_cab) < 0
	assert h.service[5] == 0
	assert h.pending == 0 // the request is over; another may be sent
	assert h.last_status == 1
}

fn test_host_will_not_reassign_endpoint_zero() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	assert h.connect(svc_wmi_control, buf.data, buf.len) > 0
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 00 05 dc 00 00')) // success, endpoint 0
	assert h.service[0] == 0
	assert h.endpoint_of(svc_wmi_control) < 0
	assert h.bad_responses == 1
	// and one past the last endpoint
	assert h.connect(svc_wmi_control, buf.data, buf.len) > 0
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 16 05 dc 00 00'))
	assert h.endpoint_of(svc_wmi_control) < 0
	assert h.bad_responses == 2
}

fn test_host_ignores_a_response_nobody_asked_for() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	// no request out
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 02 05 dc 00 00'))
	assert h.endpoint_of(svc_wmi_control) < 0
	assert h.bad_responses == 1
	// a request for one service answered with another service's response
	assert h.connect(svc_wmi_cab, buf.data, buf.len) > 0
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 03 00 02 05 dc 00 00')) // uapsd
	assert h.endpoint_of(svc_wmi_uapsd) < 0
	assert h.endpoint_of(svc_wmi_cab) < 0
	assert h.pending == svc_wmi_cab // still waiting for the right answer
	assert h.bad_responses == 2
}

fn test_host_refuses_a_service_it_has_no_pipes_for() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	assert h.connect(0x0109, buf.data, buf.len) == 0
	assert h.connect(0x0001, buf.data, buf.len) == 0
	assert h.pending == 0
}

fn test_a_second_ready_does_not_restart_a_session() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	assert h.connect(svc_wmi_control, buf.data, buf.len) > 0
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 00 00 01 05 dc 00 00'))
	assert h.config_pipe(buf.data, buf.len) > 0
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 77 06 00 04 00'))
	assert h.stage == .configured // not pulled back to ready
	assert h.credits_seen == 0x21
}

// The credit offer is for the pipes the connected services use; with only a data service up and no
// control service there is no way to send WMI afterwards, so the offer is refused.
fn test_credits_are_refused_without_the_control_service() {
	mut h := HtcHost{}
	mut buf := []u8{len: 64}
	feed_host(mut h, hex('00 00 00 08 00 00 00 00  00 01 00 21 06 00 04 00'))
	assert h.connect(svc_wmi_beacon, buf.data, buf.len) > 0
	feed_host(mut h, hex('00 00 00 0a 00 00 00 00  00 03 01 01 00 02 05 dc 00 00'))
	assert h.endpoint_of(svc_wmi_beacon) == 2
	assert h.endpoint_of(svc_wmi_control) < 0
	assert h.config_pipe(buf.data, buf.len) == 0
	assert h.stage == .ready
}
