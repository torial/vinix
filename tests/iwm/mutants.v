// SPDX-License-Identifier: ISC
// v run tests/iwm/mutants.v
//
// Does the suite notice the bugs it exists to catch? Each mutant puts one real
// defect into a fresh copy of the driver (a dropped bounds check, a stale value
// reused, a step skipped) and runs the whole suite on the copy. The baseline must
// pass first; every mutant must then FAIL ON AN ASSERTION. Anything else is
// reported and makes this program exit non-zero:
//   SURVIVED  the suite stayed green with the bug in: the suite cannot see it
//   INVALID   the mutation text was not found exactly once, or the copy did not
//             compile: the mutant never ran, so it proves nothing
//   CRASHED   the suite died without an assertion (a hang or a fault); the bug is
//             noticed, but by luck, so it is listed separately
//
// The mutants are the actual defects, written as the code a hurried change would
// leave, not cosmetic edits: a gentle mutation passes because the test is weak,
// not because the guard is strong.
module main

import os

struct Mutant {
	name string
	file string
	old  string
	new  string
}

const mutants = [
	Mutant{'PHY database is not replayed to the REGULAR image', 'config.v', 'n.config_step(n.send_phy_db())', 'n.config_step(true)'},
	Mutant{'a command too big for its slot is built in the slot anyway', 'cmd.v', 'if total > cmd_slot_bytes {', 'if total > cmd_slot_bytes + 100000 {'},
	Mutant{'wide header states the wrong payload length', 'cmd.v', 'if group != 0 { store_half(buf, 4, u16(len)) }', 'if group != 0 { store_half(buf, 4, u16(len + 1)) }'},
	Mutant{'DQA switch sent without its group', 'config.v', 'send_cmd_ex(cmd_dqa_enable, group_data_path,', 'send_cmd_ex(cmd_dqa_enable, 0,'},
	Mutant{'frame CRC is not checked', 'scan.v', 'if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {', 'if status & rx_mpdu_status_overrun_ok == 0 {'},
	Mutant{'frame overrun flag is not checked', 'scan.v', 'if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {', 'if status & rx_mpdu_status_crc_ok == 0 {'},
	Mutant{'PHY info is reused for the next frame', 'scan.v', '	n.scan.have_phy = false\n	if !had_phy {', '	if !had_phy {'},
	Mutant{'an element may run past the end of the frame', 'scan.v', 'if size > length - at { // the element runs past the frame', 'if size > length { // the element runs past the frame'},
	Mutant{'an SSID longer than 32 bytes is accepted', 'scan.v', '				if size > 32 {\n					n.scan.dropped_bad++', '				if size > 255 {\n					n.scan.dropped_bad++'},
	Mutant{'the 5 GHz SKU bit is ignored', 'nvm.v', 'if index >= nvm_num_2ghz_channels && n.nvm_sku & nvm_sku_band_52ghz == 0 { return false }', ''},
	Mutant{'the beacon\'s own channel is ignored', 'scan.v', 'if ds_channel != 0 { found.channel = ds_channel }', ''},
	Mutant{'a hidden beacon erases a known name', 'scan.v', 'if found.ssid_len == 0 && old.ssid_len != 0 {', 'if false {'},
	Mutant{'the network table can overflow', 'scan.v', 'if n.scan.count >= scan_networks_max {', 'if n.scan.count >= scan_networks_max + 8 {'},
	Mutant{'a repeated address adds a second entry', 'scan.v', 'if n.scan.networks[i].bssid == found.bssid {', 'if false {'},
	Mutant{'the frame length is not checked against the notification', 'scan.v', 'rx_mpdu_header_bytes + length + 4 > plen', 'false'},
	Mutant{'a scan that never ends is called a success', 'scan.v', 'if now >= n.scan.deadline_ns {\n\t\tn.scan.expired = true\n\t\treturn false\n\t}', 'if now >= n.scan.deadline_ns {\n\t\tn.scan.settle_until = now\n\t\treturn true\n\t}'},
	Mutant{'a scan before configuration is allowed', 'scan.v', 'if n.stage != .configured && n.stage != .scanned { return n.fail(.response_malformed) }', ''},
	Mutant{'the scan deadline is counted in polls, not read from the clock', 'scan.v', 'if now >= n.scan.deadline_ns {', 'n.scan.elapsed_ms++\n\tif n.scan.elapsed_ms >= u32(scan_deadline_ms) {'},
	Mutant{'the poll sends the scan abort itself (it runs where nothing may sleep)', 'scan.v', 'n.scan.expired = true\n\t\treturn false', 'n.scan.expired = true\n\t\t_ = n.send_cmd(cmd_scan_abort, unsafe { nil }, 0)\n\t\treturn false'},
	Mutant{'scan frames while no scan runs reach the network table', 'cmd.v', 'notif_rx_mpdu {
			if n.scan.active {', 'notif_rx_mpdu {
			if true {'},
	Mutant{'a stale completion notice finishes the next scan', 'cmd.v', 'if n.scan.active { n.scan_iter_complete(payload, plen) } else { n.scan_idle_frames++ }', 'n.scan_iter_complete(payload, plen)'},
	Mutant{'a scan may be started over a running one', 'scan.v', '\tif n.scan.active { return n.fail(.response_malformed) }\n', ''},
	Mutant{'a failed scan blocks every later one', 'scan.v', '\tn.failure = .none\n\tif !n.chan_ok', '\tif !n.chan_ok'},
	Mutant{'a card that raised an error is allowed another scan', 'scan.v', 'if n.failure.path_broken() { return false }', ''},
	Mutant{'the list holds entries the desktop would reject', 'abi.v', '\t\tif !wlan_listable(net) { continue }\n', ''},
	Mutant{'a signal above 0 dBm is passed on', 'abi.v', '\t\tif rssi > 0 { rssi = 0 }\n', ''},
	Mutant{'a signal below -127 dBm is passed on', 'abi.v', '\t\tif rssi < -127 { rssi = -127 }\n', ''},
	Mutant{'an SSID length over 32 is passed on', 'abi.v', 'len := if net.ssid_len > 32 { u8(32) } else { net.ssid_len }', 'len := net.ssid_len'},
	Mutant{'the networks are listed in table order, not strongest first', 'abi.v', 'i := n.nth_strongest(rank)', 'i := rank'},
	Mutant{'the status does not name the chip', 'abi.v', 'store_word(data, 8, wlan_chip_id)', 'store_word(data, 8, 0)'},
	Mutant{'a timed-out scan makes the whole card a fault', 'abi.v', 'return f == .scan_timeout || f == .no_channel_list || f == .unsupported_firmware', 'return false'},
	Mutant{'the status buffer is not cleared before it is filled', 'abi.v', '\tunsafe { C.memset(voidptr(data), 0, bytes) }', '\t_ = bytes'},
	Mutant{'the count is the table\'s, not what was listed', 'abi.v', '\tstore_word(data, 4, written)', '\tstore_word(data, 4, u32(n.scan.count))'},
	Mutant{'receive buffers are not handed back', 'cmd.v', '	if any { n.restock(closed) }', '	if any && false { n.restock(closed) }'},
	Mutant{'a step the card refuses ends the whole sequence', 'config.v', 'return !n.failure.path_broken()', 'return false'},
	Mutant{'ranking repeats a network that ties', 'scan.v', 'return ra > rb || (ra == rb && a <= b)', 'return ra > rb'},
	Mutant{'the scan lists no channels', 'scan.v', 'if !n.channel_usable(i) { continue }\n		entry', 'if true { continue }\n		entry'},
	Mutant{'PHY database sections are stored under the wrong group', 'phydb.v', 'group = load_half(payload, 4)', 'group = 0'},
	Mutant{'the origin bit is required for scan frames', 'cmd.v', '	match code {\n		notif_rx_phy {', '	match code & u8(if qid & rx_origin_firmware != 0 { 0xff } else { 0 }) {\n		notif_rx_phy {'},
	Mutant{'the scan request uses the wrong channel entry size', 'regs.v', 'const scan_channel_cfg_bytes = 12', 'const scan_channel_cfg_bytes = 16'},
	Mutant{'the probe request is placed after a fixed 40 channel slots', 'scan.v', 'req + u32(scan_req_fixed_bytes) + u32(slots) * scan_channel_cfg_bytes', 'req + u32(scan_req_fixed_bytes) + u32(40) * scan_channel_cfg_bytes'},
	Mutant{'a PHY database entry holds only 1024 bytes (the hardware run 4 defect)', 'regs.v', 'const phy_db_entry_bytes = 4084', 'const phy_db_entry_bytes = 1024'},
	Mutant{'a missing calibration is replayed as an empty section', 'phydb.v', 'if n.phy_db.nch.size == 0 {\n		n.phy_db.skipped_empty++\n	} else if', 'if false {\n		n.phy_db.skipped_empty++\n	} else if'},
	Mutant{'the firmware error table is never read', 'nic.v', 'if why == .hardware_error && !n.fw_err_ok { n.capture_fw_error() }', ''},
	Mutant{'the per-channel count of frames heard is never taken', 'scan.v', '	n.scan.chan_heard[chan_slot(n.scan.phy_channel)]++\n', ''},
	Mutant{'the per-channel count files a beacon under the channel it was heard on, not the one it names', 'scan.v', 'n.scan.chan_beacons[chan_slot(found.channel)]++', 'n.scan.chan_beacons[chan_slot(phy_channel)]++'},
	Mutant{'the per-channel count says every kept beacon names a different channel', 'scan.v', 'if found.channel != phy_channel { n.scan.ds_differs++ }', 'n.scan.ds_differs++'},
	Mutant{'the per-channel count sends a channel past 14 to a real slot', 'scan.v', 'channel <= 14 { int(channel) } else { 0 }', 'channel <= 14 { int(channel) } else { 14 }'},
	Mutant{'an aborted scan is not waited for (review)', 'scan.v', 'for n.scan.abort_pending {', 'for false {'},
	Mutant{'a scan that already ended is aborted and waited for (review)', 'scan.v', '\t\tif n.scan.offload_done { return n.fail(.scan_timeout) }\n', ''},
	Mutant{'a failed abort is turned into a scan timeout (review)', 'scan.v', '\t\tif !aborted && n.failure.path_broken() { return false }\n', ''},
	Mutant{'a lost end report is called a scan timeout (review)', 'scan.v', 'return n.fail(.scan_abort_timeout)', 'return n.fail(.scan_timeout)'},
	Mutant{'the wait for the end report is a thousand times too long (review)', 'scan.v', 'const scan_abort_wait_ns = u64(1_000_000_000)', 'const scan_abort_wait_ns = u64(1_000_000_000_000)'},
	Mutant{'a lost end report does not need a restart (review)', 'nvm.v', '|| f == .command_refused || f == .scan_abort_timeout', '|| f == .command_refused'},
	Mutant{'a blocked radio is never noticed (review)', 'cmd.v', 'n.radio_blocked = !n.radio_enabled', 'n.radio_blocked = false'},
	Mutant{'a blocked radio still reads as booting (review)', 'abi.v', 'if !v.radio || n.radio_blocked {', 'if !v.radio {'},
	Mutant{'a blocked radio still reads as on (review)', 'abi.v', 'if v.radio && !n.radio_blocked {', 'if v.radio {'},
	Mutant{'the station queues share the first ring', 'boot.v', 'u32(n.data_rings[q].bus >> 8))', 'u32(n.data_rings[0].bus >> 8))'},
	Mutant{'the station queues are numbered one too high', 'boot.v', 'fh_mem_cbbc_queue(dqa_min_mgmt_queue + u32(q))', 'fh_mem_cbbc_queue(dqa_min_mgmt_queue + u32(q) + 1)'},
	Mutant{'the supported rates are never captured', 'scan.v', '1, 50 { // supported rates, then extended supported rates', '200 { // supported rates, then extended supported rates'},
	Mutant{'the extended supported rates element is ignored', 'scan.v', '1, 50 { // supported rates', '1 { // supported rates'},
	Mutant{'the rate list is not capped at sixteen', 'scan.v', '\t\t\t\t\tif found.rate_count >= 16 { break }\n', ''},
	Mutant{'a later beacon without rates erases the rates already learnt', 'scan.v', 'if found.rate_count == 0 && old.rate_count != 0 {', 'if false {'},
	Mutant{'the access point station names only the first queue', 'join.v', 'store_word(p, 40, u32(0xf) << dqa_min_mgmt_queue)', 'store_word(p, 40, u32(1) << dqa_min_mgmt_queue)'},
	Mutant{'the MAC context carries the access point\'s address as our own', 'join.v', 'p[16 + i] = mac[i] // our address', 'p[16 + i] = net.bssid[i] // our address'},
	Mutant{'a binding answer too short to hold a status is read as success', 'join.v', '\t// Status 0 is success here, so an answer too short to hold a status must not be read as one.\n\tif n.resp_len < 4 { return n.fail(.response_malformed) }\n', ''},
	Mutant{'the mandatory 24 Mb/s acknowledgement rate is not added', 'join.v', '\tif 9 < lowest_ofdm { ofdm |= u32(1) << u32(9 - first_ofdm_rate) }\n', ''},
	Mutant{'a later element naming a rate overrides the first', 'join.v', '\t\t\t\tbasic = r & rate_basic_bit != 0\n\t\t\t\tbreak\n', '\t\t\t\tbasic = r & rate_basic_bit != 0\n'},
	Mutant{'a refused join step leaves the card marked as failed', 'join.v', '\tif !n.failure.path_broken() { n.failure = .none }\n', ''},
	Mutant{'a refused time event fails the whole join', 'join.v', '_ = n.join_step(n.protect_session(net)) // 6: advisory, see the header', 'if !n.join_step(n.protect_session(net)) { return false } // 6'},
	Mutant{'a second join is allowed over the first', 'join.v', 'if n.join_active { return n.join_refuse(.join_already_active) }', ''},
	Mutant{'the PHY context is never moved off channel 1', 'join.v', 'fw_ctxt_action_modify, u8(net.channel)))', 'fw_ctxt_action_modify, 1))'},
	Mutant{'configuring the image forgets the earlier join', 'config.v', '\tn.join_active = false\n', ''},
	Mutant{'the binding lists a second MAC it does not have', 'join.v', 'store_word(p, 8 + i * 4, fw_ctxt_invalid)', 'store_word(p, 8 + i * 4, 0)'},
	Mutant{'the time event protects one interval, not two', 'join.v', 'duration := if bi != 0 { bi * 2 } else { u32(1024) }', 'duration := if bi != 0 { bi } else { u32(1024) }'},
	Mutant{'the time event status is read from the wrong word', 'join.v', 'n.join.te_status = n.frame_word(r, 0)', 'n.join.te_status = n.frame_word(r, 8)'},
	Mutant{'a channel outside 1 to 14 is joined', 'join.v', 'if net.channel < 1 || net.channel > 14 || !mac_plausible(net.bssid) {', 'if !mac_plausible(net.bssid) {'},
	Mutant{'a join is accepted while a scan runs', 'join.v', 'if (n.stage != .configured && n.stage != .scanned) || n.scan.active {', 'if (n.stage != .configured && n.stage != .scanned) {'},
	Mutant{'the access point station is given the auxiliary station\'s id', 'join.v', 'p[16] = bss_sta_id', 'p[16] = 1'},
	Mutant{'a station queue gets the FIFO of its number, not of its access category', 'join.v', 'tid_non_qos, edca_fifo[ac]) { return false }', 'tid_non_qos, u8(ac)) { return false }'},
	Mutant{'a station queue is enabled for the auxiliary station', 'join.v', 'n.enable_tx_queue(bss_sta_id, dqa_min_mgmt_queue', 'n.enable_tx_queue(aux_sta_id, dqa_min_mgmt_queue'},
	Mutant{'only the first station queue is enabled', 'join.v', 'for ac in 0 .. 4 {\n\t\tif !n.enable_tx_queue', 'for ac in 0 .. 1 {\n\t\tif !n.enable_tx_queue'},
	Mutant{'a station queue is enabled without first setting its write pointer', 'config.v', '\tn.wr(hbus_targ_wrptr, (queue << 8) | 0)\n', '\tn.wr(hbus_targ_wrptr, (aux_queue_dqa << 8) | 0)\n'},
	Mutant{'the first buffer of a frame is not sixteen bytes (tx)', 'regs.v', 'const tx_tb0_bytes = 16', 'const tx_tb0_bytes = 20'},
	Mutant{'the scratch pointer leaves the frame\'s own command (tx)', 'tx.v', 'buf_bus + u64(tx_cmd_header_bytes) + 8', 'buf_bus + 8'},
	Mutant{'the scheduler count leaves out the CRC (tx)', 'tx.v', 'mut length := frame_len + tx_crc_size + tx_delimiter_size', 'mut length := frame_len + tx_delimiter_size'},
	Mutant{'the duplicate scheduler entry is not written (tx)', 'tx.v', '\tif idx < 64 { store_half(table, (u32(256) + idx) * 2, val) }\n', ''},
	Mutant{'a padded header is not flagged as padded (tx)', 'tx.v', '\t\tflags |= tx_cmd_flg_mh_pad\n', ''},
	Mutant{'a group frame asks for an acknowledgement (tx)', 'tx.v', 'if !multicast { flags |= tx_cmd_flg_ack }', 'flags |= tx_cmd_flg_ack'},
	Mutant{'a slot still waiting for its answer is overwritten (tx)', 'tx.v', 'if n.tx_busy & (u32(1) << slot) != 0 {', 'if false {'},
	Mutant{'an answer from another queue completes the frame (tx)', 'tx.v', 'if u32(qid & 0x7f) != dqa_min_mgmt_queue || plen < tx_resp_bytes || unsafe { payload[0] } != 1 {', 'if plen < tx_resp_bytes || unsafe { payload[0] } != 1 {'},
	Mutant{'an answer claiming two frames completes the frame (tx)', 'tx.v', 'if u32(qid & 0x7f) != dqa_min_mgmt_queue || plen < tx_resp_bytes || unsafe { payload[0] } != 1 {', 'if u32(qid & 0x7f) != dqa_min_mgmt_queue || plen < tx_resp_bytes {'},
	Mutant{'an answered slot is never freed (tx)', 'tx.v', '\tn.tx_busy &= ~(u32(1) << slot)\n', ''},
	Mutant{'every status counts as success (tx)', 'tx.v', 'return if n.tx.last_status & tx_status_mask == tx_status_success { TxOutcome.acked } else { TxOutcome.failed }', 'return TxOutcome.acked'},
	Mutant{'a CCK rate is sent without the CCK flag (tx)', 'tx.v', 'if ridx < first_ofdm_rate { flags |= rate_mcs_cck_msk }', ''},
	Mutant{'an association request gets the plain management timeout (tx)', 'tx.v', 'store_half(cmd, 52, if kind == .association { tx_pm_timeout_assoc } else { tx_pm_timeout_mgmt })', 'store_half(cmd, 52, tx_pm_timeout_mgmt)'},
	Mutant{'the status is read from the wrong place (tx)', 'tx.v', 'u32(load_half(payload, tx_resp_status_offset))', 'u32(load_half(payload, tx_resp_status_offset + 2))'},
	Mutant{'a time event notification is dropped (tx)', 'cmd.v', '\t\t\tn.take_time_event(payload, plen)\n', ''},
	Mutant{'a data frame carries the management TID (tx)', 'tx.v', 'cmd[51] = tid_non_qos', 'cmd[51] = tx_tid_mgmt'},
	Mutant{'the frame is sent at no rate (tx)', 'tx.v', 'store_word(cmd, 12, n.tx_rate_n_flags)', 'store_word(cmd, 12, 0)'},
	Mutant{'a timed-out frame frees its slot (tx)', 'tx.v', 'n.tx.timed_out++\n\t\treturn .timed_out', 'n.tx.timed_out++\n\t\tn.tx_busy &= ~(u32(1) << ((n.tx_cur - 1) & u32(tx_frame_slots - 1)))\n\t\treturn .timed_out'},
	Mutant{'transmit answers are treated as command answers (tx)', 'cmd.v', 'notif_tx_resp {\n\t\t\t// The answer', '0x7f {\n\t\t\t// The answer'},
	Mutant{'the request does not say it is a station of an infrastructure network (assoc)', 'connect.v', 'store_half(out, 24, cap_ess | (net.capabilities & cap_privacy))', 'store_half(out, 24, net.capabilities & cap_privacy)'},
	Mutant{'the request claims every capability the beacon advertised (assoc)', 'connect.v', 'store_half(out, 24, cap_ess | (net.capabilities & cap_privacy))', 'store_half(out, 24, net.capabilities)'},
	Mutant{'the authentication request has the answer\'s sequence number (assoc)', 'connect.v', 'store_half(out, 26, auth_seq_request)', 'store_half(out, 26, auth_seq_answer)'},
	Mutant{'the third address is the station\'s own (assoc)', 'connect.v', 'b[16 + i] = bssid[i]', 'b[16 + i] = mac[i]'},
	Mutant{'the rate elements come in the wrong order (assoc)', 'connect.v', 'for id in [u8(1), 50]! {', 'for id in [u8(50), 1]! {'},
	Mutant{'a refused authentication goes on to association (assoc)', 'connect.v', 'if n.assoc.auth_status != 0 { return n.assoc_end(.auth_rejected) }', ''},
	Mutant{'a refused association counts as associated (assoc)', 'connect.v', 'if n.assoc.assoc_status != 0 { return n.assoc_end(.assoc_rejected) }', ''},
	Mutant{'the top bits of the association id are kept (assoc)', 'connect.v', 'aid := n.assoc.aid_raw & aid_mask', 'aid := n.assoc.aid_raw'},
	Mutant{'association id 0 is accepted (assoc)', 'connect.v', 'if aid == 0 || aid > aid_max {', 'if aid > aid_max {'},
	Mutant{'an association id past the largest is accepted (assoc)', 'connect.v', 'if aid == 0 || aid > aid_max {', 'if aid == 0 {'},
	Mutant{'a damaged answer is read (assoc)', 'connect.v', 'if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {\n\t\tn.assoc.rx_status++', 'if status & rx_mpdu_status_overrun_ok == 0 {\n\t\tn.assoc.rx_status++'},
	Mutant{'an answer for another station is read (assoc)', 'connect.v', '!same_addr(f, 4, n.mac) || ', ''},
	Mutant{'an answer from another access point is read (assoc)', 'connect.v', '!same_addr(f, 10, n.join.bssid) ||\n\t\t!same_addr(f, 16, n.join.bssid)', 'false'},
	Mutant{'an answer of another algorithm is read (assoc)', 'connect.v', 'n.assoc.auth_alg != auth_alg_open || ', ''},
	Mutant{'an answer of another sequence is read (assoc)', 'connect.v', ' || n.assoc.auth_seq != auth_seq_answer', ''},
	Mutant{'a deauthentication is not noticed (assoc)', 'connect.v', 'if kind == fc_deauth || kind == fc_disassoc {', 'if false {'},
	Mutant{'a frame of the wrong kind is read as the answer (assoc)', 'connect.v', 'if kind != n.assoc.waiting {', 'if false {'},
	Mutant{'a request is not sent again (assoc)', 'connect.v', 'const assoc_tries = 3', 'const assoc_tries = 1'},
	Mutant{'an unanswered request does not wait (assoc)', 'connect.v', 'const assoc_wait_ms = 300', 'const assoc_wait_ms = 1'},
	Mutant{'a second exchange is allowed (assoc)', 'connect.v', 'n.assoc.attempted || ', ''},
	Mutant{'another access point than the joined one is allowed (assoc)', 'connect.v', ' || net.bssid != n.join.bssid', ''},
	Mutant{'the joined address is not recorded (assoc)', 'join.v', '\tn.join.bssid = net.bssid\n', ''},
	Mutant{'the association request is sent as a plain management frame (assoc)', 'connect.v', 'mgmt_header_bytes, .association)', 'mgmt_header_bytes, .management)'},
	Mutant{'acknowledged requests are not counted (assoc)', 'connect.v', '		if outcome == .acked { n.assoc.auth_acked++ }\n', ''},
	Mutant{'answers are not read while an exchange waits (assoc)', 'cmd.v', '				n.take_join_mpdu(payload, plen)\n', ''},
	Mutant{'an oversized name is accepted (parse)', 'abi.v', 'if length == 0 || length > 32 { return .invalid, 0, 0 }', 'if length == 0 { return .invalid, 0, 0 }'},
	Mutant{'an empty name is accepted (parse)', 'abi.v', 'if length == 0 || length > 32 { return .invalid, 0, 0 }', 'if length > 32 { return .invalid, 0, 0 }'},
	Mutant{'a control character in the name is accepted (parse)', 'abi.v', 'if ch < 0x20 || ch > 0x7e { return .invalid, 0, 0 }', ''},
	Mutant{'the line end is kept in the name (parse)', 'abi.v', 'for end > 0 && (', 'for false && ('},
	Mutant{'the secured network command is read as the open one (parse)', 'abi.v', '		command = .refusal_test\n', '		command = .open\n'},
	Mutant{'the bare join is read as the plain one (parse)', 'abi.v', '		command = .open_bare\n', '		command = .open\n'},
	Mutant{'the report command takes trailing words (parse)', 'abi.v', 'if end == 6 && text_starts_with(text, end, \'report\') {', 'if text_starts_with(text, end, \'report\') {'},
	Mutant{'a connected card is never reported as connected (parse)', 'abi.v', '	if v.connected { return wlan_state_connected }\n', ''},
	Mutant{'a frame for another station is delivered (data)', 'dataframe.v', 'if !group && !same6(f, 4, mac) { return 0, .not_for_us }', ''},
	Mutant{'a frame from another access point is delivered (data)', 'dataframe.v', 'if !same6(f, 10, bssid) { return 0, .wrong_bss }', ''},
	Mutant{'our own broadcast relayed back is delivered (data)', 'dataframe.v', 'if same6(f, 16, mac) { return 0, .own_source }', ''},
	Mutant{'an encrypted frame is delivered (data)', 'dataframe.v', 'if fc1 & fc1_protected != 0 { return 0, .protected }', ''},
	Mutant{'a fragment is delivered (data)', 'dataframe.v', 'if fc1 & fc1_more_fragments != 0 || unsafe { f[22] } & 0x0f != 0 { return 0, .fragment }', ''},
	Mutant{'an aggregate is delivered (data)', 'dataframe.v', 'if unsafe { f[24] } & qos_amsdu_present != 0 { return 0, .amsdu }', ''},
	Mutant{'a frame without the Ethernet encapsulation is delivered (data)', 'dataframe.v', 'if unsafe { f[hdr] } != 0xaa || ', 'if '},
	Mutant{'the QoS control field is read as payload (data)', 'dataframe.v', '		hdr += 2\n', ''},
	Mutant{'a frame sent to the access point is delivered as received (data)', 'dataframe.v', 'if fc1 & (fc1_to_ds | fc1_from_ds) != fc1_from_ds { return 0, .wrong_direction }', 'if fc1 & fc1_from_ds == 0 { return 0, .wrong_direction }'},
	Mutant{'the Ethernet destination is the sender (data)', 'dataframe.v', '	copy6(out, 0, f, 4)\n', '	copy6(out, 0, f, 16)\n'},
	Mutant{'a sent frame names the access point as its destination (data)', 'dataframe.v', 'out[16 + i] = eth[i] // the destination', 'out[16 + i] = bssid[i] // the destination'},
	Mutant{'a sent frame is not marked as going to the access point (data)', 'dataframe.v', '\t\tout[0] = fc0_data\n\t\tout[1] = fc1_to_ds', '\t\tout[0] = fc0_data\n\t\tout[1] = 0'},
	Mutant{'a frame with another source address is sent (data)', 'dataframe.v', 'if !same6(eth, 6, mac) { return 0, .wrong_source }', ''},
	Mutant{'an oversized Ethernet frame is sent (data)', 'dataframe.v', 'total := u32(dot11_data_header) + llc_snap_bytes + payload\n	if total > out_max { return 0, .oversize }', 'total := u32(dot11_data_header) + llc_snap_bytes + payload'},
	Mutant{'the Ethernet type is not carried (data)', 'dataframe.v', 'out[30] = eth[12]', 'out[30] = 0x08'},
	Mutant{'the MAC context is not marked associated (post)', 'post.v', 'store_word(p, at, 1) // is_assoc', 'store_word(p, at, 0) // is_assoc'},
	Mutant{'the MAC context carries no association id (post)', 'post.v', 'store_word(p, at + 36, u32(aid))', 'store_word(p, at + 36, 0)'},
	Mutant{'the time to the next DTIM is not counted (post)', 'post.v', 'dtim_off := u32(b.dtim_count) * u32(b.interval) * time_unit_us', 'dtim_off := u32(0)'},
	Mutant{'the keep-alive may be under its minimum (post)', 'post.v', '	if ms < mac_power_keep_alive_min_s * 1000 { ms = mac_power_keep_alive_min_s * 1000 }\n', ''},
	Mutant{'the multicast filter passes nothing (post)', 'post.v', 'b[3] = 1 // pass_all', ''},
	Mutant{'a refused step leaves the card marked as failed (post)', 'post.v', '	if !n.failure.path_broken() { n.failure = .none }\n', ''},
	Mutant{'the association is finished without an exchange having been tried (post)', 'post.v', 'if !n.join.complete || !n.assoc.attempted || ', 'if !n.join.complete || '},
	Mutant{'the association is finished twice (post)', 'post.v', ' || n.data.up ||', ' ||'},
	Mutant{'a beacon is not waited for (post)', 'post.v', '	if !n.beacon.seen { n.wait_beacon() }\n', ''},
	Mutant{'the quota is sent to a firmware that shares time itself (post)', 'post.v', 'if n.fw_dynamic_quota {', 'if false {'},
	Mutant{'the low-latency quota layout has the short stride (post)', 'post.v', 'stride := if v2 { u32(16) } else { u32(12) }', 'stride := u32(12)'},
	Mutant{'the card is not kept awake for the data path (data)', 'data.v', '	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }\n	n.data.holds_awake = true', '	n.data.holds_awake = true'},
	Mutant{'stopping the data path leaves the card awake (data)', 'data.v', '		if n.locks > 0 { n.nic_unlock() }\n', ''},
	Mutant{'a second stop releases a reference that belongs to someone else (data)', 'data.v', '	if n.data.holds_awake {\n		n.data.holds_awake = false', '	if true {\n		n.data.holds_awake = false'},
	Mutant{'a full ring overwrites the oldest frame (data)', 'data.v', 'if n.data.ring_head - n.data.ring_tail >= u32(eth_ring_slots) {', 'if false {'},
	Mutant{'a retransmission is delivered twice (data)', 'data.v', 'if unsafe { f[1] } & fc1_retry != 0 && n.data.seq_valid && n.data.last_seq == seq {', 'if false {'},
	Mutant{'group frames are checked for retransmission (data)', 'data.v', 'if unsafe { f[4] } & 1 == 0 {', 'if true {'},
	Mutant{'a frame the card flagged as damaged is delivered (data)', 'data.v', 'if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {\n		n.data.rx_status++', 'if false {\n		n.data.rx_status++'},
	Mutant{'a deauthentication meant for another station drops the link (data)', 'data.v', 'if to_us && length >= mgmt_header_bytes + 2 {', 'if length >= mgmt_header_bytes + 2 {'},
	Mutant{'a deauthentication from another access point drops the link (data)', 'data.v', 'if length < mgmt_header_bytes || !same_addr(f, 10, n.join.bssid) || !same_addr(f, 16, n.join.bssid) {', 'if length < mgmt_header_bytes {'},
	Mutant{'a transmit slot is reaped as soon as it is queued (data)', 'data.v', 'now - n.data.sent_ns[slot] > data_reap_ns', 'now - n.data.sent_ns[slot] > 0'},
	Mutant{'a transmit slot is never reaped (data)', 'data.v', '				n.tx_busy &= ~bit\n', ''},
	Mutant{'an idle association is kept alive after the access point dropped us (data)', 'data.v', 'if !n.data.dropped && now > n.data.last_tx_ns', 'if now > n.data.last_tx_ns'},
	Mutant{'the keep-alive is sent every three seconds (data)', 'data.v', 'const data_keepalive_ns = u64(30000000000)', 'const data_keepalive_ns = u64(3000000000)'},
	Mutant{'a frame is sent with the data path down (data)', 'data.v', '	if !n.data.up {\n		n.data.tx_not_up++', '	if false {\n		n.data.tx_not_up++'},
	Mutant{'traffic does not postpone the keep-alive (data)', 'data.v', '\tn.data.tx_queued++\n\tn.data.last_tx_ns = n.now_ns()', '\tn.data.tx_queued++'},
	Mutant{'frames are taken as data while the path is down (data)', 'cmd.v', '} else if n.data.up {\n				n.take_data_mpdu', '} else if true {\n				n.take_data_mpdu'},
	Mutant{'the address warning comes after 2 s, not 20 s (lease)', 'lease.v', 'const lease_warn_ns = u64(20_000_000_000)', 'const lease_warn_ns = u64(2_000_000_000)'},
	Mutant{'the stack is asked on every poll (lease)', 'lease.v', 'const lease_check_ns = u64(500_000_000)', 'const lease_check_ns = u64(0)'},
	Mutant{'the address warning repeats (lease)', 'lease.v', '\t\tw.warned = true\n', ''},
	Mutant{'an answer for an interface never given to the stack counts as a lease (lease)', 'lease.v', '\tif w.state != .waiting { return .nothing }\n', ''},
	Mutant{'a lease is asked for again after it was seen (lease)', 'lease.v', 'return w.state == .waiting && now >= w.next_check_ns', 'return w.state != .not_asked && now >= w.next_check_ns'},
	Mutant{'the delay to the lease is read in microseconds (lease)', 'lease.v', '(w.leased_ns - w.started_ns) / 1_000_000', '(w.leased_ns - w.started_ns) / 1_000'},
	Mutant{'a second join keeps the first one\'s warning (lease)', 'lease.v', '\tw.started_ns = now\n\tw.leased_ns = 0\n\tw.warned = false\n', '\tw.started_ns = now\n\tw.leased_ns = 0\n'},
	Mutant{'taking the interface back leaves it marked leased (lease)', 'lease.v', '\tw.state = .not_asked\n', '\tw.state = .leased\n'},
	Mutant{'a clock reading older than the start fires the warning (lease)', 'lease.v', 'now >= w.started_ns && now - w.started_ns >= lease_warn_ns', 'now - w.started_ns >= lease_warn_ns'},
	Mutant{'a clock reading older than the start wraps the waited time (lease)', 'lease.v', 'if w.state == .not_asked || now < w.started_ns { return 0 }', 'if w.state == .not_asked { return 0 }'},
	Mutant{'a watch never started counts the time since boot as waiting (lease)', 'lease.v', 'if w.state == .not_asked || now < w.started_ns { return 0 }', 'if now < w.started_ns { return 0 }'},
]

fn run_suite(root string, work string, mutate Mutant) (int, string) {
	os.rmdir_all(work) or {}
	os.mkdir_all(work) or { panic(err) }
	for name in os.ls(root + '/kernel/dev/iwm') or { panic(err) } {
		if !name.ends_with('.v') || name.starts_with('platform_') { continue }
		os.cp(root + '/kernel/dev/iwm/' + name, work + '/' + name) or { panic(err) }
	}
	for name in os.ls(root + '/tests/iwm') or { panic(err) } {
		if !name.ends_with('.v') || name == 'run.v' || name == 'mutants.v' { continue }
		os.cp(root + '/tests/iwm/' + name, work + '/' + name) or { panic(err) }
	}
	os.write_file(work + '/v.mod', "Module { name: 'iwm_fixture' }") or { panic(err) }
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
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	work := os.join_path(os.temp_dir(), 'vinix-iwm-mut-${os.getpid()}')
	defer { os.rmdir_all(work) or {} }
	code, out := run_suite(root, work, Mutant{})
	if code != 0 {
		eprintln('BASELINE IS NOT GREEN (exit ${code}); no mutant result would mean anything.\n${out}')
		exit(2)
	}
	if out.count('OK ') < 4 {
		eprintln('BASELINE ran fewer than 4 test files; refusing to report.\n${out}')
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
		} else if o.contains('V panic: fixed array index out of range') {
			// The bug is an overflow the guard exists to stop, and the suite's own
			// bounds check noticed it. Counts as killed, but is labelled: a kernel
			// built without bounds checks would not have noticed.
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
