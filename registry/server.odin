package registry

// Docker Registry v2 HTTP server.
//
// Endpoints:
//   GET  /v2/                          – API version check (ping)
//   GET  /v2/<name>/manifests/<ref>    – serve image manifest (by tag or digest)
//   HEAD /v2/<name>/manifests/<ref>    – manifest existence + size check
//   GET  /v2/<name>/blobs/<digest>     – serve layer / config blob
//   HEAD /v2/<name>/blobs/<digest>     – blob existence + size check

import "core:fmt"
import "core:io"
import "core:log"
import "core:net"
import "core:os"

import http "../vendor/odin-http"

Server_Ctx :: struct {
	store: ^Store,
}

serve_registry :: proc(store: ^Store, port: int) {
	ctx := new(Server_Ctx)
	ctx.store = store
	defer free(ctx)

	router: http.Router
	http.router_init(&router)

	// ping — Docker checks this first to confirm we speak Registry v2
	{
		h: http.Handler
		h.user_data = ctx
		h.handle    = _handle_ping
		http.route_get(&router, "/v2/", h)
		http.route_get(&router, "/v2", h)
	}
	// get_manifest — returns the manifest JSON for a given image:tag or image@digest
	{
		h: http.Handler
		h.user_data = ctx
		h.handle    = _handle_manifest_get
		http.route_get(&router, "/v2/(.+)/manifests/([^/]+)", h)
	}
	// head_manifest — Docker checks manifest size/digest before deciding what to pull
	{
		h: http.Handler
		h.user_data = ctx
		h.handle    = _handle_manifest_head
		http.route_head(&router, "/v2/(.+)/manifests/([^/]+)", h)
	}
	// get_blob — streams a layer or config blob by its sha256 digest
	{
		h: http.Handler
		h.user_data = ctx
		h.handle    = _handle_blob_get
		http.route_get(&router, "/v2/(.+)/blobs/(.+)", h)
	}
	// head_blob — Docker checks which blobs it already has before pulling
	{
		h: http.Handler
		h.user_data = ctx
		h.handle    = _handle_blob_head
		http.route_head(&router, "/v2/(.+)/blobs/(.+)", h)
	}

	// Catch-all 404
	http.route_all(&router, "(.*)", http.handler(proc(req: ^http.Request, res: ^http.Response) {
		res.status = .Not_Found
		http.body_set(res, `{"errors":[{"code":"NOT_FOUND"}]}`)
		http.respond(res)
	}))

	opts                     := http.Default_Server_Opts
	opts.redirect_head_to_get = false // we handle HEAD explicitly for efficiency

	s: http.Server
	http.server_shutdown_on_interrupt(&s)

	endpoint := net.Endpoint{
		address = net.IP4_Any,
		port    = port,
	}

	log.infof("server: listening on 0.0.0.0:%d", port)
	handler := http.router_handler(&router)
	if err := http.listen_and_serve(&s, handler, endpoint, opts); err != nil {
		log.errorf("server stopped: %v", err)
	}
}

// ---- handlers ---------------------------------------------------------------

_handle_ping :: proc(h: ^http.Handler, req: ^http.Request, res: ^http.Response) {
	http.headers_set_unsafe(&res.headers, "docker-distribution-api-version", "registry/2.0")
	http.headers_set_unsafe(&res.headers, "content-type", "application/json")
	res.status = .OK
	http.body_set(res, "{}")
	http.respond(res)
}

_handle_manifest_get :: proc(h: ^http.Handler, req: ^http.Request, res: ^http.Response) {
	ctx  := (^Server_Ctx)(h.user_data)
	name := req.url_params[0]
	ref  := req.url_params[1]

	data, media_type, digest, err := store_get_manifest(ctx.store, name, ref)
	defer delete(data)

	if err != .None {
		_respond_registry_error(res, .Not_Found, "MANIFEST_UNKNOWN", "manifest unknown")
		return
	}

	res.status = .OK
	http.headers_set_unsafe(&res.headers, "content-type",                        media_type)
	http.headers_set_unsafe(&res.headers, "docker-content-digest",               digest)
	http.headers_set_unsafe(&res.headers, "docker-distribution-api-version",     "registry/2.0")
	http.headers_set_unsafe(&res.headers, "content-length",                      fmt.tprintf("%d", len(data)))
	http.body_set(res, data)
	http.respond(res)
}

_handle_manifest_head :: proc(h: ^http.Handler, req: ^http.Request, res: ^http.Response) {
	ctx  := (^Server_Ctx)(h.user_data)
	name := req.url_params[0]
	ref  := req.url_params[1]

	data, media_type, digest, err := store_get_manifest(ctx.store, name, ref)
	defer delete(data)

	if err != .None {
		_respond_registry_error(res, .Not_Found, "MANIFEST_UNKNOWN", "manifest unknown")
		return
	}

	res.status = .OK
	http.headers_set_unsafe(&res.headers, "content-type",           media_type)
	http.headers_set_unsafe(&res.headers, "docker-content-digest",  digest)
	http.headers_set_unsafe(&res.headers, "content-length",         fmt.tprintf("%d", len(data)))
	http.respond(res)
}

_handle_blob_get :: proc(h: ^http.Handler, req: ^http.Request, res: ^http.Response) {
	ctx    := (^Server_Ctx)(h.user_data)
	digest := req.url_params[1]

	ref, err := store_get_blob(ctx.store, digest)
	if err != .None {
		_respond_registry_error(res, .Not_Found, "BLOB_UNKNOWN", "blob unknown")
		return
	}

	fd, open_err := os.open(ref.path, os.O_RDONLY)
	if open_err != nil {
		log.errorf("blob GET %s: open %s: %v", digest, ref.path, open_err)
		res.status = .Internal_Server_Error
		http.respond(res)
		return
	}
	defer os.close(fd)

	res.status = .OK
	http.headers_set_unsafe(&res.headers, "content-type",                    "application/octet-stream")
	http.headers_set_unsafe(&res.headers, "docker-content-digest",           digest)
	http.headers_set_unsafe(&res.headers, "docker-distribution-api-version", "registry/2.0")
	http.headers_set_unsafe(&res.headers, "content-length", fmt.tprintf("%d", ref.size))

	// Stream the file in 4 MB reads directly to the chunked HTTP response.
	rw: http.Response_Writer
	w := http.response_writer_init(&rw, res, nil)
	defer io.close(w)

	read_buf := make([]byte, 4 * 1024 * 1024, context.temp_allocator)
	for {
		n, read_err := os.read(fd, read_buf[:])
		if n > 0 {
			if _, werr := io.write(w, read_buf[:n]); werr != nil {
				log.errorf("blob GET %s: write error: %v", digest, werr)
				return
			}
		}
		if read_err != nil { break }
	}
}

_handle_blob_head :: proc(h: ^http.Handler, req: ^http.Request, res: ^http.Response) {
	ctx    := (^Server_Ctx)(h.user_data)
	digest := req.url_params[1]

	ref, err := store_get_blob(ctx.store, digest)
	if err != .None {
		_respond_registry_error(res, .Not_Found, "BLOB_UNKNOWN", "blob unknown")
		return
	}

	res.status = .OK
	http.headers_set_unsafe(&res.headers, "content-type",          "application/octet-stream")
	http.headers_set_unsafe(&res.headers, "docker-content-digest", digest)
	http.headers_set_unsafe(&res.headers, "content-length",        fmt.tprintf("%d", ref.size))
	http.respond(res)
}

_respond_registry_error :: proc(res: ^http.Response, status: http.Status, code: string, message: string) {
	res.status = status
	http.headers_set_unsafe(&res.headers, "content-type", "application/json")
	body := fmt.tprintf(`{"errors":[{"code":"%s","message":"%s"}]}`, code, message)
	http.body_set(res, body)
	http.respond(res)
}
