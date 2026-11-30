// SPDX-License-Identifier: ISC
// Container format of Intel's iwlwifi TLV microcode images (iwlwifi-7260-17.ucode
// and its relatives). Layout and validation rules follow OpenBSD's if_iwm.c
// (iwm_read_firmware, ISC) and Linux iwlwifi's TLV file definition.
module iwm

// Views borrow a firmware loader image; they never own or copy its bytes.
pub struct Blob {
pub mut:
	data &u8 = unsafe { nil }
	len  u32
}

fn (b Blob) word(offset u32) u32 {
	unsafe {
		return u32(b.data[offset]) | u32(b.data[offset + 1]) << 8 |
			u32(b.data[offset + 2]) << 16 | u32(b.data[offset + 3]) << 24
	}
}

fn (b Blob) view(offset u32, length u32) Blob {
	return Blob{ data: unsafe { b.data + offset }, len: length }
}

const tlv_magic = u32(0x0a4c5749) // "IWL\n"
const header_bytes = u32(88) // zero, magic, name[64], ver, build, ignored u64

// Limits taken from the reference driver.
const max_sections = 16
const max_cmd_versions = 64
const max_probe_request = u32(512)
const max_scan_channels = u32(52)
const default_scan_channels = u32(40)
const paging_page = u32(4096)
const max_paging_image = u32(32 * 8 * 4096)

// TLV types this parser acts on. Everything else is skipped and counted.
const tlv_probe_max_len = u32(6)
const tlv_pan = u32(7)
const tlv_flags = u32(18)
const tlv_sec_rt = u32(19)
const tlv_sec_init = u32(20)
const tlv_sec_wowlan = u32(21)
const tlv_def_calib = u32(22)
const tlv_phy_sku = u32(23)
const tlv_num_of_cpu = u32(27)
const tlv_cscheme = u32(28)
const tlv_api_changes_set = u32(29)
const tlv_enabled_capabilities = u32(30)
const tlv_n_scan_channels = u32(31)
const tlv_paging = u32(32)
const tlv_sec_rt_usniffer = u32(34)
const tlv_fw_version = u32(36)
const tlv_cmd_versions = u32(48)

pub enum ImageType {
	regular        = 0
	init           = 1
	wowlan         = 2
	regular_sniffer = 3
}

// One loadable piece: the 32-bit device address it goes to, and its bytes
// (borrowed from the image).
pub struct Section {
pub mut:
	device_offset u32
	data          Blob
}

pub struct SectionList {
pub mut:
	count    int
	sections [max_sections]Section
	bytes    u32
}

pub struct CmdVersion {
pub:
	cmd       u8
	group     u8
	cmd_ver   u8
	notif_ver u8
}

pub struct Calibration {
pub mut:
	flow_trigger  u32
	event_trigger u32
}

pub struct Firmware {
pub mut:
	// From the fixed header.
	// The legacy header word. Current images (the 7260 17 image holds just 0x11)
	// no longer fill it in; the version to report is fw_major/fw_minor/fw_api
	// from the FW_VERSION TLV, valid only when have_fw_version is set.
	version u32
	build   u32
	name    Blob // human readable text, NUL padded, 64 bytes
	// From TLVs.
	images          [4]SectionList
	calibration     [4]Calibration
	flags           u32
	phy_sku         u32
	probe_max_len   u32
	scan_channels   u32
	paging_bytes    u32
	api             [16]u8 // bitmap of IWM_UCODE_TLV_API_* (128 bits)
	capa            [16]u8 // bitmap of IWM_UCODE_TLV_CAPA_* (128 bits)
	cmd_version_len int
	cmd_versions    [max_cmd_versions]CmdVersion
	fw_major        u32
	fw_minor        u32
	fw_api          u32
	have_fw_version bool
	// TLVs that were well formed but are not acted on, so a diagnostic can say
	// so rather than silently pretending the file held nothing else.
	skipped_tlvs u32
}

pub fn (f &Firmware) has_api(bit u32) bool {
	return bit < 128 && f.api[bit / 8] & (u8(1) << (bit % 8)) != 0
}

pub fn (f &Firmware) has_capa(bit u32) bool {
	return bit < 128 && f.capa[bit / 8] & (u8(1) << (bit % 8)) != 0
}

fn store_section(mut list SectionList, field Blob) bool {
	if field.len < 4 || list.count >= max_sections { return false }
	list.sections[list.count] = Section{
		device_offset: field.word(0)
		data:          field.view(4, field.len - 4)
	}
	list.count++
	list.bytes += field.len - 4
	return true
}

// Parse a TLV microcode image. The parser refuses, rather than guesses, on any
// truncated header or TLV, any value that is the wrong size for its type, a
// repeated one-shot TLV, and a section list that would not fit. Unknown TLV
// types are skipped and counted (Linux does the same), so a newer image with
// extra metadata still loads.
pub fn parse_firmware(b Blob) ?Firmware {
	if b.data == unsafe { nil } || b.len < header_bytes { return none }
	if b.word(0) != 0 || b.word(4) != tlv_magic { return none }
	mut fw := Firmware{
		version:       b.word(72)
		build:         b.word(76)
		name:          b.view(8, 64)
		probe_max_len: 0
		scan_channels: default_scan_channels
	}
	mut seen_cmd_versions := false
	mut seen_flags := false
	mut seen_phy_sku := false
	mut seen_paging := false
	mut seen_scan_channels := false
	mut position := header_bytes
	for position < b.len {
		if b.len - position < 8 { return none }
		kind := b.word(position)
		size := b.word(position + 4)
		position += 8
		if size > b.len - position { return none }
		field := b.view(position, size)
		match kind {
			tlv_probe_max_len {
				if size < 4 { return none }
				fw.probe_max_len = field.word(0)
				if fw.probe_max_len > max_probe_request { return none }
			}
			tlv_pan {
				if size != 0 { return none }
			}
			tlv_flags {
				// Linux and the reference read only the first flags word.
				if size < 4 || seen_flags { return none }
				seen_flags = true
				fw.flags = field.word(0)
			}
			tlv_sec_rt {
				if !store_section(mut fw.images[int(ImageType.regular)], field) { return none }
			}
			tlv_sec_init {
				if !store_section(mut fw.images[int(ImageType.init)], field) { return none }
			}
			tlv_sec_wowlan {
				if !store_section(mut fw.images[int(ImageType.wowlan)], field) { return none }
			}
			tlv_sec_rt_usniffer {
				if !store_section(mut fw.images[int(ImageType.regular_sniffer)], field) { return none }
			}
			tlv_def_calib {
				if size != 12 { return none }
				image := field.word(0)
				if image >= 4 { return none }
				fw.calibration[image] = Calibration{
					flow_trigger:  field.word(4)
					event_trigger: field.word(8)
				}
			}
			tlv_phy_sku {
				if size != 4 || seen_phy_sku { return none }
				seen_phy_sku = true
				fw.phy_sku = field.word(0)
			}
			tlv_num_of_cpu {
				if size != 4 { return none }
				cpus := field.word(0)
				if cpus < 1 || cpus > 2 { return none }
			}
			tlv_cscheme {
				// Size word, then that many 8-byte scheme records; hardware
				// crypto is not used, so only the framing is checked.
				if size < 4 { return none }
				count := field.word(0)
				if count > (size - 4) / 8 { return none }
			}
			tlv_api_changes_set, tlv_enabled_capabilities {
				if size != 8 { return none }
				index := field.word(0)
				if index >= 4 { return none }
				bits := field.word(4)
				for i in u32(0) .. 32 {
					if bits & (u32(1) << i) == 0 { continue }
					bit := index * 32 + i
					if kind == tlv_api_changes_set {
						fw.api[bit / 8] |= u8(1) << (bit % 8)
					} else {
						fw.capa[bit / 8] |= u8(1) << (bit % 8)
					}
				}
			}
			tlv_n_scan_channels {
				if size != 4 || seen_scan_channels { return none }
				seen_scan_channels = true
				fw.scan_channels = field.word(0)
				if fw.scan_channels > max_scan_channels { return none }
			}
			tlv_paging {
				if size != 4 || seen_paging { return none }
				seen_paging = true
				fw.paging_bytes = field.word(0)
				if fw.paging_bytes > max_paging_image || fw.paging_bytes % paging_page != 0 {
					return none
				}
			}
			tlv_fw_version {
				if size != 12 { return none }
				fw.fw_major = field.word(0)
				fw.fw_minor = field.word(4)
				fw.fw_api = field.word(8)
				fw.have_fw_version = true
			}
			tlv_cmd_versions {
				// A trailing partial entry is ignored, as the reference does.
				usable := size - size % 4
				if seen_cmd_versions || usable / 4 > max_cmd_versions { return none }
				seen_cmd_versions = true
				fw.cmd_version_len = int(usable / 4)
				for i in 0 .. fw.cmd_version_len {
					o := u32(i) * 4
					fw.cmd_versions[i] = CmdVersion{
						cmd:       unsafe { field.data[o] }
						group:     unsafe { field.data[o + 1] }
						cmd_ver:   unsafe { field.data[o + 2] }
						notif_ver: unsafe { field.data[o + 3] }
					}
				}
			}
			else {
				fw.skipped_tlvs++
			}
		}
		padded := (size + 3) & ~u32(3)
		// The last TLV may lack its padding.
		if padded > b.len - position {
			position = b.len
		} else {
			position += padded
		}
	}
	return fw
}

// What a firmware needs before the driver will start it. The regular image is
// what runs the radio; the INIT image only runs calibration. Both must carry
// at least one section, and every section must be non-empty.
pub fn (f &Firmware) usable() bool {
	for image in 0 .. 2 {
		if f.images[image].count == 0 { return false }
		for i in 0 .. f.images[image].count {
			if f.images[image].sections[i].data.len == 0 { return false }
		}
	}
	return true
}

// cmd_version returns the firmware's version of a command, or none when it
// does not report one (the caller must not assume zero).
pub fn (f &Firmware) cmd_version(group u8, cmd u8) ?u8 {
	for i in 0 .. f.cmd_version_len {
		if f.cmd_versions[i].group == group && f.cmd_versions[i].cmd == cmd {
			return f.cmd_versions[i].cmd_ver
		}
	}
	return none
}
