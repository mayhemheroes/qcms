// qcms_kat — a small standalone Known-Answer-Test (KAT) driving qcms's real ICC-profile parsing +
// color transform pipeline through the SAME public c_bindings entry points the fuzz harness uses
// (qcms_profile_from_path / qcms_profile_get_color_space / qcms_profile_get_rendering_intent /
// qcms_transform_create / qcms_transform_data). It is the behavioral oracle mayhem/test.sh asserts
// against: feed a FIXED, valid ICC profile shipped in the repo, derive concrete values from it
// (the ICC header's colour-space signature + rendering intent, and a transformed pixel), and PRINT
// them on one line for test.sh to `grep` against a known-good constant computed once, ahead of time.
//
// Why this proves real behavior (anti-reward-hacking, SPEC §6.3): a no-op/`exit(0)` neuter, a
// stubbed parser, or a broken transform changes or blanks this output — it cannot silently pass by
// merely exiting 0. The color-space/intent fields come straight from the ICC header (deterministic,
// no floating-point/SIMD-path variance); the transformed pixel exercises the numeric pipeline too.
use std::ffi::CString;

use qcms::c_bindings::{
    qcms_profile_from_path, qcms_profile_get_color_space, qcms_profile_get_rendering_intent,
    qcms_profile_release, qcms_profile_sRGB, qcms_transform_create, qcms_transform_data,
    qcms_transform_release,
};
use qcms::DataType::RGB8;

fn main() {
    let path = std::env::args()
        .nth(1)
        .expect("usage: qcms_kat <path-to-icc-profile>");
    let cpath = CString::new(path.clone()).expect("path has no interior NUL");

    unsafe {
        let src_profile = qcms_profile_from_path(cpath.as_ptr());
        assert!(
            !src_profile.is_null(),
            "qcms failed to parse the fixed ICC profile at {}",
            path
        );

        let dst_profile = qcms_profile_sRGB();
        assert!(!dst_profile.is_null(), "qcms_profile_sRGB() returned null");

        // Derived values straight from the parsed ICC header — deterministic, no float/SIMD variance.
        let color_space = qcms_profile_get_color_space(&*src_profile);
        let intent = qcms_profile_get_rendering_intent(&*src_profile);

        // Exercise the actual transform pipeline too: build a real src->sRGB transform and run it
        // over a fixed pixel buffer, mirroring what fuzz_target_qcms.rs does with a parsed profile.
        let transform = qcms_transform_create(&*src_profile, RGB8, &*dst_profile, RGB8, intent);
        assert!(!transform.is_null(), "qcms_transform_create returned null");

        const N: usize = 4; // 4 RGB8 pixels
        let src: [u8; N * 3] = [
            0x7F, 0x40, 0x20, 0x00, 0x80, 0xFF, 0x10, 0x20, 0x30, 0xC0, 0xB0, 0x90,
        ];
        let mut dst = [0u8; N * 3];
        qcms_transform_data(
            &*transform,
            src.as_ptr() as *const _,
            dst.as_mut_ptr() as *mut _,
            N,
        );

        qcms_transform_release(transform);
        qcms_profile_release(dst_profile);
        qcms_profile_release(src_profile);

        let mut hex = String::with_capacity(dst.len() * 2);
        for b in dst.iter() {
            hex.push_str(&format!("{:02x}", b));
        }

        // Single-line, grep-able summary. test.sh asserts the EXACT string.
        println!(
            "QCMS_KAT color_space=0x{:08x} intent={} transform_out={}",
            color_space, intent as i32, hex
        );
    }
}
