package registry_tests

// Integration tests for the Registry v2 HTTP server.
// Launches relay as a subprocess, hits it with curl.

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

Test_Server :: struct {
	port:    int,
	process: os.Process,
}

test_server_start :: proc(t: ^testing.T, port: int) -> (srv: Test_Server, ok: bool) {
	cache_dir := fmt.tprintf("/tmp/odin-test-cache-%d", port)
	_ = os.make_directory_all(fmt.tprintf("%s/blobs", cache_dir))
	_ = os.make_directory_all(fmt.tprintf("%s/manifests", cache_dir))

	exe_path := _find_relay_exe()
	if exe_path == "" {
		log.warn("relay binary not found; skipping server test (run `make build` first)")
		return srv, false
	}

	p, perr := os.process_start(os.Process_Desc{
		command = []string{exe_path, "serve", "--port", fmt.tprintf("%d", port), "--cache-dir", cache_dir},
	})
	if perr != nil {
		testing.expectf(t, false, "could not start server: %v", perr)
		return srv, false
	}

	time.sleep(400 * time.Millisecond)
	srv = Test_Server{port = port, process = p}
	return srv, true
}

test_server_stop :: proc(srv: Test_Server) {
	_ = os.process_kill(srv.process)
	_, _ = os.process_wait(srv.process)
}

_curl :: proc(url: string, method: string = "GET") -> (status: int, body: string, headers: string) {
	state, stdout, _, err := os.process_exec(os.Process_Desc{
		command = []string{"curl", "-s", "-D", "-", "-X", method, "--max-time", "5", url},
	}, context.allocator)
	defer delete(stdout)
	if err != nil || state.exit_code != 0 { return 0, "", "" }

	raw := string(stdout)
	if sep_i := strings.index(raw, "\r\n\r\n"); sep_i >= 0 {
		headers = raw[:sep_i]; body = raw[sep_i+4:]
	} else if sep_i := strings.index(raw, "\n\n"); sep_i >= 0 {
		headers = raw[:sep_i]; body = raw[sep_i+2:]
	} else {
		headers = raw
	}

	first_line := headers
	if i := strings.index(headers, "\r\n"); i >= 0 { first_line = headers[:i] } else
	if i := strings.index(headers, "\n");   i >= 0 { first_line = headers[:i] }

	parts := strings.fields(first_line, context.temp_allocator)
	if len(parts) >= 2 {
		status, _ = strconv.parse_int(parts[1])
	}
	return
}

_find_relay_exe :: proc() -> string {
	candidates := [3]string{"./relay", "../relay", "../../relay"}
	for path in candidates {
		if _, err := os.stat(path, context.temp_allocator); err == nil { return path }
	}
	return ""
}

// ---- tests ------------------------------------------------------------------

@(test)
test_server_ping :: proc(t: ^testing.T) {
	srv, ok := test_server_start(t, 15100)
	if !ok { return }
	defer test_server_stop(srv)

	status, body, headers := _curl(fmt.tprintf("http://localhost:%d/v2/", srv.port))
	testing.expect_value(t, status, 200)
	testing.expect(t, body == "{}" || strings.contains(body, "{"), "expected JSON body")
	testing.expect(t, strings.contains(headers, "registry/2.0"), "missing api-version header")
}

@(test)
test_server_unknown_manifest_returns_404 :: proc(t: ^testing.T) {
	srv, ok := test_server_start(t, 15101)
	if !ok { return }
	defer test_server_stop(srv)

	status, body, _ := _curl(fmt.tprintf("http://localhost:%d/v2/does-not-exist/manifests/latest", srv.port))
	testing.expect_value(t, status, 404)
	testing.expect(t, strings.contains(body, "MANIFEST_UNKNOWN"), "expected MANIFEST_UNKNOWN")
}

@(test)
test_server_unknown_blob_get_returns_404 :: proc(t: ^testing.T) {
	srv, ok := test_server_start(t, 15102)
	if !ok { return }
	defer test_server_stop(srv)

	fake := "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	status, body, _ := _curl(fmt.tprintf("http://localhost:%d/v2/some/image/blobs/%s", srv.port, fake))
	testing.expect_value(t, status, 404)
	testing.expect(t, strings.contains(body, "BLOB_UNKNOWN"), "expected BLOB_UNKNOWN")
}

@(test)
test_server_unknown_blob_head_returns_404 :: proc(t: ^testing.T) {
	srv, ok := test_server_start(t, 15103)
	if !ok { return }
	defer test_server_stop(srv)

	fake := "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	status, _, _ := _curl(fmt.tprintf("http://localhost:%d/v2/some/image/blobs/%s", srv.port, fake), "HEAD")
	testing.expect_value(t, status, 404)
}

@(test)
test_server_unknown_path_returns_404 :: proc(t: ^testing.T) {
	srv, ok := test_server_start(t, 15104)
	if !ok { return }
	defer test_server_stop(srv)

	status, _, _ := _curl(fmt.tprintf("http://localhost:%d/not-a-registry-path", srv.port))
	testing.expect_value(t, status, 404)
}
