// SPDX-License-Identifier: ISC
module ath9k_htc

import os

// The real image: 51008 bytes (htc_9271-1.4.0.fw, linux-firmware), so 12 full chunks and one of 1856.
const real_fw_bytes = 51008

fn test_plan_for_the_real_image_size() {
	mut plan, ok := fw_plan_new(real_fw_bytes)
	assert ok
	mut steps := []FwStep{}
	for {
		s, more := plan.next()
		if !more { break }
		steps << s
	}
	assert steps.len == 14 // 13 data transfers and the completion request
	for i in 0 .. 12 {
		assert steps[i].request == 0x30
		assert steps[i].len == 4096
		assert steps[i].offset == u32(i * 4096)
		assert steps[i].value == u16(0x5010 + i * 0x10) // (0x501000 + i * 0x1000) >> 8
	}
	assert steps[12].request == 0x30
	assert steps[12].len == 1856
	assert steps[12].offset == 49152
	assert steps[12].value == 0x50d0 // 0x50d000 >> 8
	assert steps[13].request == 0x31
	assert steps[13].value == 0x9030 // 0x903000 >> 8
	assert steps[13].len == 0
	assert steps[13].offset == real_fw_bytes
	_, more := plan.next()
	assert !more // and it stays finished
}

fn test_plan_covers_every_byte_exactly_once() {
	for size in [1, 4095, 4096, 4097, 8192, 51008, 100000] {
		mut plan, ok := fw_plan_new(u32(size))
		assert ok
		mut next_offset := u32(0)
		for {
			s, more := plan.next()
			if !more { break }
			if s.request == 0x31 { continue }
			assert s.offset == next_offset // no gap, no overlap
			assert s.len > 0 && s.len <= 4096
			next_offset += s.len
		}
		assert next_offset == u32(size)
	}
}

// Linux passes `addr >> 8` through a __u16, so an image that reaches past 0xFFFFFF would wrap and
// be loaded over the wrong memory without any error. The plan refuses instead.
fn test_plan_refuses_an_unaddressable_image() {
	_, ok0 := fw_plan_new(0)
	assert !ok0
	_, ok_max := fw_plan_new(fw_max_bytes)
	assert ok_max
	_, ok_over := fw_plan_new(fw_max_bytes + 1)
	assert !ok_over
	// At the limit the last chunk's wValue still fits and does not wrap.
	mut plan, _ := fw_plan_new(fw_max_bytes)
	mut last := FwStep{}
	for {
		s, more := plan.next()
		if !more { break }
		if s.request == 0x30 { last = s }
	}
	assert last.value >= 0xfff0
	assert u32(last.value) << 8 >= fw_load_address // did not wrap below the load address
}

// The model of the chip checks what lands in its memory against the image.
fn test_firmware_arrives_intact_in_the_model() {
	image := pattern(real_fw_bytes, 3)
	mut s := Session{ t: new_fake() }
	assert s.load_firmware(image)
	assert s.t.fw_mem.len == image.len
	assert s.t.fw_mem == image
	assert s.t.booted
}

// A transfer that fails stops the download: no completion request is sent after a failure, so a
// half-loaded image is never started.
fn test_failed_chunk_means_no_start() {
	image := pattern(real_fw_bytes, 4)
	mut s := Session{ t: new_fake() }
	s.t.refuse_control = true // the first transfer fails
	assert !s.load_firmware(image)
	assert !s.t.booted
}

fn test_real_firmware_image_if_given() {
	path := os.getenv('VINIX_AR9271_FW')
	if path == '' { return } // run.v says so in words
	size := os.file_size(path)
	assert size == real_fw_bytes // the image this plan was written against
	mut plan, ok := fw_plan_new(u32(size))
	assert ok
	mut data_bytes := u32(0)
	mut count := 0
	for {
		s, more := plan.next()
		if !more { break }
		count++
		data_bytes += s.len
	}
	assert data_bytes == u32(size)
	assert count == 14
}
