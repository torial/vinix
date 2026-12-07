// SPDX-License-Identifier: ISC
// Register map of Intel's 7000-series Wi-Fi (3160, 7260, 7265). Names and values
// follow OpenBSD's if_iwmreg.h (ISC) with the IWM_ prefix dropped.
module iwm

// Control and status registers, offsets into BAR 0.
const csr_hw_if_config = u32(0x000)
const csr_int_coalescing = u32(0x004)
const csr_int = u32(0x008)
const csr_int_mask = u32(0x00c)
const csr_fh_int_status = u32(0x010)
const csr_reset = u32(0x020)
const csr_gp_cntrl = u32(0x024)
const csr_hw_rev = u32(0x028)
const csr_gio_reg = u32(0x03c)
const csr_ucode_drv_gp1_clr = u32(0x05c)
const csr_mbox_set = u32(0x088)
const csr_mac_shadow_ctrl = u32(0x0a8)
const csr_gio_chicken_bits = u32(0x100)
const csr_dbg_hpet_mem = u32(0x240)
const csr_dbg_link_pwr_mgmt = u32(0x250)

const hbus_base = u32(0x400)
const hbus_targ_mem_raddr = hbus_base + 0x00c
const hbus_targ_mem_waddr = hbus_base + 0x010
const hbus_targ_mem_wdat = hbus_base + 0x018
const hbus_targ_mem_rdat = hbus_base + 0x01c
const hbus_targ_prph_waddr = hbus_base + 0x044
const hbus_targ_prph_raddr = hbus_base + 0x048
const hbus_targ_prph_wdat = hbus_base + 0x04c
const hbus_targ_prph_rdat = hbus_base + 0x050

// CSR_HW_IF_CONFIG
const hw_if_config_mac_si = u32(0x00000100)
const hw_if_config_radio_si = u32(0x00000200)
const hw_if_config_mask_mac_dash = u32(0x00000003)
const hw_if_config_mask_mac_step = u32(0x0000000c)
const hw_if_config_mask_phy_type = u32(0x00000c00)
const hw_if_config_mask_phy_dash = u32(0x00003000)
const hw_if_config_mask_phy_step = u32(0x0000c000)
const hw_if_config_pos_mac_dash = u32(0)
const hw_if_config_pos_mac_step = u32(2)
const hw_if_config_pos_phy_type = u32(10)
const hw_if_config_pos_phy_dash = u32(12)
const hw_if_config_pos_phy_step = u32(14)
const hw_if_config_hap_wake_l1a = u32(0x00080000)
const hw_if_config_nic_ready = u32(0x00400000)
const hw_if_config_prepare = u32(0x08000000)
const hw_if_config_enable_pme = u32(0x10000000)

// CSR_INT bits.
const int_bit_fh_rx = u32(1) << 31
const int_bit_hw_err = u32(1) << 29
const int_bit_rx_periodic = u32(1) << 28
const int_bit_fh_tx = u32(1) << 27
const int_bit_scd = u32(1) << 26
const int_bit_sw_err = u32(1) << 25
const int_bit_rf_kill = u32(1) << 7
const int_bit_sw_rx = u32(1) << 3
const int_bit_wakeup = u32(1) << 1
const int_bit_alive = u32(1) << 0
const int_ini_set_mask = int_bit_fh_rx | int_bit_hw_err | int_bit_fh_tx | int_bit_sw_err | int_bit_rf_kill | int_bit_sw_rx | int_bit_wakeup | int_bit_alive | int_bit_rx_periodic

const fh_int_tx_mask = u32(3) // TX channel 0 and 1
const fh_int_rx_mask = (u32(1) << 30) | (u32(1) << 17) | (u32(1) << 16)

// CSR_RESET
const reset_sw_reset = u32(0x00000080)
const reset_master_disabled = u32(0x00000100)
const reset_stop_master = u32(0x00000200)
const reset_link_pwr_mgmt_disabled = u32(0x80000000)

// CSR_GP_CNTRL
const gp_cntrl_mac_clock_ready = u32(0x00000001)
const gp_cntrl_init_done = u32(0x00000004)
const gp_cntrl_mac_access_req = u32(0x00000008)
const gp_cntrl_going_to_sleep = u32(0x00000010)
const gp_cntrl_mac_access_en = u32(0x00000001)

const gio_reg_l0s_enabled = u32(0x00000002)
const gio_chicken_l1a_no_l0s_rx = u32(0x00800000)
const gio_chicken_dis_l0s_exit_timer = u32(0x20000000)
const dbg_hpet_mem_val = u32(0xffff0000)
const mbox_set_os_alive = u32(0x20)
const ucode_sw_bit_rfkill = u32(0x00000002)
const ucode_drv_gp1_bit_cmd_blocked = u32(0x00000004)

const host_int_timeout_def = u32(0x40)
const host_int_oper_mode = u32(1) << 31
const hw_ready_timeout_us = u32(50)

// Peripheral (indirect) registers.
const apmg_base = u32(0x3000)
const apmg_clk_en = apmg_base + 0x0004
const apmg_clk_dis = apmg_base + 0x0008
const apmg_ps_ctrl = apmg_base + 0x000c
const apmg_pcidev_stt = apmg_base + 0x0010
const apmg_rtc_int_stt = apmg_base + 0x001c
const apmg_clk_dma_clk_rqt = u32(0x00000200)
const apmg_ps_ctrl_early_pwr_off_reset_dis = u32(0x00400000)
const apmg_ps_ctrl_msk_pwr_src = u32(0x03000000)
const apmg_ps_ctrl_pwr_src_vmain = u32(0x00000000)
const apmg_pcidev_stt_l1_act_dis = u32(0x00000800)
const apmg_rtc_int_stt_rfkill = u32(0x10000000)
const osc_clk = u32(0xa04068)
const osc_clk_force_control = u32(0x8)
const lmpm_chick = u32(0xa01ff8)
const lmpm_chick_extended_addr_space = u32(0x01)
const fw_mem_extended_start = u32(0x40000)
const fw_mem_extended_end = u32(0x57fff)

const scd_base = u32(0xa02c00)
const scd_sram_base_addr = scd_base + 0x0
const scd_dram_base_addr = scd_base + 0x8
const scd_txfact = scd_base + 0x10
const scd_chainext_en = scd_base + 0x244
const scd_gp_ctrl = scd_base + 0x1a8
const scd_gp_ctrl_enable_31_queues = u32(1) << 0
const scd_gp_ctrl_auto_active_mode = u32(1) << 18

// Flow handler (DMA engine) registers.
const fh_mem_lower = u32(0x1000)
const fh_kw_mem_addr = fh_mem_lower + 0x97c
const fh_mem_cbbc_0_15_lower = fh_mem_lower + 0x9d0
const fh_mem_cbbc_16_19_lower = fh_mem_lower + 0xbf0
const fh_mem_cbbc_20_31_lower = fh_mem_lower + 0xb20
const fh_mem_rscsr_chnl0 = fh_mem_lower + 0xbc0
const fh_rscsr_chnl0_stts_wptr = fh_mem_rscsr_chnl0
const fh_rscsr_chnl0_rbdcb_base = fh_mem_rscsr_chnl0 + 0x004
const fh_rscsr_chnl0_wptr = fh_mem_rscsr_chnl0 + 0x008
const fh_rscsr_chnl0_rdptr = fh_mem_rscsr_chnl0 + 0x00c
const fh_mem_rcsr_chnl0 = fh_mem_lower + 0xc00
const fh_mem_rcsr_chnl0_config = fh_mem_rcsr_chnl0
const fh_mem_rcsr_chnl0_rbdcb_wptr = fh_mem_rcsr_chnl0 + 0x8
const fh_mem_rcsr_chnl0_flush_rb_req = fh_mem_rcsr_chnl0 + 0x10
const fh_mem_rssr_rx_status = fh_mem_lower + 0xc40 + 0x004
const fh_rssr_chnl0_rx_status_idle = u32(0x01000000)
const fh_rcsr_rx_config_chnl_en_enable = u32(0x80000000)
const fh_rcsr_rx_config_rb_size_4k = u32(0x00000000)
const fh_rcsr_chnl0_rx_ignore_rxf_empty = u32(0x00000004)
const fh_rcsr_chnl0_rx_config_irq_dest_int_host = u32(0x00001000)
const fh_rcsr_rx_config_reg_irq_rbth_pos = u32(4)
const fh_rcsr_rx_config_rbdcb_size_pos = u32(20)
const rx_rb_timeout = u32(0x11)
const rx_queue_size = 256
const rx_queue_size_log = u32(8)
const rbuf_size = u64(4096)

const fh_tfdib_lower = fh_mem_lower + 0x900
const fh_tcsr_lower = fh_mem_lower + 0xd00
const fh_tcsr_chnl_num = 8
const fh_tssr_tx_status = fh_mem_lower + 0xea0 + 0x010
const fh_srvc_chnl = u32(9)
const fh_srvc_lower = fh_mem_lower + 0x9c8
const fh_tx_chicken_bits = fh_mem_lower + 0xe98
const fh_tx_chicken_scd_auto_retry_en = u32(0x00000002)
const fh_mem_tb_max_length = u32(0x20000)
const fh_tcsr_tx_config_dma_chnl_pause = u32(0x00000000)
const fh_tcsr_tx_config_dma_chnl_enable = u32(0x80000000)
const fh_tcsr_tx_config_dma_credit_disable = u32(0x00000000)
const fh_tcsr_tx_config_dma_credit_enable = u32(0x00000008)
const fh_tcsr_tx_config_cirq_host_endtfd = u32(0x00100000)
const fh_tcsr_buf_sts_tfdb_valid = u32(0x00000003)
const fh_tcsr_buf_sts_pos_tb_num = u32(20)
const fh_tcsr_buf_sts_pos_tb_idx = u32(12)
const fh_mem_tfdib_reg1_addr_bitshift = u32(28)

fn fh_tcsr_tx_config(chnl u32) u32 { return fh_tcsr_lower + 0x20 * chnl }

fn fh_tcsr_tx_buf_sts(chnl u32) u32 { return fh_tcsr_lower + 0x20 * chnl + 0x8 }

fn fh_srvc_sram_addr(chnl u32) u32 { return fh_srvc_lower + (chnl - 9) * 4 }

fn fh_tfdib_ctrl0(chnl u32) u32 { return fh_tfdib_lower + 0x8 * chnl }

fn fh_tfdib_ctrl1(chnl u32) u32 { return fh_tfdib_lower + 0x8 * chnl + 0x4 }

fn fh_tssr_tx_status_idle(chnl u32) u32 { return (u32(1) << chnl) << 16 }

fn fh_mem_cbbc_queue(chnl u32) u32 {
	if chnl < 16 { return fh_mem_cbbc_0_15_lower + 4 * chnl }
	if chnl < 20 { return fh_mem_cbbc_16_19_lower + 4 * (chnl - 16) }
	return fh_mem_cbbc_20_31_lower + 4 * (chnl - 20)
}

// Transmit queues. The firmware tells us (capability bit 12, DQA) whether the
// command queue is 0 or 9; the 7260's 17 image uses the older layout.
const cmd_queue_legacy = u32(9)
const cmd_queue_dqa = u32(0)
const tx_ring_count = 256
const tfd_bytes = 128
const tx_fifo_cmd = u32(7)

// The firmware tells the host it is running with this notification.
const notif_alive = u8(0x1)
const alive_status_ok = u16(0xcafe)
const rx_frame_size_mask = u32(0x00003fff)
const rx_frame_invalid = u32(0x55550000)
const rx_frame_align = u32(0x40)

// ---- M2c: host commands, the transmit scheduler, NVM and calibration ----

const hbus_targ_wrptr = hbus_base + 0x060
const gp_cntrl_hw_rf_kill_sw = u32(0x08000000) // set = the radio switch allows transmitting

// Scheduler: per-queue status, read pointers and the context the firmware keeps
// in its own SRAM (reached through the sched_base the alive notification gives).
const scd_aggr_sel = scd_base + 0x248
const scd_en_ctrl = scd_base + 0x254
const scd_context_mem_lower = u32(0x600)
const scd_trans_tbl_mem_upper = u32(0x808)
const scd_queue_stts_pos_txf = u32(0)
const scd_queue_stts_pos_active = u32(3)
const scd_queue_stts_pos_wsl = u32(4)
const scd_queue_stts_pos_scd_act_en = u32(19)
const scd_queue_stts_msk = u32(0x017F0000)
const scd_ctx_reg2_win_size_pos = u32(0)
const scd_ctx_reg2_frame_limit_pos = u32(16)
const frame_limit = u32(64)
const scd_bc_entries = 320 // per queue: 256 slots, then the first 64 again
const scd_bc_bytes_per_queue = 640
const max_queues = 31
const tx_crc_size = u32(4)
const tx_delimiter_size = u32(4)
const ucode_flags_dw_bc_table = u32(1) << 4

fn scd_queue_rdptr(queue u32) u32 { return scd_base + 0x68 + queue * 4 }

fn scd_queue_status_bits(queue u32) u32 { return scd_base + 0x10c + queue * 4 }

fn scd_context_queue_offset(queue u32) u32 { return scd_context_mem_lower + queue * 8 }

// Transmit frame descriptor: 128 bytes, num_tbs at byte 3, then up to 20
// (address-low u32, address-high-and-length u16) buffers of 6 bytes each.
const tfd_num_tbs_offset = 3
const tfd_tb_offset = 4

// Host commands. Each sits in a 4-byte header {code, group/flags, index, queue}
// followed by its payload, in a slot of the command buffer ring.
const cmd_header_bytes = 4
const cmd_slot_bytes = 512
const cmd_flag_failed = u8(0x40)
const rx_origin_firmware = u8(0x80) // set on the queue byte of unsolicited notifications

const cmd_nvm_access = u8(0x88)
const cmd_bt_config = u8(0x9b)
const cmd_tx_ant_config = u8(0x98)
const cmd_phy_config = u8(0x6a)
const notif_error = u8(0x2)
const notif_init_complete = u8(0x4)
const notif_calib_phy_db = u8(0x6b)

const bt_coex_wifi = u32(3)
const bt_coex_high_band_ret = u32(1) << 4

const nvm_section_hw = u16(0)
const nvm_read_bytes = u16(2048)
const nvm_hw_addr_offset = 0x15 * 2 // 7000 family: word 0x15 of the HW section
const nvm_response_header = 8

const fw_phy_cfg_tx_chain_pos = u32(16)
const fw_phy_cfg_tx_chain = u32(0xf) << 16
const capa_dqa = u32(12)

// ---- M3: configuring the REGULAR image and scanning -------------------------------

// Commands. Legacy ones have a 4-byte header; those with a group (DQA's) use the
// wide 8-byte header.
const cmd_add_sta = u8(0x18)
const cmd_phy_context = u8(0x08)
const cmd_scd_queue_cfg = u8(0x1d)
const cmd_scan_request = u8(0x51)
const cmd_scan_abort = u8(0x52)
const cmd_phy_db = u8(0x6c)
const cmd_power_table = u8(0x77)
const cmd_thermal_backoff = u8(0x7e)
const cmd_dqa_enable = u8(0x00)
const group_data_path = u8(5)
const cmd_header_wide_bytes = 8

// Notifications.
const notif_scan_offload_complete = u8(0x6d)
const notif_scan_iter_complete = u8(0xe7)
const notif_rx_phy = u8(0xc0)
const notif_rx_mpdu = u8(0xc1)

// A command larger than its 512-byte slot is built in one of a few 4 KiB buffers
// and described by the same single buffer pointer. Four of them mean a command
// the card answers late is not overwritten by the next large one.
const large_cmd_buffers = 4
const large_cmd_bytes = 4096
const cmd_total_max = 4095 // the descriptor's length field is 12 bits

// The auxiliary queue (scan frames) and station, in the DQA layout.
const aux_queue_dqa = u32(1)
const aux_sta_id = u8(1)
const mac_index_aux = u32(4)
const tx_fifo_mcast = u8(5)
const max_tid_count = u8(8)
const add_sta_success = u32(1)
const add_sta_status_mask = u32(0xff)
const add_sta_cmd_bytes = 44 // ADD_STA_CMD_API_S_VER_7: this firmware has no STA_TYPE API
const fw_ctxt_action_add = u32(1)
const num_phy_ctx = 3
const phy_band_24 = u8(1)
const phy_context_cmd_bytes = 36
const device_power_save_enable = u16(1)

// The firmware's error log (iwl_error_event_table): valid, error id, then
// diagnostic words; word 23 is the header of the last host command it saw. Read
// from the table address the alive notification gave, after a firmware error.
const fw_err_words = 24

// PHY database: what the INIT image computes and the REGULAR image wants back.
const phy_db_cfg = u16(1)
const phy_db_calib_nch = u16(2)
const phy_db_calib_papd = u16(4)
const phy_db_calib_txp = u16(5)
const phy_db_max_type = u16(6)
const phy_db_papd_groups = 9
const phy_db_txp_groups = 9
// The most one section can be: a notification must fit one 4 KiB receive buffer
// (8 bytes of frame header, 4 of section header), and the command that sends it
// back must fit a 4095-byte transmit buffer (4 bytes of command header, 4 of
// section header). Hardware run 4 showed the old 1024-byte guess was wrong: the
// INIT image's calibration sections are larger, five were dropped, and an empty
// one was replayed to the REGULAR image, which then raised a firmware error.
const phy_db_entry_bytes = 4084

// NVM: the SW section carries the SKU (which bands are enabled) and per-channel
// flags; word offsets from OpenBSD's IWM_NVM_* for the 7000 family.
const nvm_section_sw = u16(1)
const nvm_sw_version_word = 0
const nvm_sw_radio_cfg_word = 1
const nvm_sw_sku_word = 2
const nvm_sw_channels_byte = 0x40 // word 0x20
const nvm_channel_count = 39
const nvm_num_2ghz_channels = 14
const nvm_sku_band_24ghz = u16(1) << 0
const nvm_sku_band_52ghz = u16(1) << 1
const nvm_channel_valid = u16(1) << 0
const nvm_channel_active = u16(1) << 3 // clear = passive only
const nvm_channel_radar = u16(1) << 4

// Channel numbers in the order the NVM lists their flags (a function, not a
// table, so nothing is allocated): 1-14, 36-64, 100-144, 149-165.
fn nvm_channel_number(index int) u8 {
	if index < 14 { return u8(index + 1) }
	if index < 22 { return u8(36 + 4 * (index - 14)) }
	if index < 34 { return u8(100 + 4 * (index - 22)) }
	return u8(149 + 4 * (index - 34))
}

// Scan: LMAC_SCAN request layout (SCAN_REQUEST_CMD_API_S_VER_1 with fixed part
// VER_7), all little endian.
const scan_probe_option_max = 20
// Sizes from the reference headers (OpenBSD if_iwmreg.h, Linux iwlwifi fw/api/scan.h):
// iwm_scan_req_lmac is 764 bytes before its data[], each iwm_scan_channel_cfg_lmac is 12,
// iwm_scan_probe_req_v1 is 528, and the request holds one channel entry for every channel
// the firmware says it can scan (the N_SCAN_CHANNELS TLV, at most 52) before the probe request.
const scan_req_fixed_bytes = 764
const scan_slots_max = 52
const scan_channel_cfg_bytes = 12 // {flags u32, channel_num u16, iter_count u16, iter_interval u32}
const scan_probe_req_bytes = 528 // 4 segment descriptors (16 bytes) + 512 of frame
const scan_probe_buf_bytes = 512
const scan_flag_pass_all = u32(1) << 0
const scan_flag_passive = u32(1) << 1
const scan_flag_iter_complete = u32(1) << 3
const scan_flag_extended_dwell = u32(1) << 7
const scan_channel_partial = u32(1) << 28
const scan_priority_high = u32(2)
const mac_filter_accept_grp = u32(1) << 2
const mac_filter_in_beacon = u32(1) << 6
const tx_cmd_flg_bt_dis = u32(1) << 12
const tx_cmd_flg_seq_ctl = u32(1) << 13
const rate_6m_plcp = u32(13)
const rate_mcs_ant_pos = u32(14)
const phy_rx_chain_driver_force_pos = u32(0)
const phy_rx_chain_valid_pos = u32(1)
const phy_rx_chain_force_sel_pos = u32(4)
const phy_rx_chain_force_mimo_sel_pos = u32(7)
const phy_rx_chain_cnt_pos = u32(10)
const phy_rx_chain_mimo_cnt_pos = u32(12)
const fw_phy_cfg_rx_chain_pos = u32(20)
const fw_phy_cfg_rx_chain = u32(0xf) << 20

// Receive: PHY info (68 bytes) precedes each MPDU; the MPDU is a 4-byte length
// header, the frame, then a 32-bit status.
const rx_phy_info_bytes = 68
const rx_phy_channel_offset = 22
const rx_phy_flags_offset = 20
const rx_phy_energy_offset = 28 // non_cfg_phy[1]
const rx_mpdu_header_bytes = 4
const rx_mpdu_status_crc_ok = u32(1) << 0
const rx_mpdu_status_overrun_ok = u32(1) << 1
const rx_phy_band_24 = u16(1) << 0
const mgmt_header_bytes = 24
const mgmt_fixed_bytes = 12 // timestamp 8, interval 2, capability 2

const scan_networks_max = 32
const chan_slots = 15 // histogram slots: channel 1..14, and slot 0 for any other number
const scan_deadline_ms = 15000

// ---- Transmit queues for a station (M4) -------------------------------------------
// The reference driver (OpenBSD iwm) uses one queue per access category in the DQA
// layout, queues 5 to 8, and management frames use the first (best effort). It sends no
// SCD_QUEUE_CFG for them: every ring's base is written before the firmware starts, and the
// station entry's tfd_queue_msk names the queues.
const dqa_min_mgmt_queue = u32(5)
const tx_data_queues = 4
// Frames in flight on a station queue. The hardware ring is 256 entries and wraps there;
// the host keeps at most this many on the air at once, so a slot is the index modulo this.
const tx_frame_slots = 32
// One slot: the command header, the TX command and a frame (an 802.11 header, LLC/SNAP and an
// Ethernet payload of up to 1500 bytes) with room to spare.
const tx_slot_bytes = 2048

// ---- Joining a network: the contexts the firmware needs (M4) ------------------------
// Layouts are the reference driver's (OpenBSD if_iwmreg.h), all little-endian and packed.
// The driver names them here once; join.v builds the bytes and the tests read them back at
// offsets typed from the reference, not from these constants.
const cmd_mac_context = u8(0x28)
const cmd_time_event = u8(0x29)
const cmd_binding = u8(0x2b)
const mac_context_cmd_bytes = 148 // 100 bytes of common fields, then a 48-byte station union
const binding_cmd_bytes = 24 // v1: this image reports binding v1 and lacks BINDING_CDB_SUPPORT
const time_event_cmd_bytes = 36
const time_event_answer_bytes = 16
const fw_ctxt_action_modify = u32(2)
const fw_ctxt_invalid = u32(0xffffffff)
// The one BSS this driver ever joins: MAC context 0, station 0, PHY context 0, colour 0
// everywhere. The auxiliary station keeps id 1 and MAC index 4.
const bss_mac_index = u32(0)
const bss_sta_id = u8(0)
const bss_phy_context = u32(0)
const fw_mac_type_bss_sta = u32(5)
const sta_flg_fat_en_msk = u32(3) << 26
const sta_flg_mimo_en_msk = u32(3) << 28
const te_bss_sta_aggressive_assoc = u32(0)
const te_notif_host_event_start = u16(1) << 0
const te_notif_host_event_end = u16(1) << 1
const te_start_immediately = u16(1) << 11
const max_macs_in_binding = 3
const tid_non_qos = u8(0) // the TID the reference gives a station queue that carries no QoS traffic
// The four EDCA access categories in the order the reference lists them (best effort,
// background, video, voice) and the transmit FIFO each one feeds.
const tx_fifo_bk = u8(0)
const tx_fifo_be = u8(1)
const tx_fifo_vi = u8(2)
const tx_fifo_vo = u8(3)
// The rate table's legacy entries by the reference's index, in units of 500 kb/s; zero marks
// a slot the reference uses for an HT rate.
const legacy_rate_by_index = [u8(2), 4, 11, 22, 12, 18, 24, 0, 36, 48, 0, 72, 0, 96, 0, 108]!
const first_ofdm_rate = 4
const last_legacy_rate = 15
const rate_basic_bit = u8(0x80)

// ---- After the association (M4, data path) ---------------------------------------------
// What the reference's iwm_run sends once the access point has given an association id: the MAC
// context again with the id and the beacon timing, the multicast filter, the MAC power table
// and the time quota. The layouts are the reference's (OpenBSD if_iwmreg.h).
const cmd_time_quota = u8(0x2c)
const cmd_mac_power_table = u8(0xa9)
const cmd_mcast_filter = u8(0xd0)
const tlv_api_quota_low_latency = u32(38)
const tlv_capa_dynamic_quota = u32(44)
const mac_station_block = 100 // where the station union starts inside the MAC context command
const mac_power_cmd_bytes = 40
const mac_power_keep_alive_min_s = u32(25) // IWM_POWER_KEEP_ALIVE_PERIOD_SEC
const mcast_filter_cmd_bytes = 12
const time_quota_v1_bytes = 48 // four bindings of {id_and_color, quota, max_duration}
const time_quota_v2_bytes = 64 // and a low-latency word each
const time_quota_max = u32(128) // IWM_MAX_QUOTA: fragments in the firmware's scheduling session
const time_unit_us = u32(1024) // one 802.11 time unit
const fc_beacon = u16(0x0080)

// ---- Transmitting a frame (M4) --------------------------------------------------------
// TX command layout (OpenBSD iwm_tx_cmd, API v6, 56 bytes): len 0, offload_assist 2, tx_flags 4,
// scratch 8, rate_n_flags 12, sta_id 16, sec_ctl 17, initial_rate_index 18, key 20, life_time 40,
// dram_lsb_ptr 44, dram_msb_ptr 48, rts_retry_limit 49, data_retry_limit 50, tid_tspec 51,
// pm_frame_timeout 52. In the queue slot it follows the 4-byte command header and is followed by
// the 802.11 header (padded to a multiple of 4), then the payload.
const cmd_tx = u8(0x1c) // the TX command, and the code its response carries
const notif_tx_resp = u8(0x1c)
const notif_time_event = u8(0x2a)
const tx_cmd_bytes = 56
const tx_cmd_header_bytes = 4
const tx_tb0_bytes = 16 // the first buffer of every frame: the reference's TB0_SIZE
const tx_cmd_flg_ack = u32(1) << 3
const tx_cmd_flg_mh_pad = u32(1) << 20
const tx_offload_pad = u16(1) << 13
const tx_life_time_infinite = u32(0xffffffff)
const tx_rts_retry_limit = u8(3)
const tx_mgmt_retry_limit = u8(3)
const tx_data_retry_limit = u8(7)
const tx_tid_mgmt = u8(8) // IWM_MAX_TID_COUNT: the TID the reference gives a management frame
const tx_pm_timeout_assoc = u16(3)
const tx_pm_timeout_mgmt = u16(2)
const tx_resp_bytes = 44 // frame_count 1: the fixed part, one status, one starting sequence number
const tx_resp_status_offset = 36
const tx_status_mask = u32(0xff)
const tx_status_success = u32(1)
const tx_wait_ms = 100 // how long a frame is given to be answered
const rate_mcs_cck_msk = u32(1) << 9
const rate_mcs_ant_a_msk = u32(1) << 14
const rate_mcs_ant_b_msk = u32(2) << 14
// The rate's PLCP code by the reference's rate index (see legacy_rate_by_index); zero where the
// slot is an HT rate.
const plcp_by_index = [u8(10), 20, 55, 110, 13, 15, 5, 0, 7, 9, 0, 11, 0, 1, 0, 3]!
