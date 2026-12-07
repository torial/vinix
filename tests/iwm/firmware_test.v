// SPDX-License-Identifier: ISC
module iwm

import os

fn test_parses_a_well_formed_image() {
	bytes := fixture_image()
	fw := parse_firmware(fixture_blob(bytes)) or { panic('valid image refused') }
	assert fw.version == 0x11000500 && fw.build == 0x1234
	assert fw.flags == 3 && fw.scan_channels == 40
	assert fw.has_api(14) && !fw.has_api(15)
	assert fw.has_capa(0) && fw.has_capa(2) && !fw.has_capa(1)
	assert fw.calibration[1].flow_trigger == 7 && fw.calibration[1].event_trigger == 9
	assert fw.cmd_version_len == 2
	assert fw.cmd_versions[0].cmd == 1 && fw.cmd_versions[0].group == 2
	assert fw.cmd_versions[1].notif_ver == 8
	init := fw.images[int(ImageType.init)]
	assert init.count == 2 && init.bytes == 12
	assert init.sections[0].device_offset == 0x00800000 && init.sections[0].data.len == 8
	assert init.sections[1].device_offset == 0x00c00000 && init.sections[1].data.len == 4
	assert fw.images[int(ImageType.regular)].count == 1
	assert fw.usable()
	// Views point into the caller's image; nothing is copied.
	assert u64(init.sections[0].data.data) >= u64(bytes.data)
	assert u64(init.sections[0].data.data) < u64(bytes.data) + u64(bytes.len)
	assert fw.cmd_version(2, 1)? == 3
	assert fw.cmd_version(9, 9) == none
}

fn test_every_proper_prefix_is_refused_or_unusable() {
	bytes := fixture_image()
	for size in 0 .. bytes.len {
		if fw := parse_firmware(fixture_blob(bytes[..size])) {
			assert !fw.usable()
		}
	}
	// The instrument must be able to go green: the whole image is usable.
	fw := parse_firmware(fixture_blob(bytes)) or { panic('full image refused') }
	assert fw.usable()
}

fn test_bad_magic_and_header_are_refused() {
	good := fixture_image()
	mut wrong_magic := good.clone()
	wrong_magic[4] ^= 1
	assert parse_firmware(fixture_blob(wrong_magic)) == none
	mut old_style := good.clone()
	old_style[0] = 1
	assert parse_firmware(fixture_blob(old_style)) == none
	assert parse_firmware(Blob{}) == none
}

// Each case is built on a bare header, so a refusal can only come from the
// TLV under test. Every type first gets its correct size as a control: if that
// did not parse, the wrong-size refusals below would prove nothing.
fn test_wrongly_sized_tlvs_are_refused() {
	// kind, correct payload size
	kinds := [u32(18), 22, 23, 27, 29, 30, 31, 32, 36, 7, 6]
	sizes := [u32(4), 12, 4, 4, 8, 8, 4, 4, 12, 0, 4]
	for index in 0 .. kinds.len {
		kind := kinds[index]
		good_size := sizes[index]
		mut ok_img := fixture_header(0x11000500)
		mut payload := []u8{len: int(good_size)}
		// Values that are individually legal for their type.
		if kind == 27 { payload[0] = 1 }
		if kind == 22 { payload[0] = 1 }
		fixture_tlv(mut ok_img, kind, payload)
		assert parse_firmware(fixture_blob(ok_img)) != none
		for delta in [-4, 4, 8] {
			bad_size := int(good_size) + delta
			if bad_size < 0 || (kind == 7 && bad_size == 0) { continue }
			mut img := fixture_header(0x11000500)
			mut bad := []u8{len: bad_size}
			if kind == 27 && bad_size > 0 { bad[0] = 1 }
			fixture_tlv(mut img, kind, bad)
			// A flags or probe-length TLV only needs to be at least four bytes.
			if (kind == 18 || kind == 6) && bad_size >= 4 { continue }
			assert parse_firmware(fixture_blob(img)) == none
		}
	}
}

fn test_one_shot_tlvs_may_not_repeat() {
	for kind in [u32(18), 23, 31, 32, 48] {
		payload := match kind {
			18, 23 { le32_bytes([u32(1)]) }
			31 { le32_bytes([u32(10)]) }
			32 { le32_bytes([u32(4096)]) }
			else { [u8(1), 2, 3, 4] }
		}
		mut once := fixture_header(0x11000500)
		fixture_tlv(mut once, kind, payload)
		assert parse_firmware(fixture_blob(once)) != none
		mut twice := once.clone()
		fixture_tlv(mut twice, kind, payload)
		assert parse_firmware(fixture_blob(twice)) == none
	}
}

fn test_limits_are_enforced() {
	good := fixture_image()
	mut too_many := good.clone()
	for _ in 0 .. 16 { fixture_tlv(mut too_many, 20, le32_bytes([u32(0), 1])) }
	assert parse_firmware(fixture_blob(too_many)) == none
	mut tiny_section := good.clone()
	fixture_tlv(mut tiny_section, 19, [u8(1), 2])
	assert parse_firmware(fixture_blob(tiny_section)) == none
	mut unaligned_paging := good.clone()
	fixture_tlv(mut unaligned_paging, 32, le32_bytes([u32(4097)]))
	assert parse_firmware(fixture_blob(unaligned_paging)) == none
	mut huge_paging := good.clone()
	fixture_tlv(mut huge_paging, 32, le32_bytes([u32(2 * 1024 * 1024)]))
	assert parse_firmware(fixture_blob(huge_paging)) == none
	mut aligned_paging := good.clone()
	fixture_tlv(mut aligned_paging, 32, le32_bytes([u32(8192)]))
	fw := parse_firmware(fixture_blob(aligned_paging)) or { panic('aligned paging refused') }
	assert fw.paging_bytes == 8192
	mut too_many_channels := fixture_header(0x11000500)
	fixture_tlv(mut too_many_channels, 31, le32_bytes([u32(53)]))
	assert parse_firmware(fixture_blob(too_many_channels)) == none
	mut api_index := good.clone()
	fixture_tlv(mut api_index, 29, le32_bytes([u32(4), 1]))
	assert parse_firmware(fixture_blob(api_index)) == none
	mut cpus := good.clone()
	fixture_tlv(mut cpus, 27, le32_bytes([u32(3)]))
	assert parse_firmware(fixture_blob(cpus)) == none
}

fn test_the_attacker_who_lies_about_a_length() {
	good := fixture_image()
	for lie in [u32(0xffffffff), 0xfffffffd, 0xfffffffc, 0x80000000, u32(good.len)] {
		mut img := fixture_header(0x11000500)
		put_le32(mut img, 20)
		put_le32(mut img, lie)
		for _ in 0 .. 16 { img << 0xaa }
		assert parse_firmware(fixture_blob(img)) == none
	}
}

fn test_unknown_tlvs_are_skipped_and_counted() {
	mut img := fixture_image()
	fixture_tlv(mut img, 0x1000003, [u8(1), 2, 3, 4])
	fixture_tlv(mut img, 58, [u8(9), 9, 9])
	fw := parse_firmware(fixture_blob(img)) or { panic('unknown TLV broke the parse') }
	assert fw.skipped_tlvs == 2
	assert fw.usable()
}

fn test_a_partial_trailing_command_version_is_ignored() {
	mut img := fixture_header(0x11000500)
	fixture_tlv(mut img, 48, [u8(1), 2, 3, 4, 5, 6])
	fw := parse_firmware(fixture_blob(img)) or { panic('refused') }
	assert fw.cmd_version_len == 1
	assert !fw.usable()
}

// The real image is not committed (see AGENTS.md on firmware). Point
// VINIX_IWM_UCODE at a copy of iwlwifi-7260-17.ucode to run these.
fn test_real_7260_image() {
	path := os.getenv('VINIX_IWM_UCODE')
	if path == '' {
		eprintln('SKIPPED test_real_7260_image: set VINIX_IWM_UCODE to iwlwifi-7260-17.ucode; the parser has NOT been run against a real image')
		return
	}
	bytes := os.read_bytes(path) or { panic('cannot read ${path}') }
	assert bytes.len > 100000
	fw := parse_firmware(fixture_blob(bytes)) or { panic('the real 7260 image was refused') }
	eprintln('real image: fw ${fw.fw_major}.${fw.fw_minor}.${fw.fw_api} (have ${fw.have_fw_version}), header ver ${fw.version:x} build ${fw.build:08x}, ' +
		'regular ${fw.images[0].count} sections / ${fw.images[0].bytes} bytes, init ${fw.images[1].count} / ${fw.images[1].bytes}, ' +
		'flags ${fw.flags:08x}, phy_sku ${fw.phy_sku:08x}, scan channels ${fw.scan_channels}, paging ${fw.paging_bytes}, ' +
		'cmd versions ${fw.cmd_version_len}, skipped TLVs ${fw.skipped_tlvs}')
	mut api_hex := ''
	mut capa_hex := ''
	for i in 0 .. 16 {
		api_hex += '${fw.api[i]:02x}'
		capa_hex += '${fw.capa[i]:02x}'
	}
	eprintln('real image: api bitmap (byte 0 first) ${api_hex}, capability bitmap ${capa_hex}')
	mut versions := ''
	for i in 0 .. fw.cmd_version_len {
		v := fw.cmd_versions[i]
		versions += ' g${v.group:02x}/c${v.cmd:02x}=v${v.cmd_ver}/n${v.notif_ver}'
	}
	eprintln('real image: command versions (group/cmd = command version/notification version):${versions}')
	// Expected values come from a separate TLV dump of this exact file
	// (iwlwifi-7260-17.ucode, 1049340 bytes, 17.0xbfb58538), made with a
	// different program, not from this parser.
	assert fw.have_fw_version && fw.fw_major == 17 && fw.fw_minor == 0xbfb58538
	assert fw.build == 0xbfb58538 && fw.flags == 0x59fb4b7f && fw.phy_sku == 0x330018
	assert fw.probe_max_len == 0x200 && fw.scan_channels == 40
	for image in 0 .. 3 {
		assert fw.images[image].count == 3 && fw.images[image].bytes == 262176
		assert fw.images[image].sections[0].device_offset == 0x800000 && fw.images[image].sections[0].data.len == 81920
		assert fw.images[image].sections[1].device_offset == 0 && fw.images[image].sections[1].data.len == 180224
		assert fw.images[image].sections[2].device_offset == 0xffffcccc && fw.images[image].sections[2].data.len == 32
	}
	assert fw.cmd_version_len == 26 && fw.skipped_tlvs == 2
	assert fw.usable()
	for image in 0 .. 2 {
		for i in 0 .. fw.images[image].count {
			s := fw.images[image].sections[i]
			assert u64(s.data.data) >= u64(bytes.data)
			assert u64(s.data.data) + u64(s.data.len) <= u64(bytes.data) + u64(bytes.len)
		}
	}
	// Positive/negative control: damaging the real image must be noticed.
	mut broken := bytes.clone()
	broken[5] ^= 0xff
	assert parse_firmware(fixture_blob(broken)) == none
	cut := bytes.clone()
	for size in [bytes.len / 2, bytes.len - 100000, 200] {
		if fw2 := parse_firmware(fixture_blob(cut[..size])) {
			assert !fw2.usable()
		}
	}
}
