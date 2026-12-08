// SPDX-License-Identifier: ISC
// The card's non-volatile memory, read through the INIT image's NVM_ACCESS
// command: the MAC address (HW section) and, for scanning, the SKU and the
// per-channel flags (SW section). Follows OpenBSD's iwm_nvm_read_chunk,
// iwm_parse_nvm_data and iwm_init_channel_map for the 7000 family.
module iwm

// One NVM_ACCESS read, checked field by field before any of it is believed:
// status, then that the answer is for the section and offset asked, then that
// the length claimed is not more than was asked and is really there. Returns
// the number of data bytes, which start at resp + nvm_response_header.
fn (mut n Nic) nvm_read(section u16, offset u16, length u16) ?u32 {
	mut body := [8]u8{}
	body[0] = 0 // read
	body[1] = 0 // target: cache
	store_half(&body[0], 2, section)
	store_half(&body[0], 4, offset)
	store_half(&body[0], 6, length)
	if !n.send_cmd(cmd_nvm_access, &body[0], 8) { return none }
	if n.resp_len < nvm_response_header {
		n.fail(.response_malformed)
		return none
	}
	r := n.resp.virt
	got_offset := load_half(r, 0)
	got_length := load_half(r, 2)
	got_section := load_half(r, 4)
	n.nvm_status = load_half(r, 6)
	if n.nvm_status != 0 {
		n.fail(.nvm_invalid)
		return none
	}
	if got_section != section || got_offset != offset || got_length > length {
		n.fail(.response_malformed)
		return none
	}
	if n.resp_len < nvm_response_header + u32(got_length) {
		n.fail(.response_malformed)
		return none
	}
	return u32(got_length)
}

// Failures that say the command path itself is gone. Anything else is the data
// being wrong, which does not stop the card from being brought up.
fn (f Failure) path_broken() bool {
	return f == .command_timeout || f == .hardware_error || f == .nic_lock_timeout
		|| f == .command_refused || f == .scan_abort_timeout
}

// The SW section: version, radio configuration, SKU and one flag word per
// channel. Only its first chunk is read; the fields needed all lie within the
// first 160 bytes. Bad data is recorded in chan_failure and does not stop the
// rest of start-up (the REGULAR image can still be brought up and the log says
// why there is nothing to scan): that returns true. A broken command path
// returns false with the failure left in place.
fn (mut n Nic) read_channels() bool {
	n.chan_ok = false
	length := n.nvm_read(nvm_section_sw, 0, nvm_read_bytes) or {
		if n.failure.path_broken() { return false }
		n.chan_failure = n.failure
		n.failure = .none
		return true
	}
	need := u32(nvm_sw_channels_byte) + u32(nvm_channel_count) * 2
	if length < need {
		n.chan_failure = .nvm_invalid
		return true
	}
	data := unsafe { n.resp.virt + nvm_response_header }
	n.nvm_version = load_half(data, nvm_sw_version_word * 2)
	n.nvm_radio_cfg = load_half(data, nvm_sw_radio_cfg_word * 2)
	n.nvm_sku = load_half(data, nvm_sw_sku_word * 2)
	for i in 0 .. nvm_channel_count {
		n.chan_flags[i] = load_half(data, u32(nvm_sw_channels_byte) + u32(i) * 2)
	}
	n.chan_ok = true
	n.chan_failure = .none
	return true
}

// Is this channel one the card may use: listed valid by the NVM, and, above
// channel 14, only when the SKU enables the 5 GHz band (the reference clears
// the valid bit of every 5 GHz channel otherwise).
fn (n &Nic) channel_usable(index int) bool {
	if index < 0 || index >= nvm_channel_count || !n.chan_ok { return false }
	if n.chan_flags[index] & nvm_channel_valid == 0 { return false }
	if index >= nvm_num_2ghz_channels && n.nvm_sku & nvm_sku_band_52ghz == 0 { return false }
	return true
}

// (2.4 GHz channels, 5 GHz channels) the scan will cover.
pub fn (n &Nic) usable_channels() (int, int) {
	mut low := 0
	mut high := 0
	for i in 0 .. nvm_channel_count {
		if !n.channel_usable(i) { continue }
		if i < nvm_num_2ghz_channels { low++ } else { high++ }
	}
	return low, high
}
