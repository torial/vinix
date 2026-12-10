// SPDX-License-Identifier: ISC
// HTC, the small host-target protocol under WMI (htc_hst.c, htc_hst.h in Linux 6.6). Every frame is
// an 8-byte header (endpoint u8, flags u8, payload length u16 BIG-endian, 4 control bytes) and a
// payload. Endpoint 0 carries HTC's own messages (message id u16 big-endian first); the others carry
// the services (WMI commands, management and data frames) connected to them.
//
// Setup order, from ath9k_init_htc_services: wait for the READY message from the target, connect the
// services one at a time (a request on endpoint 0, a response naming the endpoint the target chose),
// then send CONFIG_PIPE (the host's credit offer, 33 for the AR9271) and SETUP_COMPLETE. The target
// does not answer those two at HTC level; Linux waits for their transmission to complete.
//
// Pure: frames are built into, and parsed from, caller-supplied buffers.
module ath9k_htc

pub fn put_be16(buf &u8, at int, v u16) {
	unsafe {
		buf[at] = u8(v >> 8)
		buf[at + 1] = u8(v)
	}
}

pub fn put_be32(buf &u8, at int, v u32) {
	unsafe {
		buf[at] = u8(v >> 24)
		buf[at + 1] = u8(v >> 16)
		buf[at + 2] = u8(v >> 8)
		buf[at + 3] = u8(v)
	}
}

pub fn be16_at(data &u8, at int) u16 {
	return unsafe { (u16(data[at]) << 8) | u16(data[at + 1]) }
}

pub fn be32_at(data &u8, at int) u32 {
	return unsafe { (u32(data[at]) << 24) | (u32(data[at + 1]) << 16) | (u32(data[at + 2]) << 8) | u32(data[at + 3]) }
}

// The pipes a service uses (service_to_ulpipe / service_to_dlpipe): WMI control on the interrupt
// pipes, every other known service on the bulk pipes, an unknown service on pipe 0 (not usable).
pub fn service_ul_pipe(service u16) u8 {
	return match service {
		svc_wmi_control { u8(pipe_reg_out) }
		svc_wmi_beacon, svc_wmi_cab, svc_wmi_uapsd, svc_wmi_mgmt, svc_wmi_data_vo, svc_wmi_data_vi,
		svc_wmi_data_be, svc_wmi_data_bk { u8(pipe_wlan_tx) }
		else { u8(0) }
	}
}

pub fn service_dl_pipe(service u16) u8 {
	return match service {
		svc_wmi_control { u8(pipe_reg_in) }
		svc_wmi_beacon, svc_wmi_cab, svc_wmi_uapsd, svc_wmi_mgmt, svc_wmi_data_vo, svc_wmi_data_vi,
		svc_wmi_data_be, svc_wmi_data_bk { u8(pipe_wlan_rx) }
		else { u8(0) }
	}
}

// Write the 8-byte frame header (htc_issue_send): the control bytes are zero.
pub fn htc_put_header(buf &u8, endpoint u8, flags u8, payload_len int) {
	unsafe {
		buf[0] = endpoint
		buf[1] = flags
	}
	put_be16(buf, 2, u16(payload_len))
	unsafe {
		buf[4] = 0
		buf[5] = 0
		buf[6] = 0
		buf[7] = 0
	}
}

// ---- frames the host sends on endpoint 0. Each returns the frame length, or 0 if `cap` is too small.

pub fn htc_build_connect_service(buf &u8, cap int, service u16, con_flags u16) int {
	n := htc_frame_header_bytes + htc_conn_svc_msg_bytes
	if cap < n { return 0 }
	htc_put_header(buf, 0, 0, htc_conn_svc_msg_bytes)
	put_be16(buf, 8, htc_msg_connect_service)
	put_be16(buf, 10, service)
	put_be16(buf, 12, con_flags)
	unsafe {
		buf[14] = service_dl_pipe(service)
		buf[15] = service_ul_pipe(service)
		buf[16] = 0 // svc_meta_len
		buf[17] = 0 // pad
	}
	return n
}

pub fn htc_build_config_pipe(buf &u8, cap int, credits int) int {
	n := htc_frame_header_bytes + htc_config_pipe_msg_bytes
	if cap < n { return 0 }
	htc_put_header(buf, 0, 0, htc_config_pipe_msg_bytes)
	put_be16(buf, 8, htc_msg_config_pipe)
	unsafe {
		buf[10] = u8(pipe_wlan_tx)
		buf[11] = u8(credits)
	}
	return n
}

pub fn htc_build_setup_complete(buf &u8, cap int) int {
	n := htc_frame_header_bytes + htc_comp_msg_bytes
	if cap < n { return 0 }
	htc_put_header(buf, 0, 0, htc_comp_msg_bytes)
	put_be16(buf, 8, htc_msg_setup_complete)
	return n
}

// ---- frames the target sends

pub enum HtcRxKind {
	invalid          // too short, or an endpoint number that cannot exist
	panic_report     // endpoint 0x99: the firmware crashed
	ready            // endpoint 0, HTC_MSG_READY_ID
	connect_response // endpoint 0, HTC_MSG_CONNECT_SERVICE_RESPONSE_ID
	other_control    // endpoint 0, any other message (Linux ignores these)
	service_data     // another endpoint: payload for the service connected there
}

pub struct HtcRx {
pub mut:
	kind        HtcRxKind
	endpoint    u8
	payload_off int // where the payload starts in the frame bytes given
	payload_len int // payload bytes, after any trailer has been cut off
	// READY
	credits       u16
	credit_size   u16
	max_endpoints u8
	// CONNECT_SERVICE_RESPONSE
	service_id   u16
	status       u8
	conn_endpoint u8
	max_msg_len  u16
}

// Decode one frame of `len` bytes (ath9k_htc_rx_msg). Where Linux checks too little (its READY
// length test compares against 8, the size of the message without its header), this requires the
// whole message to be present before it reads a field.
pub fn htc_parse(data &u8, len int) HtcRx {
	mut r := HtcRx{}
	mut base := 0 // start of the frame header; moves 4 bytes on when a watchdog pattern leads
	mut n := len
	if n < htc_frame_header_bytes { return r }
	epid := unsafe { data[0] }
	if epid == htc_panic_epid {
		r.kind = .panic_report
		r.endpoint = epid
		return r
	}
	if int(epid) >= htc_endpoint_max { return r }
	r.endpoint = epid
	mut flags := unsafe { data[1] }
	if epid == 0 {
		if flags & htc_flags_recv_trailer != 0 && be32_at(data, 0) == htc_watchdog_pattern {
			// A 4-byte watchdog pattern sits in front of the real header.
			base = 4
			n -= 4
			if n < htc_frame_header_bytes { return r }
			flags = unsafe { data[base + 1] }
		}
		if n < htc_frame_header_bytes + 2 { return r }
		r.payload_off = base + htc_frame_header_bytes
		r.payload_len = n - htc_frame_header_bytes
		match be16_at(data, r.payload_off) {
			htc_msg_ready {
				if r.payload_len < htc_ready_msg_bytes { return r }
				r.kind = .ready
				r.credits = be16_at(data, r.payload_off + 2)
				r.credit_size = be16_at(data, r.payload_off + 4)
				r.max_endpoints = unsafe { data[r.payload_off + 6] }
			}
			htc_msg_connect_service_response {
				if r.payload_len < htc_conn_svc_rsp_bytes { return r }
				r.kind = .connect_response
				r.service_id = be16_at(data, r.payload_off + 2)
				r.status = unsafe { data[r.payload_off + 4] }
				r.conn_endpoint = unsafe { data[r.payload_off + 5] }
				r.max_msg_len = be16_at(data, r.payload_off + 6)
			}
			else {
				r.kind = .other_control
			}
		}
		return r
	}
	r.kind = .service_data
	r.payload_off = htc_frame_header_bytes
	r.payload_len = n - htc_frame_header_bytes
	if flags & htc_flags_recv_trailer != 0 {
		// control[0] says how many trailer bytes the target appended; they are not payload.
		trailer := int(unsafe { data[4] })
		if trailer > r.payload_len {
			r.kind = .invalid
			return r
		}
		r.payload_len -= trailer
	}
	return r
}

// ---- host-side session state

pub enum HtcStage {
	idle      // nothing heard from the target
	ready     // READY received: services may be connected
	configured // CONFIG_PIPE built: credits offered
	started   // SETUP_COMPLETE built: the target may now send data
}

pub struct HtcHost {
pub mut:
	stage         HtcStage
	credits_seen  u16 // what the target's READY message said (informational)
	service       [htc_endpoint_max]u16 // 0 = endpoint unused
	ul_pipe       [htc_endpoint_max]u8
	dl_pipe       [htc_endpoint_max]u8
	max_msg_len   [htc_endpoint_max]u16
	pending       u16 // a CONNECT request is out for this service (0 = none)
	last_status   u8  // status of the most recent refused connect response
	// counters
	ignored_frames u32
	bad_responses  u32 // responses that matched no pending request or named an impossible endpoint
}

// Handle one frame from the target. Returns what it was.
pub fn (mut h HtcHost) on_frame(data &u8, len int) HtcRx {
	r := htc_parse(data, len)
	match r.kind {
		.ready {
			if h.stage == .idle {
				h.stage = .ready
				h.credits_seen = r.credits
			}
		}
		.connect_response {
			if h.pending == 0 || r.service_id != h.pending {
				h.bad_responses++ // nobody asked, or it answers a different service
			} else if r.status != htc_service_success {
				h.last_status = r.status
				h.pending = 0 // refused: the request is over, no endpoint is assigned
			} else if r.conn_endpoint == 0 || int(r.conn_endpoint) >= htc_endpoint_max {
				// Endpoint 0 is HTC's own and must not be reassigned (htc_process_conn_rsp).
				h.bad_responses++
				h.pending = 0
			} else {
				e := int(r.conn_endpoint)
				h.service[e] = r.service_id
				h.ul_pipe[e] = service_ul_pipe(r.service_id)
				h.dl_pipe[e] = service_dl_pipe(r.service_id)
				h.max_msg_len[e] = r.max_msg_len
				h.pending = 0
			}
		}
		else {
			h.ignored_frames++
		}
	}
	return r
}

// Build the request to connect `service`. 0 if the target is not READY, another request is still
// out, the service is unknown (it has no pipes), or `cap` is too small.
pub fn (mut h HtcHost) connect(service u16, buf &u8, cap int) int {
	if h.stage != .ready || h.pending != 0 { return 0 }
	if service_ul_pipe(service) == 0 { return 0 }
	n := htc_build_connect_service(buf, cap, service, 0)
	if n == 0 { return 0 }
	h.pending = service
	return n
}

// The endpoint the target assigned to `service`, or -1.
pub fn (h &HtcHost) endpoint_of(service u16) int {
	for e in 1 .. htc_endpoint_max {
		if h.service[e] == service { return e }
	}
	return -1
}

// Offer the credits. Only after READY, and only once at least one service is connected (credits are
// offered for the pipes those services use).
pub fn (mut h HtcHost) config_pipe(buf &u8, cap int) int {
	if h.stage != .ready || h.pending != 0 || h.endpoint_of(svc_wmi_control) < 0 { return 0 }
	n := htc_build_config_pipe(buf, cap, htc_credits_ar9271)
	if n == 0 { return 0 }
	h.stage = .configured
	return n
}

pub fn (mut h HtcHost) setup_complete(buf &u8, cap int) int {
	if h.stage != .configured { return 0 }
	n := htc_build_setup_complete(buf, cap)
	if n == 0 { return 0 }
	h.stage = .started
	return n
}
