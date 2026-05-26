package registry_tests

import "core:fmt"
import "base:intrinsics"
import "core:os"
import "core:strings"
import "core:testing"

import reg "../registry"

// ---- helpers ----------------------------------------------------------------

_make_tar_header :: proc(name: string, size: i64, type_flag: byte = '0') -> [512]u8 {
	header: [512]u8
	n := min(len(name), 99)
	copy(header[0:100], transmute([]u8)name[:n])
	copy(header[100:108], transmute([]u8)string("0000644\x00"))
	copy(header[108:116], transmute([]u8)string("0000000\x00"))
	copy(header[116:124], transmute([]u8)string("0000000\x00"))
	size_str := fmt.tprintf("%011o\x00", size)
	copy(header[124:136], transmute([]u8)size_str)
	copy(header[136:148], transmute([]u8)string("00000000000\x00"))
	copy(header[148:156], transmute([]u8)string("        "))
	header[156] = type_flag
	copy(header[257:265], transmute([]u8)string("ustar  \x00"))
	return header
}

_tar_pad :: proc(data: []u8) -> []u8 {
	if len(data) % 512 == 0 { return data }
	padded := make([]u8, (len(data)/512+1)*512, context.temp_allocator)
	copy(padded, data)
	return padded
}

@(private="file") _id_counter: int
_next_id :: proc() -> int { return int(intrinsics.atomic_add(&_id_counter, 1)) + 1 }

_write_test_tar :: proc(entries: []struct{ name: string, data: []u8 }) -> (path: string, ok: bool) {
	path = fmt.tprintf("/tmp/odin-test-tar-%d.tar", _next_id())
	fd, err := os.open(path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC)
	if err != nil { return "", false }
	defer os.close(fd)

	for e in entries {
		hdr := _make_tar_header(e.name, i64(len(e.data)))
		os.write(fd, hdr[:])
		os.write(fd, _tar_pad(e.data))
	}

	eof: [1024]u8
	os.write(fd, eof[:])
	return path, true
}

// ---- tests ------------------------------------------------------------------

@(test)
test_tar_reads_single_file :: proc(t: ^testing.T) {
	content := transmute([]u8)string("hello from tar")
	path, ok := _write_test_tar([]struct{ name: string, data: []u8 }{{"manifest.json", content}})
	if !testing.expect(t, ok, "write test tar failed") { return }
	defer os.remove(path)

	r, rok := reg.tar_open(path)
	if !testing.expect(t, rok, "tar_open failed") { return }
	defer reg.tar_close(&r)

	h, done, err := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, !done && err == nil, "expected an entry")
	testing.expect_value(t, h.name, "manifest.json")
	testing.expect_value(t, h.size, i64(len(content)))
	testing.expect_value(t, h.kind, reg.Tar_Entry_Kind.Regular)

	data, _ := reg.tar_read_data(&r, h.size, context.temp_allocator)
	testing.expect_value(t, string(data), "hello from tar")

	_, eof, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, eof, "expected EOF")
}

@(test)
test_tar_reads_oci_format_layout :: proc(t: ^testing.T) {
	// Mirrors the OCI blob layout produced by modern `docker save`:
	//   manifest.json references blobs/sha256/<hex> paths.
	fake_hex := "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890"
	blob_path := strings.concatenate([]string{"blobs/sha256/", fake_hex}, context.temp_allocator)
	manifest  := fmt.tprintf(`[{"Config":"blobs/sha256/cfghex","Layers":["%s"]}]`, blob_path)

	path, ok := _write_test_tar([]struct{ name: string, data: []u8 }{
		{"manifest.json", transmute([]u8)manifest},
		{blob_path,       transmute([]u8)string("compressed layer data")},
	})
	if !testing.expect(t, ok, "write failed") { return }
	defer os.remove(path)

	r, rok := reg.tar_open(path)
	if !testing.expect(t, rok, "tar_open failed") { return }
	defer reg.tar_close(&r)

	h1, done1, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, !done1, "expected entry 1")
	testing.expect_value(t, h1.name, "manifest.json")
	d1, _ := reg.tar_read_data(&r, h1.size, context.temp_allocator)
	testing.expect(t, strings.contains(string(d1), "blobs/sha256/"), "manifest should reference OCI blob paths")

	h2, done2, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, !done2, "expected entry 2")
	testing.expect_value(t, h2.name, blob_path)
	d2, _ := reg.tar_read_data(&r, h2.size, context.temp_allocator)
	testing.expect_value(t, string(d2), "compressed layer data")

	_, eof, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, eof, "expected EOF")
}

@(test)
test_tar_skip_data :: proc(t: ^testing.T) {
	path, ok := _write_test_tar([]struct{ name: string, data: []u8 }{
		{"skip_me.tar",  transmute([]u8)string("this should be skipped")},
		{"keep_me.json", transmute([]u8)string(`{"kept":true}`)},
	})
	if !testing.expect(t, ok, "write failed") { return }
	defer os.remove(path)

	r, rok := reg.tar_open(path)
	if !testing.expect(t, rok, "tar_open failed") { return }
	defer reg.tar_close(&r)

	h1, _, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect_value(t, h1.name, "skip_me.tar")
	reg.tar_skip_data(&r, h1.size)

	h2, done2, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, !done2, "expected second entry")
	testing.expect_value(t, h2.name, "keep_me.json")
	d, _ := reg.tar_read_data(&r, h2.size, context.temp_allocator)
	testing.expect_value(t, string(d), `{"kept":true}`)
}

@(test)
test_tar_extract_to :: proc(t: ^testing.T) {
	content := "extract this content to a file"
	tar_path, ok := _write_test_tar([]struct{ name: string, data: []u8 }{
		{"data.bin", transmute([]u8)string(content)},
	})
	if !testing.expect(t, ok, "write failed") { return }
	defer os.remove(tar_path)

	out_path := fmt.tprintf("/tmp/odin-test-extract-%d.bin", _next_id())
	defer os.remove(out_path)

	r, rok := reg.tar_open(tar_path)
	if !testing.expect(t, rok, "tar_open failed") { return }
	defer reg.tar_close(&r)

	h, done, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, !done, "expected entry")
	testing.expect_value(t, h.name, "data.bin")

	err := reg.tar_extract_to(&r, h.size, out_path)
	testing.expect(t, err == nil, "tar_extract_to failed")

	written, _ := os.read_entire_file_from_path(out_path, context.temp_allocator)
	testing.expect_value(t, string(written), content)
}

@(test)
test_tar_empty_archive :: proc(t: ^testing.T) {
	path, ok := _write_test_tar([]struct{ name: string, data: []u8 }{})
	if !testing.expect(t, ok, "write failed") { return }
	defer os.remove(path)

	r, rok := reg.tar_open(path)
	if !testing.expect(t, rok, "tar_open failed") { return }
	defer reg.tar_close(&r)

	_, done, err := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, done, "expected immediate EOF")
	testing.expect(t, err == nil, "unexpected error on empty archive")
}

@(test)
test_tar_large_data_padding :: proc(t: ^testing.T) {
	data := make([]u8, 513, context.temp_allocator)
	for &b, i in data { b = u8(i % 256) }

	path, ok := _write_test_tar([]struct{ name: string, data: []u8 }{{"big.bin", data}})
	if !testing.expect(t, ok, "write failed") { return }
	defer os.remove(path)

	r, rok := reg.tar_open(path)
	if !testing.expect(t, rok, "tar_open failed") { return }
	defer reg.tar_close(&r)

	h, done, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, !done, "expected entry")
	testing.expect_value(t, h.size, i64(513))

	read_data, _ := reg.tar_read_data(&r, h.size, context.temp_allocator)
	testing.expect_value(t, len(read_data), 513)
	testing.expect_value(t, read_data[0],   u8(0))
	testing.expect_value(t, read_data[255], u8(255))
	testing.expect_value(t, read_data[512], u8(0))

	_, eof, _ := reg.tar_next(&r, context.temp_allocator)
	testing.expect(t, eof, "expected EOF after large entry")
}
