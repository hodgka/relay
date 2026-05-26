package registry

// Minimal streaming tar reader for parsing `docker save` output.
//
// Supports: POSIX ustar format and GNU long-filename extension.
// PAX extended headers are skipped transparently.

import "core:os"
import "core:strconv"
import "core:strings"

Tar_Entry_Kind :: enum {
	Regular,
	Directory,
	GNU_Long_Name,
	PAX_Header,
	Unknown,
}

Tar_Header :: struct {
	name: string, // caller owns (cloned from the allocator passed to tar_next)
	size: i64,
	kind: Tar_Entry_Kind,
}

Tar_Reader :: struct {
	fd:        ^os.File,
	long_name: [dynamic]u8,
}

tar_open :: proc(path: string) -> (r: Tar_Reader, ok: bool) {
	fd, err := os.open(path, os.O_RDONLY)
	if err != nil { return r, false }
	r.fd = fd
	r.long_name.allocator = context.allocator
	return r, true
}

tar_close :: proc(r: ^Tar_Reader) {
	os.close(r.fd)
	delete(r.long_name)
}

// Advance to the next entry header.
// Returns (header, false, nil) on success, (_, true, nil) at EOF, (_, true, err) on error.
tar_next :: proc(r: ^Tar_Reader, allocator := context.allocator) -> (h: Tar_Header, done: bool, err: os.Error) {
	buf: [512]u8 = ---

	for {
		_, err = os.read_full(r.fd, buf[:])
		if err != nil { done = true; return }

		// Two consecutive all-zero blocks signal end-of-archive
		if buf[0] == 0 { done = true; return }

		type_flag := buf[156]

		// GNU long filename extension: the data block contains the real name
		if type_flag == 'L' {
			size := _tar_octal(buf[124:136])
			name_data := make([]u8, size, context.temp_allocator)
			_, err = os.read_full(r.fd, name_data)
			if err != nil { done = true; return }
			_tar_skip_padding(r.fd, size)

			clear(&r.long_name)
			end := int(size)
			for end > 0 && name_data[end-1] == 0 { end -= 1 }
			append(&r.long_name, ..name_data[:end])
			continue
		}

		// PAX extended headers — skip silently
		if type_flag == 'x' || type_flag == 'g' {
			size := _tar_octal(buf[124:136])
			os.seek(r.fd, (size+511)/512*512, .Current)
			continue
		}

		// Parse the name field (100 bytes, null-terminated)
		raw := string(buf[0:100])
		if null_i := strings.index_byte(raw, 0); null_i >= 0 {
			raw = raw[:null_i]
		}
		if len(r.long_name) > 0 {
			h.name = strings.clone(string(r.long_name[:]), allocator)
			clear(&r.long_name)
		} else {
			h.name = strings.clone(raw, allocator)
		}

		h.size = _tar_octal(buf[124:136])

		switch type_flag {
		case 0, '0': h.kind = .Regular
		case '5':    h.kind = .Directory
		case:        h.kind = .Unknown
		}

		return // done = false, err = nil
	}
}

// Read the current entry's data into an allocated byte slice (caller owns it).
tar_read_data :: proc(r: ^Tar_Reader, size: i64, allocator := context.allocator) -> (data: []u8, err: os.Error) {
	data = make([]u8, size, allocator)
	_, err = os.read_full(r.fd, data)
	if err != nil {
		delete(data)
		return nil, err
	}
	_tar_skip_padding(r.fd, size)
	return
}

// Skip the current entry's data without reading it.
tar_skip_data :: proc(r: ^Tar_Reader, size: i64) -> (err: os.Error) {
	blocks := (size + 511) / 512
	_, err = os.seek(r.fd, blocks*512, .Current)
	return
}

// Stream the current entry's data to a file on disk (no large heap allocation).
tar_extract_to :: proc(r: ^Tar_Reader, size: i64, out_path: string) -> (err: os.Error) {
	chunk_size :: 4 * 1024 * 1024
	buf := make([]u8, min(int(size), chunk_size))
	defer delete(buf)

	out, open_err := os.open(out_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC)
	if open_err != nil { return open_err }
	defer os.close(out)

	remaining := size
	for remaining > 0 {
		to_read := min(i64(len(buf)), remaining)
		n, read_err := os.read_full(r.fd, buf[:to_read])
		if read_err != nil { return read_err }
		remaining -= i64(n)
		_, write_err := os.write(out, buf[:n])
		if write_err != nil { return write_err }
	}
	_tar_skip_padding(r.fd, size)
	return
}

// ---- internal helpers -------------------------------------------------------

_tar_octal :: proc(raw: []u8) -> i64 {
	s := string(raw)
	end := 0
	for end < len(s) && s[end] != 0 && s[end] != ' ' { end += 1 }
	v, _ := strconv.parse_i64(strings.trim_space(s[:end]), 8)
	return v
}

_tar_skip_padding :: proc(fd: ^os.File, size: i64) {
	padding := (512 - size%512) % 512
	if padding > 0 {
		os.seek(fd, padding, .Current)
	}
}
