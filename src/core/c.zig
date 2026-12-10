pub const Dec = opaque {};
pub const Dev = opaque {};
pub const Enc = opaque {};

pub extern fn pq_dec_open(path: [*:0]const u8, out: *?*Dec) c_int;
pub extern fn pq_dec_total_frames(d: *Dec) i64;
pub extern fn pq_dec_read(d: *Dec, out: [*]i16, frames: u32, got: *u32) c_int;
pub extern fn pq_dec_close(d: *Dec) void;

pub const AudioCb = *const fn (user: ?*anyopaque, out: [*]i16, frames: u32) callconv(.c) void;
pub extern fn pq_dev_open(cb: AudioCb, user: ?*anyopaque, use_null: c_int, out: *?*Dev) c_int;
pub extern fn pq_dev_start(d: *Dev) c_int;
pub extern fn pq_dev_stop(d: *Dev) c_int;
pub extern fn pq_dev_close(d: *Dev) void;

pub extern fn pq_enc_open(path: [*:0]const u8, bitrate: c_int, out: *?*Enc) c_int;
pub extern fn pq_enc_write(e: *Enc, pcm: [*]const i16, frames: u32) c_int;
pub extern fn pq_enc_close(e: *Enc) c_int;

pub extern fn pq_probe_frames(path: [*:0]const u8) i64;
pub extern fn pq_local_hms(unix_s: i64, h: *c_int, m: *c_int, s: *c_int) c_int;
pub extern fn pq_tty_raw() ?*anyopaque;
pub extern fn pq_tty_restore(saved: ?*anyopaque) void;
pub extern fn pq_tty_cols() c_int;
