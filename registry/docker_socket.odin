package registry

// Minimal HTTP/1.1 client over the Docker Engine Unix socket.
//
// Two entry points for callers:
//   docker_api_get  – GET an API path, return the full decoded body as []byte.
//   docker_api_save – GET an API path, stream the decoded body to a file on disk.
//
// HTTP/1.1 + "Connection: close" is used so the server signals completion by
// closing the connection.  That means the response may be chunked
// (Transfer-Encoding: chunked), so both call paths handle chunked decoding.

import "core:c"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// ── Connection ────────────────────────────────────────────────────────────────

// _docker_connect tries each candidate socket path in order and returns the
// first successfully connected file descriptor.
//
// Candidate order:
//   1. $DOCKER_HOST (unix:///path) — set by Docker Desktop, Podman, etc.
//   2. /var/run/docker.sock        — Linux default; OrbStack symlink on macOS
//   3. ~/.docker/run/docker.sock   — Docker Desktop macOS
//   4. ~/.orbstack/run/docker.sock — OrbStack macOS native path
//
// os.stat is intentionally avoided: on macOS it returns ENOTSUP for socket
// files. A successful connect() is the only check that matters anyway.
_docker_connect :: proc() -> (fd: posix.FD, ok: bool) {
	candidates: [dynamic]string
	candidates.allocator = context.temp_allocator

	// $DOCKER_HOST takes precedence when set (format: "unix:///abs/path")
	if host, _ := os.lookup_env("DOCKER_HOST", context.temp_allocator);
	   strings.has_prefix(host, "unix://") {
		append(&candidates, host[len("unix://"):])
	}

	append(&candidates, "/var/run/docker.sock")

	if home, _ := os.lookup_env("HOME", context.temp_allocator); home != "" {
		docker_path,   _ := filepath.join([]string{home, ".docker",   "run", "docker.sock"}, context.temp_allocator)
		orbstack_path, _ := filepath.join([]string{home, ".orbstack", "run", "docker.sock"}, context.temp_allocator)
		append(&candidates, docker_path)
		append(&candidates, orbstack_path)
	}

	for sock_path in candidates {
		fd = posix.socket(.UNIX, .STREAM)
		if fd < 0 { continue }

		addr: posix.sockaddr_un
		when ODIN_OS == .Darwin {
			addr.sun_len = cast(c.uchar)size_of(posix.sockaddr_un)
		}
		addr.sun_family = .UNIX
		path_bytes := transmute([]byte)sock_path
		for i in 0..<min(len(path_bytes), len(addr.sun_path) - 1) {
			addr.sun_path[i] = cast(c.char)path_bytes[i]
		}

		if posix.connect(fd, cast(^posix.sockaddr)&addr, cast(posix.socklen_t)size_of(posix.sockaddr_un)) == .OK {
			return fd, true
		}
		posix.close(fd)
	}

	log.errorf("docker_socket: no reachable Docker socket found; tried: %v", candidates[:])
	return -1, false
}

// _docker_send_get writes an HTTP/1.1 GET request for api_path to fd.
// Connection: close is required: without it Go's net/http (which backs both
// Docker Desktop and OrbStack) keeps the connection alive after the response,
// causing recv() to block forever.
_docker_send_get :: proc(fd: posix.FD, api_path: string) {
	req: string = fmt.tprintf("GET %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", api_path)
	req_bytes := transmute([]byte)req
	posix.send(fd, raw_data(req_bytes), cast(c.size_t)len(req_bytes), {})
}

// ── HTTP helpers ──────────────────────────────────────────────────────────────

// Returns the index of the first byte after \r\n\r\n, or -1.
_http_body_start :: proc(data: []byte) -> int {
	idx := strings.index(string(data), "\r\n\r\n")
	return -1 if idx < 0 else idx + 4
}

// True if the headers declare Transfer-Encoding: chunked.
_http_is_chunked :: proc(headers: string) -> bool {
	lower := strings.to_lower(headers, context.temp_allocator)
	return strings.contains(lower, "transfer-encoding: chunked")
}

// Decode a complete chunked body already held in memory.
// Returns (nil, false) on malformed input.
_http_decode_chunked :: proc(data: []byte, allocator := context.allocator) -> (decoded: []byte, ok: bool) {
	result: [dynamic]byte
	result.allocator = allocator
	pos := 0

	for pos < len(data) {
		// Chunk size line (may have extensions after ";")
		rest := string(data[pos:])
		nl := strings.index(rest, "\r\n")
		if nl < 0 { break }

		size_str := rest[:nl]
		if semi := strings.index(size_str, ";"); semi >= 0 {
			size_str = size_str[:semi]
		}
		chunk_size, _ := strconv.parse_i64(strings.trim_space(size_str), 16)
		pos += nl + 2

		if chunk_size == 0 { break }
		if pos + int(chunk_size) > len(data) { return nil, false }

		append(&result, ..data[pos : pos+int(chunk_size)])
		pos += int(chunk_size) + 2 // chunk data + trailing \r\n
	}
	return result[:], true
}

// ── Streaming chunked reader ──────────────────────────────────────────────────

// _Chunk_Reader decodes Transfer-Encoding: chunked while streaming, writing
// each decoded chunk directly to an output file.  Uses a fixed 64 KB internal
// buffer — constant memory regardless of image size.
_Chunk_Reader :: struct {
	fd:        posix.FD,
	data:      [65536]u8,
	read_pos:  int, // first valid byte
	write_pos: int, // one past last valid byte
}

_chunk_reader_init :: proc(r: ^_Chunk_Reader, fd: posix.FD, seed: []byte) {
	r.fd = fd
	n := min(len(seed), len(r.data))
	copy(r.data[:n], seed[:n])
	r.write_pos = n
}

// Fill the internal buffer from the socket, compacting first if needed.
// Returns false only when the connection is closed and the buffer is empty.
_chunk_reader_fill :: proc(r: ^_Chunk_Reader) -> bool {
	if r.read_pos == r.write_pos {
		r.read_pos  = 0
		r.write_pos = 0
	} else if r.read_pos > 0 {
		n := r.write_pos - r.read_pos
		// Destination [0,n) and source [read_pos, write_pos) — dest always starts
		// before source, so front-to-back copy is safe even if they overlap.
		copy(r.data[:n], r.data[r.read_pos:r.write_pos])
		r.read_pos  = 0
		r.write_pos = n
	}
	space := len(r.data) - r.write_pos
	if space == 0 { return true } // caller must consume before refilling
	n := posix.recv(r.fd, &r.data[r.write_pos], cast(c.size_t)space, {})
	if n <= 0 { return r.write_pos > r.read_pos }
	r.write_pos += int(n)
	return true
}

// Read a CRLF-terminated line into line_buf, stripping the terminator.
// Returns the number of bytes written into line_buf.
_chunk_reader_readline :: proc(r: ^_Chunk_Reader, line_buf: []byte) -> (n: int, ok: bool) {
	i := 0
	for {
		if r.read_pos == r.write_pos {
			if !_chunk_reader_fill(r) { return 0, false }
			if r.read_pos == r.write_pos { return 0, false }
		}
		ch := r.data[r.read_pos]
		r.read_pos += 1
		if ch == '\r' { continue }
		if ch == '\n' { return i, true }
		if i < len(line_buf) { line_buf[i] = ch; i += 1 }
	}
}

// Read exactly `size` bytes from r and write them to out_fd.
_chunk_reader_copy_n :: proc(r: ^_Chunk_Reader, out_fd: ^os.File, size: i64) -> bool {
	remaining := size
	for remaining > 0 {
		if r.read_pos == r.write_pos {
			if !_chunk_reader_fill(r) { return false }
			if r.read_pos == r.write_pos { return false }
		}
		avail     := i64(r.write_pos - r.read_pos)
		to_copy   := min(avail, remaining)
		_, err    := os.write(out_fd, r.data[r.read_pos : r.read_pos+int(to_copy)])
		if err != nil { return false }
		r.read_pos += int(to_copy)
		remaining  -= to_copy
	}
	return true
}

// Stream a chunked HTTP body to out_fd.
// initial holds any body bytes already read (overflow from the header buffer).
_stream_chunked_to_file :: proc(fd: posix.FD, initial: []byte, out_fd: ^os.File) -> bool {
	r: _Chunk_Reader
	_chunk_reader_init(&r, fd, initial)

	line_buf: [256]byte
	for {
		ln, ok := _chunk_reader_readline(&r, line_buf[:])
		if !ok { return false }

		size_str := string(line_buf[:ln])
		if semi := strings.index(size_str, ";"); semi >= 0 {
			size_str = size_str[:semi]
		}
		chunk_size, _ := strconv.parse_i64(strings.trim_space(size_str), 16)

		if chunk_size == 0 { return true } // last chunk

		if !_chunk_reader_copy_n(&r, out_fd, chunk_size) { return false }
		_chunk_reader_readline(&r, line_buf[:]) // consume trailing \r\n after chunk data
	}
}

// ── Public API ────────────────────────────────────────────────────────────────

// docker_api_get performs a GET against the Docker Engine API and returns the
// decoded response body. Returns (nil, false) on connection failure or non-200.
// Caller owns the returned slice.
docker_api_get :: proc(api_path: string, allocator := context.allocator) -> (body: []byte, ok: bool) {
	fd, connected := _docker_connect()
	if !connected { return nil, false }
	defer posix.close(fd)

	_docker_send_get(fd, api_path)

	// JSON responses are small — accumulate the full response then decode.
	raw: [dynamic]byte
	raw.allocator = context.temp_allocator
	chunk: [65536]byte
	for {
		n := posix.recv(fd, &chunk[0], size_of(chunk), {})
		if n <= 0 { break }
		append(&raw, ..chunk[:n])
	}

	if len(raw) < 12 {
		log.errorf("docker_socket: GET %s: response too short", api_path)
		return nil, false
	}

	resp := string(raw[:])
	if resp[9:12] != "200" {
		log.errorf("docker_socket: GET %s → HTTP %s", api_path, resp[9:12])
		return nil, false
	}

	body_start := _http_body_start(raw[:])
	if body_start < 0 {
		log.errorf("docker_socket: GET %s: no header terminator in response", api_path)
		return nil, false
	}

	headers  := resp[:body_start]
	raw_body := raw[body_start:]

	if _http_is_chunked(headers) {
		return _http_decode_chunked(raw_body, allocator)
	}
	body = make([]byte, len(raw_body), allocator)
	copy(body, raw_body)
	return body, true
}

// docker_api_save streams the body of a Docker Engine API GET response directly
// to out_path on disk, handling chunked encoding — constant memory usage.
// Returns false on connection failure, non-200 response, or I/O error.
docker_api_save :: proc(api_path: string, out_path: string) -> bool {
	fd, ok := _docker_connect()
	if !ok { return false }
	defer posix.close(fd)

	_docker_send_get(fd, api_path)

	// Read until we have the complete response headers.
	header_buf: [8192]byte
	header_len := 0
	body_start := -1

	for body_start < 0 {
		remaining := len(header_buf) - header_len
		if remaining == 0 {
			log.errorf("docker_socket: %s: response headers exceed %d bytes", api_path, len(header_buf))
			return false
		}
		n := posix.recv(fd, &header_buf[header_len], cast(c.size_t)remaining, {})
		if n <= 0 {
			log.errorf("docker_socket: %s: connection closed before headers complete", api_path)
			return false
		}
		header_len += int(n)

		if idx := strings.index(string(header_buf[:header_len]), "\r\n\r\n"); idx >= 0 {
			body_start = idx + 4
		}
	}

	if header_len < 12 || string(header_buf[9:12]) != "200" {
		status := "???" if header_len < 12 else string(header_buf[9:12])
		log.errorf("docker_socket: %s → HTTP %s", api_path, status)
		return false
	}

	out, open_err := os.open(out_path, os.O_WRONLY | os.O_CREATE | os.O_TRUNC)
	if open_err != nil {
		log.errorf("docker_socket: open %s: %v", out_path, open_err)
		return false
	}
	defer os.close(out)

	headers := string(header_buf[:body_start])
	initial := header_buf[body_start:header_len]

	if _http_is_chunked(headers) {
		return _stream_chunked_to_file(fd, initial, out)
	}

	// Non-chunked: flush the already-read body bytes then stream the rest.
	if len(initial) > 0 {
		if _, err := os.write(out, initial); err != nil {
			log.errorf("docker_socket: write %s: %v", out_path, err)
			return false
		}
	}
	chunk := make([]u8, 4 * 1024 * 1024)
	defer delete(chunk)
	for {
		n := posix.recv(fd, raw_data(chunk), cast(c.size_t)len(chunk), {})
		if n <= 0 { break }
		if _, err := os.write(out, chunk[:n]); err != nil {
			log.errorf("docker_socket: write %s: %v", out_path, err)
			return false
		}
	}
	return true
}
