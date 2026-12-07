// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL v2 license
// that can be found in the LICENSE file.

// SPDX-License-Identifier: GPL-2.0-or-later
module main

fn wifi_fixture_put_at(mut bytes []u8, offset int, value u32) {
	for i in 0 .. 4 {
		bytes[offset + i] = u8(value >> (i * 8))
	}
}

fn wifi_mock_state(radio bool, scanning bool) MockDevice {
	mut status := []u8{len: wifi_status_size}
	wifi_fixture_put_at(mut status, 0, 3)
	wifi_fixture_put_at(mut status, 160, if radio { u32(1) } else { u32(0) })
	wifi_fixture_put_at(mut status, 164, if scanning { u32(1) } else { u32(0) })
	wifi_fixture_put_at(mut status, 168, 2)
	mut networks := []u8{len: wifi_networks_size}
	wifi_fixture_put_at(mut networks, 0, 1)
	wifi_fixture_put_at(mut networks, 4, 2)
	wifi_fixture_put_at(mut networks, 8, if scanning { u32(1) } else { u32(0) })
	// Secured 5 GHz network.
	networks[16] = 5
	networks[17] = 1
	networks[18] = 44
	networks[20] = u8(0xd6) // -42, little endian i16
	networks[21] = u8(0xff)
	networks[24] = 2
	for i, byte in 'Vinix'.bytes() {
		networks[32 + i] = byte
	}
	// Open 2.4 GHz network.
	offset := 16 + wifi_network_entry_size
	networks[offset] = 5
	networks[offset + 2] = 6
	networks[offset + 4] = u8(0xbd) // -67
	networks[offset + 5] = u8(0xff)
	networks[offset + 8] = 2
	for i, byte in 'Guest'.bytes() {
		networks[offset + 16 + i] = byte
	}
	return MockDevice{
		path: wifi_path
		wifi_status_reply: status
		wifi_network_reply: networks
	}
}

fn test_wifi_read_and_parse_networks() {
	mut mock := wifi_mock_state(true, false)
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	assert state.driver_state == 3 && state.radio_on && !state.scanning && state.writable
	assert state.count == 2
	assert state.networks[0].ssid_len == 5
	assert state.networks[0].ssid[..5].bytestr() == 'Vinix'
	assert state.networks[0].secure && state.networks[0].channel == 44 && state.networks[0].rssi == -42
	assert state.networks[1].ssid[..5].bytestr() == 'Guest'
	assert !state.networks[1].secure && state.networks[1].channel == 6 && state.networks[1].rssi == -67
	assert mock.opens == 1 && mock.closes == 1 && mock.stats == 1 && mock.ioctls == 2 && !mock.live
}

fn test_wifi_readonly_and_invalid_responses() {
	mut readonly := wifi_mock_state(true, false)
	readonly.rw_error = .permission
	mut state := WifiState{}
	assert read_wifi_with(mut readonly, mut state) == .ok
	assert !state.writable && readonly.opens == 2 && readonly.closes == 1
	mut malformed := wifi_mock_state(true, false)
	malformed.wifi_network_reply[16] = 33
	assert read_wifi_with(mut malformed, mut state) == .invalid
	assert malformed.closes == 1 && !malformed.live
	mut regular := wifi_mock_state(true, false)
	regular.character = false
	assert read_wifi_with(mut regular, mut state) == .invalid
	assert regular.closes == 1 && regular.ioctls == 0
}

fn test_wifi_radio_and_scan_actions_revalidate() {
	mut off := wifi_mock_state(true, false)
	off.interrupted_ioctls = 1
	assert wifi_action_with(mut off, WifiAction.radio_off) == .ok
	assert off.ioctl_request == wifi_ioctl_radio && off.ioctl_written == [u8(0), 0, 0, 0]
	assert off.ioctls == 3 && off.closes == 1
	mut on := wifi_mock_state(false, false)
	assert wifi_action_with(mut on, WifiAction.radio_on) == .ok
	assert on.ioctl_request == wifi_ioctl_radio && on.ioctl_written[0] == 1
	mut scan := wifi_mock_state(true, false)
	assert wifi_action_with(mut scan, WifiAction.scan) == .ok
	assert scan.ioctl_request == wifi_ioctl_scan && scan.ioctl_written.len == 0
	mut disabled := wifi_mock_state(false, false)
	assert wifi_action_with(mut disabled, WifiAction.scan) == .disabled
	assert disabled.ioctls == 1
}

fn test_wifi_missing_permissions_and_cold_driver() {
	mut missing := wifi_mock_state(true, false)
	missing.open_error = .unavailable
	mut state := WifiState{}
	assert read_wifi_with(mut missing, mut state) == .unavailable
	assert missing.closes == 0
	mut denied := wifi_mock_state(true, false)
	denied.rw_error = .permission
	assert wifi_action_with(mut denied, WifiAction.radio_off) == .permission
	assert denied.opens == 1 && denied.closes == 0
	mut cold := wifi_mock_state(false, false)
	wifi_fixture_put_at(mut cold.wifi_status_reply, 0, 1)
	assert wifi_action_with(mut cold, WifiAction.radio_on) == .not_ready
	assert cold.ioctls == 1 && cold.closes == 1
}

fn test_wifi_join_sends_the_original_ssid_and_a_bounded_passphrase() {
	mut mock := wifi_mock_state(true, false)
	mock.wifi_network_reply[32] = 0xe9
	mock.wifi_network_reply[33] = 0
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	password := 'safe passphrase'.bytes()
	assert join_wifi_with(mut mock, &state.networks[0], password) == .ok
	assert mock.ioctl_request == wifi_ioctl_join
	assert mock.ioctls == 5 && mock.opens == 2 && mock.closes == 2 && !mock.live
	request := mock.ioctl_written
	assert request.len == 104 && wifi_le32(request, 0) == 5 && wifi_le32(request, 4) == 15
	assert request[8..13] == [u8(0xe9), 0, `n`, `i`, `x`]
	assert request[13..40].all(it == 0)
	assert request[40..55] == password && request[55..].all(it == 0)
}

fn test_wifi_join_revalidates_security_device_access_and_scan_results() {
	mut mock := wifi_mock_state(true, false)
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	assert join_wifi_with(mut mock, &state.networks[0], 'short'.bytes()) == .invalid
	assert join_wifi_with(mut mock, &state.networks[0], 'invalid\npassword'.bytes()) == .invalid
	assert join_wifi_with(mut mock, &state.networks[0], []u8{len: 64, init: `a`}) == .invalid
	assert mock.opens == 1
	assert join_wifi_with(mut mock, &state.networks[1], []) == .unsupported
	assert mock.ioctl_request == wifi_ioctl_networks
	mock.wifi_network_reply[17] = 0
	assert join_wifi_with(mut mock, &state.networks[0], 'valid passphrase'.bytes()) == .network_gone
	assert mock.ioctl_request == wifi_ioctl_networks
	mock.rw_error = .permission
	assert join_wifi_with(mut mock, &state.networks[0], 'valid passphrase'.bytes()) == .permission
	assert !mock.live && mock.ioctl_written.len == 0
}

fn test_qca9377_open_join_and_retry_after_station_failure() {
	mut mock := wifi_mock_state(true, false)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 0, 6)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 4, u32(-110))
	wifi_fixture_put_at(mut mock.wifi_status_reply, 8, 0x9377)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 176, 8)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 200, u32(-110))
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	assert state.adapter == .qca9377 && state.station_failed && state.can_join() && state.can_scan()
	assert join_wifi_with(mut mock, &state.networks[1], []) == .ok
	assert mock.ioctl_request == wifi_ioctl_join
	assert wifi_le32(mock.ioctl_written, 4) == 0 && mock.ioctl_written[40..].all(it == 0)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 4, u32(-5))
	assert read_wifi_with(mut mock, mut state) == .ok
	assert !state.station_failed && !state.can_join()
}

fn test_intel_7260_is_named_from_the_chip_field_and_can_scan_and_join() {
	mut mock := wifi_mock_state(true, false)
	// Control: without the chip ID the adapter is the default, so the test below
	// is about the ID and not about the fixture.
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	assert state.adapter == .bcm4378
	wifi_fixture_put_at(mut mock.wifi_status_reply, 8, 0x7260)
	assert read_wifi_with(mut mock, mut state) == .ok
	assert state.adapter == .iwm7260 && !state.station_failed
	assert state.can_scan() // a rescan is allowed
	assert state.can_join() // the driver joins open networks and runs the refusal test on secured ones
	// A radio that is off, or a scan in progress, still blocks it.
	mut off := wifi_mock_state(false, false)
	wifi_fixture_put_at(mut off.wifi_status_reply, 8, 0x7260)
	assert read_wifi_with(mut off, mut state) == .ok
	assert !state.can_join()
}

fn test_intel_7260_joins_an_open_network_with_no_password() {
	mut mock := wifi_mock_state(true, false)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 8, 0x7260)
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	assert join_wifi_with(mut mock, &state.networks[1], []) == .ok // "Guest", open
	assert mock.ioctl_request == wifi_ioctl_join
	assert wifi_le32(mock.ioctl_written, 0) == 5 && wifi_le32(mock.ioctl_written, 4) == 0
	assert mock.ioctl_written[8..13] == 'Guest'.bytes()
	assert mock.ioctl_written[40..].all(it == 0)
	// A device that fails is never reported as success (the mock fails every ioctl, the status read
	// that comes first included, so the exact result is the read's, not the join's).
	mock.ioctl_error = .io
	assert join_wifi_with(mut mock, &state.networks[1], []) != .ok
}

fn test_intel_7260_sends_a_password_for_a_secured_network_and_still_rejects_a_bad_one() {
	mut mock := wifi_mock_state(true, false)
	wifi_fixture_put_at(mut mock.wifi_status_reply, 8, 0x7260)
	mut state := WifiState{}
	assert read_wifi_with(mut mock, mut state) == .ok
	assert join_wifi_with(mut mock, &state.networks[0], 'longenough'.bytes()) == .ok // "Vinix", secured
	assert wifi_le32(mock.ioctl_written, 4) == 10 && mock.ioctl_written[40..50] == 'longenough'.bytes()
	// Checks that do not depend on the adapter still hold: too short, and a password for an open one.
	assert join_wifi_with(mut mock, &state.networks[0], 'short'.bytes()) == .invalid
	assert join_wifi_with(mut mock, &state.networks[1], 'longenough'.bytes()) == .invalid
	// An adapter that cannot join open networks (the default) still says so: control for the change.
	mut other := wifi_mock_state(true, false)
	mut other_state := WifiState{}
	assert read_wifi_with(mut other, mut other_state) == .ok
	assert other_state.adapter == .bcm4378
	assert join_wifi_with(mut other, &other_state.networks[1], []) == .unsupported
}
