// SPDX-License-Identifier: ISC
module ath9k_htc

import os
import strconv

// Every constant in ids.v is a transcription. When ATH9K_SRC names a directory holding the Linux
// 6.6 files, each one is compared with the source text, so a typo cannot survive. This compares
// the transcription with the source; it does not compare the source with a device.

// Parse `enum <name> { A = 1, B, C }` into name -> value (an `= x` resets the counter).
fn parse_enum(text string, name string) map[string]u32 {
	mut out := map[string]u32{}
	start := text.index('enum ${name}') or { return out }
	open := text.index_after('{', start) or { return out }
	close := text.index_after('}', open) or { return out }
	mut body := text[open + 1..close]
	for { // drop /* ... */ comments
		a := body.index('/*') or { break }
		b := body.index_after('*/', a) or { break }
		body = body[..a] + body[b + 2..]
	}
	mut next := u32(0)
	for item in body.split(',') {
		t := item.trim_space()
		if t == '' { continue }
		if t.contains('=') {
			parts := t.split('=')
			next = u32(strconv.parse_uint(parts[1].trim_space(), 0, 64) or { panic('cannot parse ${t}') })
			out[parts[0].trim_space()] = next
		} else {
			out[t] = next
		}
		next++
	}
	return out
}

// `#define NAME 0x1234` or `#define NAME 4096` lines.
fn parse_defines(text string) map[string]u32 {
	mut out := map[string]u32{}
	for line in text.split('\n') {
		t := line.trim_space()
		if !t.starts_with('#define ') { continue }
		parts := t.fields()
		if parts.len < 3 { continue }
		v := strconv.parse_uint(parts[2], 0, 64) or { continue }
		out[parts[1]] = u32(v)
	}
	return out
}

// `#define WMI_X_SVC MAKE_SERVICE_ID(WMI_SERVICE_GROUP, n)` -> group 1 << 8 | n
fn parse_services(text string) map[string]u32 {
	mut out := map[string]u32{}
	for line in text.split('\n') {
		t := line.trim_space()
		if !t.starts_with('#define WMI_') || !t.contains('MAKE_SERVICE_ID(WMI_SERVICE_GROUP,') { continue }
		parts := t.fields()
		idx := t.all_after('WMI_SERVICE_GROUP,').all_before(')').trim_space()
		out[parts[1]] = u32(0x100) | u32(strconv.parse_uint(idx, 0, 64) or { 0 })
	}
	return out
}

struct Pair {
	name string
	ours u32
}

fn check_all(what string, source map[string]u32, pairs []Pair) {
	for p in pairs {
		got := source[p.name] or { panic('${what}: ${p.name} is not in the source (the checker is looking at the wrong text, or the name moved)') }
		assert got == p.ours
	}
}

fn test_constants_against_the_linux_source() {
	dir := ath9k_src_dir()
	if dir == '' { return } // run.v says so in words
	wmi_h := os.read_file(dir + '/wmi.h') or { panic('cannot read wmi.h') }
	htc_h := os.read_file(dir + '/htc_hst.h') or { panic('cannot read htc_hst.h') }
	hif_h := os.read_file(dir + '/hif_usb.h') or { panic('cannot read hif_usb.h') }
	cmds := parse_enum(wmi_h, 'wmi_cmd_id')
	events := parse_enum(wmi_h, 'wmi_event_id')
	msgs := parse_enum(htc_h, 'htc_msg_id')
	svcs := parse_services(htc_h)
	defs := parse_defines(hif_h)
	defs_w := parse_defines(wmi_h)
	// the expected sizes of the tables: an instrument that read nothing must not pass
	assert cmds.len == 32
	assert events.len == 7
	assert msgs.len == 6
	assert svcs.len == 9
	assert defs.len >= 20

	check_all('wmi_cmd_id', cmds, [
		Pair{'WMI_ECHO_CMDID', wmi_echo},
		Pair{'WMI_ACCESS_MEMORY_CMDID', wmi_access_memory},
		Pair{'WMI_GET_FW_VERSION', wmi_get_fw_version},
		Pair{'WMI_DISABLE_INTR_CMDID', wmi_disable_intr},
		Pair{'WMI_ENABLE_INTR_CMDID', wmi_enable_intr},
		Pair{'WMI_ATH_INIT_CMDID', wmi_ath_init},
		Pair{'WMI_ABORT_TXQ_CMDID', wmi_abort_txq},
		Pair{'WMI_STOP_TX_DMA_CMDID', wmi_stop_tx_dma},
		Pair{'WMI_ABORT_TX_DMA_CMDID', wmi_abort_tx_dma},
		Pair{'WMI_DRAIN_TXQ_CMDID', wmi_drain_txq},
		Pair{'WMI_DRAIN_TXQ_ALL_CMDID', wmi_drain_txq_all},
		Pair{'WMI_START_RECV_CMDID', wmi_start_recv},
		Pair{'WMI_STOP_RECV_CMDID', wmi_stop_recv},
		Pair{'WMI_FLUSH_RECV_CMDID', wmi_flush_recv},
		Pair{'WMI_SET_MODE_CMDID', wmi_set_mode},
		Pair{'WMI_NODE_CREATE_CMDID', wmi_node_create},
		Pair{'WMI_NODE_REMOVE_CMDID', wmi_node_remove},
		Pair{'WMI_VAP_REMOVE_CMDID', wmi_vap_remove},
		Pair{'WMI_VAP_CREATE_CMDID', wmi_vap_create},
		Pair{'WMI_REG_READ_CMDID', wmi_reg_read},
		Pair{'WMI_REG_WRITE_CMDID', wmi_reg_write},
		Pair{'WMI_RC_STATE_CHANGE_CMDID', wmi_rc_state_change},
		Pair{'WMI_RC_RATE_UPDATE_CMDID', wmi_rc_rate_update},
		Pair{'WMI_TARGET_IC_UPDATE_CMDID', wmi_target_ic_update},
		Pair{'WMI_TX_AGGR_ENABLE_CMDID', wmi_tx_aggr_enable},
		Pair{'WMI_TGT_DETACH_CMDID', wmi_tgt_detach},
		Pair{'WMI_NODE_UPDATE_CMDID', wmi_node_update},
		Pair{'WMI_INT_STATS_CMDID', wmi_int_stats},
		Pair{'WMI_TX_STATS_CMDID', wmi_tx_stats},
		Pair{'WMI_RX_STATS_CMDID', wmi_rx_stats},
		Pair{'WMI_BITRATE_MASK_CMDID', wmi_bitrate_mask},
		Pair{'WMI_REG_RMW_CMDID', wmi_reg_rmw},
	])
	check_all('wmi_event_id', events, [
		Pair{'WMI_TGT_RDY_EVENTID', wmi_evt_tgt_rdy},
		Pair{'WMI_SWBA_EVENTID', wmi_evt_swba},
		Pair{'WMI_FATAL_EVENTID', wmi_evt_fatal},
		Pair{'WMI_TXTO_EVENTID', wmi_evt_txto},
		Pair{'WMI_BMISS_EVENTID', wmi_evt_bmiss},
		Pair{'WMI_DELBA_EVENTID', wmi_evt_delba},
		Pair{'WMI_TXSTATUS_EVENTID', wmi_evt_txstatus},
	])
	check_all('htc_msg_id', msgs, [
		Pair{'HTC_MSG_READY_ID', htc_msg_ready},
		Pair{'HTC_MSG_CONNECT_SERVICE_ID', htc_msg_connect_service},
		Pair{'HTC_MSG_CONNECT_SERVICE_RESPONSE_ID', htc_msg_connect_service_response},
		Pair{'HTC_MSG_SETUP_COMPLETE_ID', htc_msg_setup_complete},
		Pair{'HTC_MSG_CONFIG_PIPE_ID', htc_msg_config_pipe},
		Pair{'HTC_MSG_CONFIG_PIPE_RESPONSE_ID', htc_msg_config_pipe_response},
	])
	check_all('services', svcs, [
		Pair{'WMI_CONTROL_SVC', svc_wmi_control},
		Pair{'WMI_BEACON_SVC', svc_wmi_beacon},
		Pair{'WMI_CAB_SVC', svc_wmi_cab},
		Pair{'WMI_UAPSD_SVC', svc_wmi_uapsd},
		Pair{'WMI_MGMT_SVC', svc_wmi_mgmt},
		Pair{'WMI_DATA_VO_SVC', svc_wmi_data_vo},
		Pair{'WMI_DATA_VI_SVC', svc_wmi_data_vi},
		Pair{'WMI_DATA_BE_SVC', svc_wmi_data_be},
		Pair{'WMI_DATA_BK_SVC', svc_wmi_data_bk},
	])
	check_all('hif_usb.h', defs, [
		Pair{'AR9271_FIRMWARE', fw_load_address},
		Pair{'AR9271_FIRMWARE_TEXT', fw_text_address},
		Pair{'FIRMWARE_DOWNLOAD', fw_download_request},
		Pair{'FIRMWARE_DOWNLOAD_COMP', fw_download_complete_request},
		Pair{'ATH_USB_RX_STREAM_MODE_TAG', rx_stream_tag},
		Pair{'ATH_USB_TX_STREAM_MODE_TAG', tx_stream_tag},
		Pair{'MAX_RX_BUF_SIZE', rx_buf_bytes},
		Pair{'MAX_PKT_NUM_IN_TRANSFER', rx_packets_per_transfer_max},
		Pair{'MAX_TX_AGGR_NUM', tx_aggregate_max},
		Pair{'MAX_TX_BUF_SIZE', tx_buf_bytes_max},
		Pair{'USB_WLAN_TX_PIPE', pipe_wlan_tx},
		Pair{'USB_WLAN_RX_PIPE', pipe_wlan_rx},
		Pair{'USB_REG_IN_PIPE', pipe_reg_in},
		Pair{'USB_REG_OUT_PIPE', pipe_reg_out},
		Pair{'MAX_REG_IN_BUF_SIZE', reg_in_bytes},
	])
	check_all('wmi.h', defs_w, [
		Pair{'MAX_CMD_NUMBER', wmi_multi_write_max},
		Pair{'MAX_RMW_CMD_NUMBER', wmi_multi_rmw_max},
	])
	// the stream tag is a 16-bit value, and the two must differ
	assert rx_stream_tag != tx_stream_tag
}

// Size in bytes of a packed struct made of u8 / __be16 / __be32 fields (arrays allowed). 0 if the
// struct is not found or has a field of another type: the caller treats 0 as "the checker is blind".
fn parse_struct_size(text string, name string) int {
	start := text.index('struct ${name} {') or { return 0 }
	open := text.index_after('{', start) or { return 0 }
	close := text.index_after('}', open) or { return 0 }
	mut total := 0
	for field in text[open + 1..close].split(';') {
		f := field.trim_space()
		if f == '' { continue }
		parts := f.fields()
		if parts.len < 2 { return 0 }
		unit := match parts[0] {
			'u8' { 1 }
			'__be16' { 2 }
			'__be32' { 4 }
			else { return 0 }
		}
		mut count := 1
		decl := parts[1]
		if decl.contains('[') {
			count = decl.all_after('[').all_before(']').int()
		}
		total += unit * count
	}
	return total
}

// The wire sizes are sums of field widths, which is exactly where a hand count slips (the first
// version of this module had the connect request two bytes short).
fn test_message_sizes_against_the_linux_structs() {
	dir := ath9k_src_dir()
	if dir == '' { return }
	htc_h := os.read_file(dir + '/htc_hst.h') or { panic('cannot read htc_hst.h') }
	wmi_h := os.read_file(dir + '/wmi.h') or { panic('cannot read wmi.h') }
	assert parse_struct_size(htc_h, 'htc_frame_hdr') == htc_frame_header_bytes
	assert parse_struct_size(htc_h, 'htc_ready_msg') == htc_ready_msg_bytes
	assert parse_struct_size(htc_h, 'htc_config_pipe_msg') == htc_config_pipe_msg_bytes
	assert parse_struct_size(htc_h, 'htc_conn_svc_msg') == htc_conn_svc_msg_bytes
	assert parse_struct_size(htc_h, 'htc_conn_svc_rspmsg') == htc_conn_svc_rsp_bytes
	assert parse_struct_size(htc_h, 'htc_comp_msg') == htc_comp_msg_bytes
	assert parse_struct_size(wmi_h, 'wmi_cmd_hdr') == wmi_header_bytes
	// a struct that is not there, or has a type this parser does not know, reads as 0, never as a match
	assert parse_struct_size(htc_h, 'no_such_struct') == 0
	assert parse_struct_size(htc_h, 'htc_endpoint') == 0 // has u16, pointers, ints
}

// The checker must be able to fail: a wrong value and a missing name must both be seen.
fn test_the_source_checker_can_fail() {
	dir := ath9k_src_dir()
	if dir == '' { return }
	wmi_h := os.read_file(dir + '/wmi.h') or { panic('cannot read wmi.h') }
	cmds := parse_enum(wmi_h, 'wmi_cmd_id')
	assert (cmds['WMI_REG_READ_CMDID'] or { 0 }) == u32(wmi_reg_read) // present, right
	assert (cmds['WMI_REG_READ_CMDID'] or { 0 }) != u32(wmi_reg_write) // a swap would be noticed
	_ := cmds['WMI_NOT_A_REAL_COMMAND'] or { u32(0xdead) }
	assert (cmds['WMI_NOT_A_REAL_COMMAND'] or { u32(0xdead) }) == 0xdead // absent names are absent
	empty := parse_enum('no enums here', 'wmi_cmd_id')
	assert empty.len == 0 // and a parser that finds nothing says so, instead of passing silently
}
