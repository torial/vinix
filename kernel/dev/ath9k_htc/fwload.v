// SPDX-License-Identifier: ISC
// Firmware download plan for the AR9271: which USB control transfers carry the image, in order.
// Mirrors ath9k_hif_usb_download_fw (hif_usb.c): the image goes to address 0x501000 in chunks of at
// most 4096 bytes, each a vendor request 0x30 whose wValue is the target address >> 8; then one
// request 0x31 with wValue 0x903000 >> 8 and no data tells the chip to start it. The stick does not
// re-enumerate afterwards (the HTC READY message is expected on the interrupt-in pipe).
//
// A pure iterator: the glue turns each step into one control transfer (bmRequestType 0x40, vendor,
// device-to-... host-to-device, wIndex 0) and stops at the first transfer that fails.
module ath9k_htc

// wValue is 16 bits. Linux passes `addr >> 8` through a __u16 parameter, so an image whose last chunk
// started above 0xFFFFFF would be loaded at a wrapped address without any error. Refuse it instead.
pub const fw_max_bytes = u32(0xAFF000) // 0x1000000 - fw_load_address

pub struct FwStep {
pub:
	request u8  // bRequest
	value   u16 // wValue
	offset  u32 // where in the image this transfer's data starts
	len     u32 // bytes of data (0 for the completion request)
}

pub struct FwPlan {
pub mut:
	size      u32
	pos       u32
	completed bool
}

// ok is false for an empty image or one too big to address (see fw_max_bytes): there is no plan.
pub fn fw_plan_new(size u32) (FwPlan, bool) {
	if size == 0 || size > fw_max_bytes {
		return FwPlan{}, false
	}
	return FwPlan{ size: size }, true
}

// The next transfer, or ok = false once the completion request has been returned.
pub fn (mut p FwPlan) next() (FwStep, bool) {
	if p.pos < p.size {
		left := p.size - p.pos
		n := if left > u32(fw_chunk_bytes) { u32(fw_chunk_bytes) } else { left }
		step := FwStep{
			request: fw_download_request
			value:   u16((fw_load_address + p.pos) >> 8)
			offset:  p.pos
			len:     n
		}
		p.pos += n
		return step, true
	}
	if !p.completed {
		p.completed = true
		return FwStep{
			request: fw_download_complete_request
			value:   u16(fw_text_address >> 8)
			offset:  p.size
			len:     0
		}, true
	}
	return FwStep{}, false
}
