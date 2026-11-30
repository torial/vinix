// SPDX-License-Identifier: ISC
module iwm

import os

fn pattern(size int, seed u8) []u8 {
	mut out := []u8{len: size}
	for i in 0 .. size { out[i] = u8(i * 7 + 3) ^ seed }
	return out
}

fn section_payload(devoff u32, data []u8) []u8 {
	mut out := le32_bytes([devoff])
	out << data
	return out
}

// An image shaped like the real 7260 one: three sections per image (two real,
// then the 0xffffcccc CPU separator), a PHY SKU, and the other metadata TLVs.
fn boot_fixture(big int) []u8 {
	mut out := fixture_header(0x11)
	fixture_tlv(mut out, 18, le32_bytes([u32(0x59fb4b7f)]))
	fixture_tlv(mut out, 23, le32_bytes([u32(0x00330018)]))
	fixture_tlv(mut out, 31, le32_bytes([u32(40)]))
	for kind in [u32(20), 19] {
		fixture_tlv(mut out, kind, section_payload(0x800000, pattern(5000, 1)))
		fixture_tlv(mut out, kind, section_payload(0, pattern(150000, 2)))
		// An extra section sits before the separator, where the loader will
		// reach it.
		if big > 0 && kind == 20 {
			fixture_tlv(mut out, kind, section_payload(0x1000, pattern(big, 4)))
		}
		fixture_tlv(mut out, kind, section_payload(0xffffcccc, pattern(32, 3)))
	}
	return out
}

fn boot_firmware(big int) Firmware {
	bytes := boot_fixture(big)
	return parse_firmware(fixture_blob(bytes)) or { panic('fixture image refused') }
}

fn test_boots_the_init_image_to_alive() {
	mut rig := new_rig()
	fw := boot_firmware(0)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.failure == .none && rig.nic.stage == .alive
	assert rig.nic.alive_status == 0xcafe && rig.nic.alive_payload_len == 68
	assert rig.nic.error_table == 0x00800100 && rig.nic.log_table == 0x00800200
	assert rig.nic.sched_base == 0x00a00000 && rig.nic.umac_error_table == 0x00800300
	// 5000 bytes in one chunk, 150000 in two (128 KiB, then the rest); the
	// separator is never written.
	assert rig.nic.sections_loaded == 2 && rig.nic.chunks_loaded == 3
	assert rig.nic.bytes_loaded == 155000
	assert rig.card.loaded.len == 3
	assert rig.card.loaded[0].dst == 0x800000 && rig.card.loaded[0].bytes == pattern(5000, 1)
	assert rig.card.loaded[1].dst == 0 && rig.card.loaded[1].bytes == pattern(150000, 2)[..131072]
	assert rig.card.loaded[2].dst == 131072 && rig.card.loaded[2].bytes == pattern(150000, 2)[131072..]
	for chunk in rig.card.loaded { assert chunk.dst != 0xffffcccc }
	assert rig.card.cpu_released
	// Peripheral registers were only touched with the card held awake.
	assert rig.card.locked_prph == 0
	assert rig.nic.locks == 0
	assert rig.card.regs[csr_gp_cntrl / 4] & gp_cntrl_mac_access_req == 0
}

fn test_the_rings_are_programmed_where_the_memory_is() {
	mut rig := new_rig()
	fw := boot_firmware(0)
	assert rig.nic.boot(&fw, .init)
	r := rig.card.regs
	assert r[fh_rscsr_chnl0_rbdcb_base / 4] == u32(rig.nic.rx_desc.bus >> 8)
	assert r[fh_rscsr_chnl0_stts_wptr / 4] == u32(rig.nic.rx_stat.bus >> 4)
	assert r[fh_kw_mem_addr / 4] == u32(rig.nic.kw.bus >> 4)
	assert r[fh_mem_cbbc_queue(9) / 4] == u32(rig.nic.tx_desc.bus >> 8)
	assert rig.nic.cmd_queue == 9
	// Every receive descriptor points at its own 4 KiB buffer.
	for i in 0 .. rx_queue_size {
		entry := unsafe { *(&u32(rig.nic.rx_desc.virt + u64(i) * 4)) }
		assert u64(entry) << 8 == rig.nic.rx_bufs.bus + u64(i) * 4096
	}
	// Alignment the hardware requires.
	assert rig.nic.rx_desc.bus % 256 == 0 && rig.nic.rx_bufs.bus % 256 == 0
	assert rig.nic.tx_desc.bus % 256 == 0 && rig.nic.rx_stat.bus % 16 == 0
	// The PHY and MAC revision fields come from the firmware's PHY SKU
	// (0x330018) and the card's hardware revision (0x144).
	config := r[csr_hw_if_config / 4]
	assert (config >> hw_if_config_pos_phy_type) & 3 == 0
	assert (config >> hw_if_config_pos_phy_step) & 3 == 2
	assert (config >> hw_if_config_pos_phy_dash) & 3 == 1
	assert (config >> hw_if_config_pos_mac_step) & 3 == 1
	assert config & hw_if_config_mask_mac_dash == 0
	assert r[csr_int_coalescing / 4] & 0xff == host_int_timeout_def
	assert r[csr_int_coalescing / 4] & host_int_oper_mode != 0
}

fn test_all_three_alive_layouts_are_understood() {
	for length in [u32(44), 64, 68] {
		mut rig := new_rig()
		rig.card.alive_len = length
		fw := boot_firmware(0)
		assert rig.nic.boot(&fw, .init)
		assert rig.nic.alive_payload_len == length
		assert rig.nic.sched_base == 0x00a00000 && rig.nic.error_table == 0x00800100
		assert rig.nic.umac_error_table == (if length == 44 { u32(0) } else { u32(0x00800300) })
	}
	mut odd := new_rig()
	odd.card.alive_len = 52 // not a layout the driver knows
	fw := boot_firmware(0)
	assert !odd.nic.boot(&fw, .init)
	assert odd.nic.failure == .alive_timeout
}

fn test_other_notifications_before_alive_are_counted_not_mistaken() {
	mut rig := new_rig()
	rig.card.noise_first = true
	fw := boot_firmware(0)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.notifications == 1 && rig.nic.last_notification == 0x77
}

// Each failure below is a card that stops cooperating at one step. The success
// tests above are the controls: the same rig with no fault boots.
fn test_every_stall_is_reported_with_its_own_reason() {
	fw := boot_firmware(0)
	mut a := new_rig()
	a.card.never_ready = true
	assert !a.nic.boot(&fw, .init)
	assert a.nic.failure == .not_ready && a.nic.stage == .idle

	mut b := new_rig()
	b.card.never_clock = true
	assert !b.nic.boot(&fw, .init)
	assert b.nic.failure == .clock_timeout && b.nic.stage == .hardware_ready

	mut c := new_rig()
	c.card.stall_chunks = true
	assert !c.nic.boot(&fw, .init)
	assert c.nic.failure == .chunk_timeout && c.nic.stage == .nic_initialised
	assert !c.card.cpu_released
	// The registers an engineer needs are captured at the failure.
	assert c.nic.snap_gp & gp_cntrl_init_done != 0

	mut d := new_rig()
	d.card.no_alive = true
	assert !d.nic.boot(&fw, .init)
	assert d.nic.failure == .alive_timeout && d.nic.stage == .cpu_released
	assert d.card.cpu_released

	mut e := new_rig()
	e.card.bad_status = true
	assert !e.nic.boot(&fw, .init)
	assert e.nic.failure == .alive_bad_status && e.nic.alive_status == 0xdead

	mut f := new_rig()
	f.card.raise_sw_error = true
	assert !f.nic.boot(&fw, .init)
	assert f.nic.failure == .hardware_error
	assert f.nic.snap_int & int_bit_sw_err != 0
}

fn test_an_unusable_firmware_never_touches_the_card() {
	mut rig := new_rig()
	empty := Firmware{}
	assert !rig.nic.boot(&empty, .init)
	assert rig.nic.failure == .firmware_unusable
	assert rig.card.writes.len == 0
}

// The attacker: a section larger than the staging buffer. It must be refused
// before the CPU is released, not truncated or sent in pieces.
fn test_a_section_bigger_than_the_staging_buffer_is_refused() {
	fw := boot_firmware(200 * 1024)
	mut rig := new_rig()
	assert !rig.nic.boot(&fw, .init)
	assert rig.nic.failure == .firmware_unusable
	assert !rig.card.cpu_released
	// One just under the limit is accepted and goes in two chunks.
	fits := boot_firmware(190 * 1024)
	mut ok_rig := new_rig()
	assert ok_rig.nic.boot(&fits, .init)
	assert ok_rig.nic.chunks_loaded == 5
}

fn test_a_pool_too_small_is_reported_not_overrun() {
	mut rig := new_rig()
	rig.nic.pool.bytes = 64 * 1024
	fw := boot_firmware(0)
	assert !rig.nic.boot(&fw, .init)
	assert rig.nic.failure == .out_of_memory
	assert !rig.card.cpu_released
}

fn test_stop_device_leaves_the_card_asleep_and_is_repeatable() {
	mut rig := new_rig()
	fw := boot_firmware(0)
	assert rig.nic.boot(&fw, .init)
	rig.nic.stop_device()
	rig.nic.stop_device()
	assert rig.nic.locks == 0 && rig.nic.stage == .idle
	assert rig.card.regs[csr_gp_cntrl / 4] & (gp_cntrl_init_done | gp_cntrl_mac_access_req) == 0
	assert rig.card.regs[csr_int_mask / 4] == 0
	assert rig.card.regs[fh_tcsr_tx_config(3) / 4] == 0
	// A second boot after a stop works.
	assert rig.nic.boot(&fw, .init)
}

fn test_the_pool_hands_out_aligned_nonoverlapping_memory() {
	mut backing := []u8{len: 20000}
	base := (u64(backing.data) + 4095) & ~u64(4095)
	mut p := Pool{ virt: unsafe { &u8(voidptr(base)) }, bus: 0x10000000, bytes: 8192 }
	a := p.carve(100, 256) or { panic('first carve failed') }
	b := p.carve(100, 256) or { panic('second carve failed') }
	assert a.bus % 256 == 0 && b.bus % 256 == 0 && b.bus >= a.bus + 100
	assert p.carve(0, 16) == none
	assert p.carve(16, 3) == none // alignment must be a power of two
	assert p.carve(8192, 16) == none // does not fit
	assert p.carve(0xffffffffffffff00, 16) == none // arithmetic must not wrap
}

fn test_the_real_image_boots_in_the_model() {
	path := os.getenv('VINIX_IWM_UCODE')
	if path == '' { return }
	bytes := os.read_bytes(path) or { panic('cannot read ${path}') }
	fw := parse_firmware(fixture_blob(bytes)) or { panic('real image refused') }
	for image in [ImageType.init, ImageType.regular] {
		mut rig := new_rig()
		assert rig.nic.boot(&fw, image)
		// Two real sections of 81920 and 180224 bytes: 1 + 2 chunks. The
		// 32-byte separator at 0xffffcccc is skipped.
		assert rig.nic.sections_loaded == 2 && rig.nic.chunks_loaded == 3
		assert rig.nic.bytes_loaded == 262144
		assert rig.card.loaded[0].dst == 0x800000 && rig.card.loaded[1].dst == 0
		for chunk in rig.card.loaded { assert chunk.dst != 0xffffcccc }
		eprintln('real image ${image} booted in the model: chunks ${rig.nic.chunks_loaded}, bytes ${rig.nic.bytes_loaded}')
	}
}
