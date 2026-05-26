package registry_tests

import "core:testing"

import reg "../registry"

// ---- bytes_to_hex -----------------------------------------------------------

@(test)
test_bytes_to_hex_empty :: proc(t: ^testing.T) {
	result := reg.bytes_to_hex([]byte{}, context.temp_allocator)
	testing.expect_value(t, result, "")
}

@(test)
test_bytes_to_hex_single_byte :: proc(t: ^testing.T) {
	testing.expect_value(t, reg.bytes_to_hex([]byte{0x00}, context.temp_allocator), "00")
	testing.expect_value(t, reg.bytes_to_hex([]byte{0xff}, context.temp_allocator), "ff")
	testing.expect_value(t, reg.bytes_to_hex([]byte{0x0f}, context.temp_allocator), "0f")
	testing.expect_value(t, reg.bytes_to_hex([]byte{0xf0}, context.temp_allocator), "f0")
	testing.expect_value(t, reg.bytes_to_hex([]byte{0xab}, context.temp_allocator), "ab")
}

@(test)
test_bytes_to_hex_multi :: proc(t: ^testing.T) {
	testing.expect_value(t, reg.bytes_to_hex([]byte{0xde, 0xad, 0xbe, 0xef}, context.temp_allocator), "deadbeef")
	testing.expect_value(t,
		reg.bytes_to_hex([]byte{0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef}, context.temp_allocator),
		"0123456789abcdef")
}

// ---- bytes_sha256_hex -------------------------------------------------------

@(test)
test_sha256_empty :: proc(t: ^testing.T) {
	got := reg.bytes_sha256_hex([]byte{}, context.temp_allocator)
	testing.expect_value(t, got, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
}

@(test)
test_sha256_abc :: proc(t: ^testing.T) {
	got := reg.bytes_sha256_hex(transmute([]byte)string("abc"), context.temp_allocator)
	testing.expect_value(t, got, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
}

@(test)
test_sha256_deterministic :: proc(t: ^testing.T) {
	data := transmute([]byte)string("reproducible")
	a := reg.bytes_sha256_hex(data, context.temp_allocator)
	b := reg.bytes_sha256_hex(data, context.temp_allocator)
	testing.expect(t, a == b, "sha256 is not deterministic")
}

// ---- digest_hex / digest_full -----------------------------------------------

@(test)
test_digest_hex_strips_prefix :: proc(t: ^testing.T) {
	testing.expect_value(t, reg.digest_hex("sha256:abc123"), "abc123")
}

@(test)
test_digest_hex_already_bare :: proc(t: ^testing.T) {
	testing.expect_value(t, reg.digest_hex("abc123"), "abc123")
}

@(test)
test_digest_hex_empty :: proc(t: ^testing.T) {
	testing.expect_value(t, reg.digest_hex(""), "")
}

@(test)
test_digest_full_adds_prefix :: proc(t: ^testing.T) {
	got := reg.digest_full("abc123", context.temp_allocator)
	testing.expect_value(t, got, "sha256:abc123")
}

@(test)
test_digest_full_empty :: proc(t: ^testing.T) {
	got := reg.digest_full("", context.temp_allocator)
	testing.expect_value(t, got, "sha256:")
}

@(test)
test_digest_roundtrip :: proc(t: ^testing.T) {
	hex  := "deadbeefcafe"
	full := reg.digest_full(hex, context.temp_allocator)
	back := reg.digest_hex(full)
	testing.expect_value(t, back, hex)
}
