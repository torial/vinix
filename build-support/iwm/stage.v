// SPDX-License-Identifier: ISC
// Stage the pinned, licensed Intel Wireless 7260 microcode into an image root.
// Intel's licence allows redistributing the unmodified binary provided the
// copyright notice and disclaimer accompany it, and forbids reverse
// engineering: the licence text is staged next to a copy that is never altered.
module main

import os
import crypto.sha256
import encoding.hex

// linux-firmware commit that moved the iwlwifi images under intel/iwlwifi/.
const ref = '078946281c84e8477222e51f29416439a037d83d'
const base = 'https://gitlab.com/kernel-firmware/linux-firmware/-/raw/' + ref + '/'

struct Item {
	remote string
	local  string
	sha256 string
	mode   int
}

const items = [
	Item{
		remote: 'intel/iwlwifi/iwlwifi-7260-17.ucode'
		local:  'lib/firmware/intel/iwlwifi/iwlwifi-7260-17.ucode'
		sha256: '5d81a6003df0228a497ad27f916ba2c979614b4c439b0f45a5f2873dc0607fe8'
		mode:   0o644
	},
	Item{
		remote: 'LICENCE.iwlwifi_firmware'
		local:  'usr/share/licenses/iwm/LICENCE.iwlwifi_firmware'
		sha256: '16d5040c7cf851fc693b7542e20870935b99802533ea1bfd231c377a2305e5c5'
		mode:   0o644
	},
]

fn digest(path string) string {
	bytes := os.read_bytes(path) or { return '' }
	return hex.encode(sha256.sum(bytes))
}

fn main() {
	if os.args.len != 2 {
		eprintln('Usage: stage.v STAGING_DIRECTORY')
		exit(2)
	}
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	staging := os.real_path(os.args[1])
	if staging == '/' || !os.is_dir(staging) {
		eprintln('staging must be an existing image root')
		exit(2)
	}
	cache := os.abs_path(os.getenv_opt('VINIX_IWM_BUILD_DIR') or { root + '/build/iwm' })
	os.mkdir_all(cache) or { panic(err) }
	for item in items {
		cached := cache + '/' + os.file_name(item.remote)
		if digest(cached) != item.sha256 {
			mut p := os.new_process('curl')
			p.set_args(['--fail', '--location', '--retry', '2', '--silent', '--show-error', '--output',
				cached, base + item.remote])
			p.run()
			p.wait()
			code := p.code
			p.close()
			if code != 0 { panic('curl failed for ${item.remote}') }
		}
		// A mismatch means a changed or substituted file, or a bot-check page
		// saved in place of one. Never stage it.
		if digest(cached) != item.sha256 { panic('Checksum mismatch: ' + item.remote) }
		target := staging + '/' + item.local
		os.mkdir_all(os.dir(target)) or { panic(err) }
		os.cp(cached, target) or { panic(err) }
		os.chmod(target, item.mode) or { panic(err) }
	}
	println('Staged Intel 7260 microcode and its licence.')
}
