// SPDX-License-Identifier: ISC
// ATH9K_SRC=<dir> VINIX_AR9271_FW=<file> v run tests/ath9k_htc/mutants.v
//
// Does the suite notice the bugs it exists to catch? Each mutant puts one real defect into a fresh
// copy of the driver (a wrong byte order, a dropped bounds check, a stale value reused) and runs the
// whole suite on the copy. The baseline must pass first; every mutant must then FAIL ON AN
// ASSERTION. Anything else is reported and makes this program exit non-zero:
//   SURVIVED  the suite stayed green with the bug in: the suite cannot see it
//   INVALID   the mutation text was not found exactly once, or the copy did not compile: the
//             mutant never ran, so it proves nothing
//   CRASHED   the suite died without an assertion (a hang or a fault): noticed, but by luck
// The mutants are the actual defects, written as the code a hurried change would leave.
module main

import os

struct Mutant {
	name string
	file string
	old  string
	new  string
}

const mutants = [
	// ---- firmware download plan
	Mutant{'firmware chunks are 8192 bytes, not 4096', 'ids.v', 'pub const fw_chunk_bytes = 4096', 'pub const fw_chunk_bytes = 8192'},
	Mutant{'wValue is the address, not the address >> 8', 'fwload.v', 'value:   u16((fw_load_address + p.pos) >> 8)', 'value:   u16((fw_load_address + p.pos))'},
	Mutant{'every chunk goes to the load address (offset ignored)', 'fwload.v', 'value:   u16((fw_load_address + p.pos) >> 8)', 'value:   u16(fw_load_address >> 8)'},
	Mutant{'the start request names the load address, not the entry point', 'fwload.v', 'value:   u16(fw_text_address >> 8)', 'value:   u16(fw_load_address >> 8)'},
	Mutant{'the start request is never sent', 'fwload.v', 'if !p.completed {', 'if false {'},
	Mutant{'an empty image is accepted', 'fwload.v', 'if size == 0 || size > fw_max_bytes {', 'if size > fw_max_bytes {'},
	Mutant{'an image too big to address is accepted', 'fwload.v', 'if size == 0 || size > fw_max_bytes {', 'if size == 0 {'},
	Mutant{'the download request code is the start request code', 'ids.v', 'pub const fw_download_request = u8(0x30)', 'pub const fw_download_request = u8(0x31)'},
	// ---- receive splitter
	Mutant{'the receive tag is not checked', 'stream.v', 'if pkt_tag != rx_stream_tag {', 'if false {'},
	Mutant{'the receive tag constant is byte-swapped', 'ids.v', 'pub const rx_stream_tag = u16(0x4e00)', 'pub const rx_stream_tag = u16(0x004e)'},
	Mutant{'the transmit tag constant is byte-swapped', 'ids.v', 'pub const tx_stream_tag = u16(0x697e)', 'pub const tx_stream_tag = u16(0x7e69)'},
	Mutant{'the length limit is not checked', 'stream.v', 'if pkt_len > rx_packet_bytes_max {', 'if false {'},
	Mutant{'packets are not padded to four bytes', 'stream.v', 'pad := if pkt_len & 3 == 0 { 0 } else { 4 - (pkt_len & 3) }', 'pad := 0'},
	Mutant{'a packet ending exactly on the boundary is called split', 'stream.v', 'if index > rx_buf_bytes {', 'if index >= rx_buf_bytes {'},
	Mutant{'a header cut off by the end of the transfer is read from stale bytes', 'stream.v', 'if index + stream_header_bytes > len {', 'if false {'},
	Mutant{'a payload running past the end of the transfer is read from stale bytes', 'stream.v', 'if chk + stream_header_bytes + pkt_len > len {', 'if false {'},
	Mutant{'only nine packets of a full transfer are delivered', 'stream.v', 'if out.count == rx_packets_per_transfer_max {', 'if out.count == rx_packets_per_transfer_max - 1 {'},
	Mutant{'a bad tag keeps the packets found before it', 'stream.v', 's.stats.bad_tag++\n\t\t\ts.drop_transfer(mut out)\n\t\t\treturn', 's.stats.bad_tag++\n\t\t\tbreak'},
	Mutant{'a short continuation is finished from stale bytes', 'stream.v', 'if rest < 0 || len < rest {', 'if rest < 0 {'},
	Mutant{'a split packet is finished with its padding counted as payload', 'stream.v', 'rest := s.remain - s.pad // payload bytes still to come', 'rest := s.remain // payload bytes still to come'},
	Mutant{'after a continuation the next packet is looked for before its padding ends', 'stream.v', 'index = s.remain\n\t\ts.remain = 0', 'index = s.remain - s.pad\n\t\ts.remain = 0'},
	Mutant{'a finished packet and the next split share one buffer', 'stream.v', 's.next = 1 - s.fill', 's.next = s.fill'},
	Mutant{'a split is trusted from a short transfer', 'stream.v', 'if len != rx_buf_bytes {', 'if false {'},
	Mutant{'a packet too big to finish from one more transfer is carried', 'stream.v', 'if index - rx_buf_bytes - pad > rx_buf_bytes {', 'if false {'},
	Mutant{'the first part of a split packet is four bytes too long', 'stream.v', 'have := rx_buf_bytes - chk - stream_header_bytes', 'have := rx_buf_bytes - chk'},
	Mutant{'a transfer longer than the buffer is accepted', 'stream.v', 'if len < 0 || len > rx_buf_bytes {', 'if len < 0 {'},
	Mutant{'a short continuation leaves the carry in place', 'stream.v', 's.stats.short_continuation++\n\t\t\ts.remain = 0', 's.stats.short_continuation++'},
	Mutant{'receive lengths are read big-endian', 'stream.v', 'return unsafe { u16(data[at]) | (u16(data[at + 1]) << 8) }', 'return unsafe { (u16(data[at]) << 8) | u16(data[at + 1]) }'},
	// ---- transmit builder
	Mutant{'the transmit length is one too long', 'stream.v', 't.buf[t.offset] = u8(n)', 't.buf[t.offset] = u8(n + 1)'},
	Mutant{'transmit packets are not aligned', 'stream.v', 't.offset += ((stream_header_bytes + n - 1) / 4 + 1) * 4', 't.offset += stream_header_bytes + n'},
	Mutant{'the transfer length includes a padding byte', 'stream.v', 't.len = t.offset + stream_header_bytes + n', 't.len = t.offset + stream_header_bytes + n + 1'},
	Mutant{'the aggregate has no packet limit', 'stream.v', 'if n < 0 || n > 0xffff || t.count >= tx_aggregate_max { return false }', 'if n < 0 || n > 0xffff { return false }'},
	Mutant{'the space check ignores what is already in the buffer', 'stream.v', 'if t.offset + stream_header_bytes + n > t.cap { return false }', 'if n > t.cap { return false }'},
	// ---- HTC
	Mutant{'16-bit fields are written little-endian', 'htc.v', 'buf[at] = u8(v >> 8)\n\t\tbuf[at + 1] = u8(v)', 'buf[at] = u8(v)\n\t\tbuf[at + 1] = u8(v >> 8)'},
	Mutant{'32-bit fields are written little-endian', 'htc.v', 'buf[at] = u8(v >> 24)\n\t\tbuf[at + 1] = u8(v >> 16)\n\t\tbuf[at + 2] = u8(v >> 8)\n\t\tbuf[at + 3] = u8(v)', 'buf[at] = u8(v)\n\t\tbuf[at + 1] = u8(v >> 8)\n\t\tbuf[at + 2] = u8(v >> 16)\n\t\tbuf[at + 3] = u8(v >> 24)'},
	Mutant{'connect request names the pipes the wrong way round', 'htc.v', 'buf[14] = service_dl_pipe(service)\n\t\tbuf[15] = service_ul_pipe(service)', 'buf[14] = service_ul_pipe(service)\n\t\tbuf[15] = service_dl_pipe(service)'},
	Mutant{'the control service is put on the bulk pipe', 'htc.v', 'svc_wmi_control { u8(pipe_reg_out) }', 'svc_wmi_control { u8(pipe_wlan_tx) }'},
	Mutant{'the credit offer is not sent', 'htc.v', 'buf[11] = u8(credits)', 'buf[11] = 0'},
	Mutant{'the credit offer names the wrong pipe', 'htc.v', 'buf[10] = u8(pipe_wlan_tx)', 'buf[10] = u8(pipe_wlan_rx)'},
	Mutant{'the credit offer is 45 (the AR7010 number)', 'ids.v', 'pub const htc_credits_ar9271 = 33', 'pub const htc_credits_ar9271 = 45'},
	Mutant{'the connect request message is eight bytes', 'ids.v', 'pub const htc_conn_svc_msg_bytes = 10', 'pub const htc_conn_svc_msg_bytes = 8'},
	Mutant{'the granted endpoint is read from the status byte', 'htc.v', 'r.conn_endpoint = unsafe { data[r.payload_off + 5] }', 'r.conn_endpoint = unsafe { data[r.payload_off + 4] }'},
	Mutant{'the status is read from the endpoint byte', 'htc.v', 'r.status = unsafe { data[r.payload_off + 4] }', 'r.status = unsafe { data[r.payload_off + 5] }'},
	Mutant{'the READY credits are read from the wrong place', 'htc.v', 'r.credits = be16_at(data, r.payload_off + 2)', 'r.credits = be16_at(data, r.payload_off + 4)'},
	Mutant{'a watchdog-pattern frame is read from byte 0', 'htc.v', 'base = 4', 'base = 0'},
	Mutant{'a receive trailer is counted as payload', 'htc.v', '\t\tr.payload_len -= trailer\n', ''},
	Mutant{'endpoint 22 is accepted', 'htc.v', 'if int(epid) >= htc_endpoint_max { return r }', 'if int(epid) > htc_endpoint_max { return r }'},
	Mutant{'a READY cut short is read as whole', 'htc.v', 'if r.payload_len < htc_ready_msg_bytes { return r }', ''},
	Mutant{'a connect response cut short is read as whole', 'htc.v', 'if r.payload_len < htc_conn_svc_rsp_bytes { return r }', ''},
	Mutant{'endpoint 0 may be given to a service', 'htc.v', 'r.conn_endpoint == 0 || int(r.conn_endpoint) >= htc_endpoint_max', 'int(r.conn_endpoint) >= htc_endpoint_max'},
	Mutant{'a response for another service is taken as the answer', 'htc.v', 'if h.pending == 0 || r.service_id != h.pending {', 'if h.pending == 0 {'},
	Mutant{'a refused service is given an endpoint anyway', 'htc.v', '} else if r.status != htc_service_success {', '} else if false {'},
	Mutant{'a second connect request may be sent while one is out', 'htc.v', 'if h.stage != .ready || h.pending != 0 { return 0 }', 'if h.stage != .ready { return 0 }'},
	Mutant{'credits may be offered with no control service', 'htc.v', '|| h.endpoint_of(svc_wmi_control) < 0 { return 0 }', '{ return 0 }'},
	Mutant{'start may be sent before the credits', 'htc.v', 'if h.stage != .configured { return 0 }', 'if false { return 0 }'},
	Mutant{'a second READY restarts the session', 'htc.v', 'if h.stage == .idle {\n\t\t\t\th.stage = .ready', 'if true {\n\t\t\t\th.stage = .ready'},
	Mutant{'a service with no pipes may be connected', 'htc.v', '\tif service_ul_pipe(service) == 0 { return 0 }\n', ''},
	// ---- WMI
	Mutant{'the WMI sequence is written where the id goes', 'wmi.v', 'put_be16(buf, htc_frame_header_bytes, id)', 'put_be16(buf, htc_frame_header_bytes, seq)'},
	Mutant{'the WMI id is written where the sequence goes', 'wmi.v', 'put_be16(buf, htc_frame_header_bytes + 2, seq)', 'put_be16(buf, htc_frame_header_bytes + 2, id)'},
	Mutant{'the frame length leaves out the WMI header', 'wmi.v', 'htc_put_header(buf, endpoint, 0, payload)', 'htc_put_header(buf, endpoint, 0, args_len)'},
	Mutant{'register write arguments are value then address', 'wmi.v', 'put_be32(buf, 0, addr)\n\tput_be32(buf, 4, value)', 'put_be32(buf, 0, value)\n\tput_be32(buf, 4, addr)'},
	Mutant{'read-modify-write sets and clears are swapped', 'wmi.v', 'put_be32(buf, 4, set)\n\tput_be32(buf, 8, clr)', 'put_be32(buf, 4, clr)\n\tput_be32(buf, 8, set)'},
	Mutant{'the sequence wraps to zero', 'wmi.v', '\tif w.tx_seq == 0 { w.tx_seq = 1 }\n', ''},
	Mutant{'a command may start while one is pending', 'wmi.v', '\tif w.pending != 0 { return 0 }\n', ''},
	Mutant{'an answer with the wrong sequence is accepted', 'wmi.v', 'if w.pending == 0 || m.seq != w.pending {', 'if w.pending == 0 {'},
	Mutant{'events are taken for answers', 'wmi.v', 'if m.is_event {', 'if false {'},
	Mutant{'the event bit is 0x2000', 'ids.v', 'pub const wmi_event_flag = u16(0x1000)', 'pub const wmi_event_flag = u16(0x2000)'},
	Mutant{'abandoning a command leaves it pending', 'wmi.v', 'pub fn (mut w WmiHost) abandon() {\n\tw.pending = 0', 'pub fn (mut w WmiHost) abandon() {\n\tw.pending = w.pending'},
	Mutant{'REG_READ has the REG_WRITE number', 'ids.v', 'pub const wmi_reg_read = u16(0x14)', 'pub const wmi_reg_read = u16(0x15)'},
	Mutant{'GET_FW_VERSION has the wrong number', 'ids.v', 'pub const wmi_get_fw_version = u16(0x03)', 'pub const wmi_get_fw_version = u16(0x04)'},
	Mutant{'the control service id is wrong', 'ids.v', 'pub const svc_wmi_control = u16(0x0100)', 'pub const svc_wmi_control = u16(0x0109)'},
]

fn run_suite(root string, work string, mutate Mutant) (int, string) {
	os.rmdir_all(work) or {}
	os.mkdir_all(work) or { panic(err) }
	for name in os.ls(root + '/kernel/dev/ath9k_htc') or { panic(err) } {
		if !name.ends_with('.v') || name.starts_with('platform_') { continue }
		os.cp(root + '/kernel/dev/ath9k_htc/' + name, work + '/' + name) or { panic(err) }
	}
	for name in os.ls(root + '/tests/ath9k_htc') or { panic(err) } {
		if !name.ends_with('.v') || name == 'run.v' || name == 'mutants.v' { continue }
		os.cp(root + '/tests/ath9k_htc/' + name, work + '/' + name) or { panic(err) }
	}
	os.write_file(work + '/v.mod', "Module { name: 'ath9k_htc_fixture' }") or { panic(err) }
	if mutate.file != '' {
		path := work + '/' + mutate.file
		text := os.read_file(path) or { panic(err) }
		if text.count(mutate.old) != 1 {
			return -1, 'mutation text found ${text.count(mutate.old)} times in ${mutate.file}, want exactly 1'
		}
		os.write_file(path, text.replace(mutate.old, mutate.new)) or { panic(err) }
	}
	vexe := os.getenv_opt('V') or { @VEXE }
	res := os.execute('timeout 600 ${vexe} -nocache -gc none -manualfree -cc clang test ${work} 2>&1')
	return res.exit_code, res.output
}

fn main() {
	// The mutants are only meaningful against the full suite, including the source cross-check
	// and the real firmware image: without them the constant mutants would be killed (or missed)
	// by luck. Refuse rather than run a weaker suite.
	for name in ['ATH9K_SRC', 'VINIX_AR9271_FW'] {
		if os.getenv(name) == '' {
			eprintln('ERROR: ${name} is not set; the mutant run needs the full suite. Refusing to report a result.')
			exit(2)
		}
	}
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	work := os.join_path(os.temp_dir(), 'vinix-ath9k-mut-${os.getpid()}')
	defer { os.rmdir_all(work) or {} }
	code, out := run_suite(root, work, Mutant{})
	if code != 0 {
		eprintln('BASELINE IS NOT GREEN (exit ${code}); no mutant result would mean anything.\n${out}')
		exit(2)
	}
	if out.count('OK ') < 6 {
		eprintln('BASELINE ran fewer than 6 test files; refusing to report.\n${out}')
		exit(2)
	}
	println('baseline: green')
	only := os.getenv('MUT_ONLY') // run just the mutants whose name contains this
	mut bad := 0
	mut ran := 0
	for m in mutants {
		if only != '' && !m.name.contains(only) { continue }
		ran++
		c, o := run_suite(root, work, m)
		mut verdict := ''
		if c == -1 {
			verdict = 'INVALID  ${o}'
		} else if c == 0 {
			verdict = 'SURVIVED'
		} else if o.contains(': fn test_') {
			verdict = 'killed' // V names the test and the failed assertion
		} else if o.contains('V panic: array index out of range') || o.contains('V panic: fixed array index out of range') {
			// An overflow the guard exists to stop, noticed by the suite's own bounds check. Counts
			// as killed, but is labelled: a kernel built without bounds checks would not have noticed.
			verdict = 'killed (by a bounds panic)'
		} else if o.contains('error:') {
			verdict = 'INVALID  did not compile'
		} else {
			verdict = 'CRASHED  (exit ${c}) without a failed assertion'
		}
		if !verdict.starts_with('killed') || only != '' {
			if !verdict.starts_with('killed') { bad++ }
			lines := o.split_into_lines()
			mut from := 0
			for i, l in lines {
				if l.contains('FAIL') || l.contains('panic') { from = i; break }
			}
			to := if lines.len > from + 14 { from + 14 } else { lines.len }
			println(lines[from..to].join('\n'))
		}
		println('${verdict:-9} ${m.name}')
	}
	println('${ran - bad} of ${ran} mutants killed by a failed assertion')
	if bad > 0 { exit(1) }
}
