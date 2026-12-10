// SPDX-License-Identifier: ISC
// v run tests/ath9k_htc/run.v
// Optional controls (without them the run says so, in words, below):
//   VINIX_AR9271_FW=<htc_9271-1.4.0.fw>   run the firmware plan against the real image
//   ATH9K_SRC=<dir with Linux 6.6 ath9k hif_usb.h htc_hst.h wmi.h>   check every constant against it
module main

import os

fn main() {
	// A passing V test prints nothing, so a skipped control would look green. Say so here.
	fw := os.getenv('VINIX_AR9271_FW')
	if fw == '' {
		eprintln('NOTE: VINIX_AR9271_FW is not set. The firmware plan was NOT run against the real image; only synthetic images were tested.')
	} else if !os.exists(fw) {
		eprintln('ERROR: VINIX_AR9271_FW=${fw} does not exist; refusing to report a result.')
		exit(2)
	} else {
		eprintln('Real-image control enabled: ${fw}')
	}
	src := os.getenv('ATH9K_SRC')
	if src == '' {
		eprintln('NOTE: ATH9K_SRC is not set. The constants were NOT checked against the Linux source; they are only as right as their transcription.')
	} else if !os.exists(src + '/wmi.h') || !os.exists(src + '/htc_hst.h') || !os.exists(src + '/hif_usb.h') {
		eprintln('ERROR: ATH9K_SRC=${src} lacks wmi.h, htc_hst.h or hif_usb.h; refusing to report a result.')
		exit(2)
	} else {
		eprintln('Source cross-check enabled: ${src}')
	}
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	work := os.join_path(os.temp_dir(), 'vinix-ath9k-${os.getpid()}')
	os.mkdir_all(work) or { panic(err) }
	defer { os.rmdir_all(work) or {} }
	// Every driver file and every test file except this runner and the mutant runner, copied by
	// pattern: listing names by hand lets a new file be forgotten, copying by pattern cannot.
	mut copied := 0
	for name in os.ls(root + '/kernel/dev/ath9k_htc') or { panic(err) } {
		if !name.ends_with('.v') || name.starts_with('platform_') { continue }
		os.cp(root + '/kernel/dev/ath9k_htc/' + name, work + '/' + name) or { panic(err) }
		copied++
	}
	for name in os.ls(root + '/tests/ath9k_htc') or { panic(err) } {
		if !name.ends_with('.v') || name == 'run.v' || name == 'mutants.v' { continue }
		os.cp(root + '/tests/ath9k_htc/' + name, work + '/' + name) or { panic(err) }
		copied++
	}
	if copied < 8 {
		eprintln('ERROR: only ${copied} source files found; refusing to report a result.')
		exit(2)
	}
	os.write_file(work + '/v.mod', "Module { name: 'ath9k_htc_fixture' }") or { panic(err) }
	mut p := os.new_process(os.getenv_opt('V') or { @VEXE })
	p.set_args(['-nocache', '-gc', 'none', '-manualfree', '-cc', 'clang', 'test', work])
	p.run()
	p.wait()
	code := p.code
	p.close()
	exit(code)
}
