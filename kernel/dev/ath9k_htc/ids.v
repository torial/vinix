// SPDX-License-Identifier: ISC
// Wire constants of the Atheros AR9271 USB Wi-Fi stick, as the Linux ath9k_htc driver (v6.6,
// drivers/net/wireless/ath/ath9k/{hif_usb.h,htc_hst.h,htc_hst.c,wmi.h,htc_drv_init.c}) uses them.
// Written from reading that source, not from a device: every value names the file it comes from,
// and tests/ath9k_htc checks the numbers against a copy of that source when ATH9K_SRC points at one.
// Nothing here has been seen on hardware yet.
//
// This module is pure: no kernel imports, no heap. It is not imported by the kernel yet.
module ath9k_htc

// ---- USB identity and transport (hif_usb.h) ----

pub const usb_vendor_atheros = u16(0x0cf3)
pub const usb_product_ar9271 = u16(0x9271) // the stick as it enumerates before the firmware runs

pub const fw_load_address = u32(0x501000) // AR9271_FIRMWARE
pub const fw_text_address = u32(0x903000) // AR9271_FIRMWARE_TEXT
pub const fw_download_request = u8(0x30) // FIRMWARE_DOWNLOAD
pub const fw_download_complete_request = u8(0x31) // FIRMWARE_DOWNLOAD_COMP
pub const fw_chunk_bytes = 4096 // the kzalloc(4096) buffer in ath9k_hif_usb_download_fw

// Stream framing on the bulk pipes: u16 length and u16 tag, both little-endian (hif_usb.c).
pub const rx_stream_tag = u16(0x4e00) // ATH_USB_RX_STREAM_MODE_TAG
pub const tx_stream_tag = u16(0x697e) // ATH_USB_TX_STREAM_MODE_TAG
pub const stream_header_bytes = 4
pub const rx_buf_bytes = 16384 // MAX_RX_BUF_SIZE: one bulk-in transfer
pub const rx_packets_per_transfer_max = 10 // MAX_PKT_NUM_IN_TRANSFER
pub const rx_packet_bytes_max = 2 * rx_buf_bytes // the pkt_len check in ath9k_hif_usb_rx_stream
pub const tx_aggregate_max = 20 // MAX_TX_AGGR_NUM

// Endpoint numbers (USB_*_PIPE).
pub const pipe_wlan_tx = 1 // bulk out
pub const pipe_wlan_rx = 2 // bulk in
pub const pipe_reg_in = 3 // interrupt in, 64-byte transfers (MAX_REG_IN_BUF_SIZE)
pub const pipe_reg_out = 4 // interrupt out
pub const reg_in_bytes = 64

// ---- HTC (htc_hst.h) ----

pub const htc_frame_header_bytes = 8 // struct htc_frame_hdr
pub const htc_endpoint_max = 22 // ENDPOINT_MAX
pub const htc_control_message_max = 255 // HTC_MAX_CONTROL_MESSAGE_LENGTH
pub const htc_flags_recv_trailer = u8(1 << 1) // HTC_FLAGS_RECV_TRAILER
pub const htc_watchdog_pattern = u32(0x00C60000) // read as big-endian before a trailer (ath9k_htc_rx_msg)
pub const htc_panic_epid = u8(0x99) // a frame with this endpoint id is a firmware panic report

// htc_msg_id
pub const htc_msg_ready = u16(1)
pub const htc_msg_connect_service = u16(2)
pub const htc_msg_connect_service_response = u16(3)
pub const htc_msg_setup_complete = u16(4)
pub const htc_msg_config_pipe = u16(5)
pub const htc_msg_config_pipe_response = u16(6)

// Message sizes (the packed structs).
pub const htc_ready_msg_bytes = 8
pub const htc_config_pipe_msg_bytes = 4
pub const htc_conn_svc_msg_bytes = 10 // msg_id, service_id, con_flags (u16 each), dl_pipeid, ul_pipeid, svc_meta_len, pad (u8 each)
pub const htc_conn_svc_rsp_bytes = 10
pub const htc_comp_msg_bytes = 2

// Connect-service response status (HTC_SERVICE_*).
pub const htc_service_success = u8(0)
pub const htc_service_not_found = u8(1)
pub const htc_service_failed = u8(2)
pub const htc_service_no_resources = u8(3)
pub const htc_service_no_more_ep = u8(4)

// Service ids: MAKE_SERVICE_ID(group, index) = group << 8 | index, WMI group 1.
pub const svc_wmi_control = u16(0x0100)
pub const svc_wmi_beacon = u16(0x0101)
pub const svc_wmi_cab = u16(0x0102)
pub const svc_wmi_uapsd = u16(0x0103)
pub const svc_wmi_mgmt = u16(0x0104)
pub const svc_wmi_data_vo = u16(0x0105)
pub const svc_wmi_data_vi = u16(0x0106)
pub const svc_wmi_data_be = u16(0x0107)
pub const svc_wmi_data_bk = u16(0x0108)

// Credits the host offers in HTC_MSG_CONFIG_PIPE_ID: 33 for the AR9271, 45 for the AR7010 family
// (htc_drv_init.c, ath9k_init_htc_services). Only the AR9271 is supported here.
pub const htc_credits_ar9271 = 33

// ---- WMI (wmi.h) ----

pub const wmi_header_bytes = 4 // struct wmi_cmd_hdr: command_id, seq_no, both big-endian
pub const wmi_event_flag = u16(0x1000) // ath9k_wmi_ctrl_rx: ids with this bit are events, not answers

// wmi_cmd_id
pub const wmi_echo = u16(0x01)
pub const wmi_access_memory = u16(0x02)
pub const wmi_get_fw_version = u16(0x03)
pub const wmi_disable_intr = u16(0x04)
pub const wmi_enable_intr = u16(0x05)
pub const wmi_ath_init = u16(0x06)
pub const wmi_abort_txq = u16(0x07)
pub const wmi_stop_tx_dma = u16(0x08)
pub const wmi_abort_tx_dma = u16(0x09)
pub const wmi_drain_txq = u16(0x0a)
pub const wmi_drain_txq_all = u16(0x0b)
pub const wmi_start_recv = u16(0x0c)
pub const wmi_stop_recv = u16(0x0d)
pub const wmi_flush_recv = u16(0x0e)
pub const wmi_set_mode = u16(0x0f)
pub const wmi_node_create = u16(0x10)
pub const wmi_node_remove = u16(0x11)
pub const wmi_vap_remove = u16(0x12)
pub const wmi_vap_create = u16(0x13)
pub const wmi_reg_read = u16(0x14)
pub const wmi_reg_write = u16(0x15)
pub const wmi_rc_state_change = u16(0x16)
pub const wmi_rc_rate_update = u16(0x17)
pub const wmi_target_ic_update = u16(0x18)
pub const wmi_tx_aggr_enable = u16(0x19)
pub const wmi_tgt_detach = u16(0x1a)
pub const wmi_node_update = u16(0x1b)
pub const wmi_int_stats = u16(0x1c)
pub const wmi_tx_stats = u16(0x1d)
pub const wmi_rx_stats = u16(0x1e)
pub const wmi_bitrate_mask = u16(0x1f)
pub const wmi_reg_rmw = u16(0x20)

// wmi_event_id
pub const wmi_evt_tgt_rdy = u16(0x1001)
pub const wmi_evt_swba = u16(0x1002)
pub const wmi_evt_fatal = u16(0x1003)
pub const wmi_evt_txto = u16(0x1004)
pub const wmi_evt_bmiss = u16(0x1005)
pub const wmi_evt_delba = u16(0x1006)
pub const wmi_evt_txstatus = u16(0x1007)

pub const wmi_multi_write_max = 62 // MAX_CMD_NUMBER
pub const wmi_multi_rmw_max = 15 // MAX_RMW_CMD_NUMBER
