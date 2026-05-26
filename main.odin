package main

import "core:flags"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "registry"

DEFAULT_PORT      :: 5050
DEFAULT_CACHE_DIR :: "~/.cache/relay"

Command :: struct {
	name:    string,
	summary: string,
	run:     proc(),
}

COMMANDS :: []Command{
	{"serve", "Start the Registry v2 server on the laptop",       cmd_serve},
	{"list",  "List images available in the local Docker daemon", cmd_list},
	{"push",  "Push an image to a device via SSH reverse tunnel", cmd_push},
	{"pull",  "Pull from relay (run on the target device)",       cmd_pull},
}

main :: proc() {
	when ODIN_DEBUG {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		context.allocator = mem.tracking_allocator(&track)
		defer {
			if len(track.allocation_map) > 0 {
				fmt.eprintf("\n=== %v allocations not freed ===\n", len(track.allocation_map))
				for _, entry in track.allocation_map {
					fmt.eprintf("  %v bytes @ %v\n", entry.size, entry.location)
				}
			}
			if len(track.bad_free_array) > 0 {
				fmt.eprintf("\n=== %v bad frees ===\n", len(track.bad_free_array))
				for entry in track.bad_free_array {
					fmt.eprintf("  %p @ %v\n", entry.memory, entry.location)
				}
			}
			mem.tracking_allocator_destroy(&track)
		}
	}

	context.logger = log.create_console_logger(.Info)
	defer log.destroy_console_logger(context.logger)

	if len(os.args) <2 {
		_top_level_usage()
		os.exit(1)
	}
	
	dispatch := make(map[string]proc(), len(COMMANDS), context.temp_allocator)
	for cmd in COMMANDS { dispatch[cmd.name] = cmd.run }

	arg := os.args[1]
	if run, ok := dispatch[arg]; ok {
		run()
		return
	}
	if arg == "help" || arg == "-h" || arg == "--help" || arg == "-help" {
		_top_level_usage()
	} else {
		fmt.fprintf(os.stderr, "Unknown command: %q\n\n", arg)
		_top_level_usage()
		os.exit(1)
	}
}

cmd_serve :: proc() {
	Flags :: struct {
		port:      int    `args:"name=port"      usage:"Port to listen on."`,
		cache_dir: string `args:"name=cache-dir" usage:"Directory for prepared layer blobs."`,
	}

	opts := Flags{
		port      = DEFAULT_PORT,
		cache_dir = expand_home(DEFAULT_CACHE_DIR),
	}
	_parse_subcommand(&opts, "serve")

	store := registry.store_init(opts.cache_dir)
	registry.serve_registry(&store, opts.port)
}

cmd_push :: proc() {
	Flags :: struct {
		image: string `args:"pos=0,required" usage:"Image to push (e.g. dustynv/ros:humble-ros-base-l4t-r35.4.1)."`,
		to:    string `args:"required"       usage:"SSH target of the device (e.g. pi@192.168.1.25)."`,
		port:  int    `args:"name=port"      usage:"Local registry port (must be free on both ends)."`,
	}

	opts := Flags{port = DEFAULT_PORT}
	_parse_subcommand(&opts, "push")

	port_str := fmt.tprintf("%d", opts.port)

	// 1. Pre-warm the image cache (docker save + layer compression).
	//    This must complete before the server starts so the manifest is
	//    ready instantly when Docker requests it — Docker's client will
	//    timeout if we do this on-demand during the pull.
	fmt.printf("Preparing %s (this may take a while for large images)…\n", opts.image)
	cache_dir := expand_home(DEFAULT_CACHE_DIR)
	store := registry.store_init(cache_dir)
	image_name, image_ref := _split_image_ref(opts.image)
	warmup_data, _, _, warmup_err := registry.store_get_manifest(&store, image_name, image_ref)
	delete(warmup_data)
	if warmup_err != .None {
		fmt.fprintf(os.stderr, "error: could not prepare %s: %v\n", opts.image, warmup_err)
		fmt.fprintf(os.stderr, "Is the image available in your local Docker daemon? Run: docker image ls\n")
		os.exit(1)
	}
	fmt.printf("Image prepared. Starting transfer…\n")

	// 2. Start the local registry server.
	server_proc, serr := os.process_start(os.Process_Desc{
		command = []string{os.args[0], "serve", "--port", port_str},
	})
	if serr != nil {
		fmt.fprintf(os.stderr, "failed to start registry server: %v\n", serr)
		os.exit(1)
	}

	// 3. Open a reverse SSH tunnel: device's localhost:<port> → our localhost:<port>.
	//    The device's daemon.json must list "localhost:<port>" in insecure-registries.
	tunnel_spec := fmt.tprintf("%s:localhost:%s", port_str, port_str)
	tunnel_proc, terr := os.process_start(os.Process_Desc{
		command = []string{"ssh", "-N", "-R", tunnel_spec, opts.to},
	})
	if terr != nil {
		_ = os.process_kill(server_proc)
		_, _ = os.process_wait(server_proc)
		fmt.fprintf(os.stderr, "failed to open SSH tunnel: %v\n", terr)
		os.exit(1)
	}

	success := _run_push_via_tunnel(opts.to, opts.image, opts.port)

	_ = os.process_kill(tunnel_proc)
	_, _ = os.process_wait(tunnel_proc)
	_ = os.process_kill(server_proc)
	_, _ = os.process_wait(server_proc)

	if !success { os.exit(1) }
	fmt.printf("Done. %s is now available on %s\n", opts.image, opts.to)
}

cmd_list :: proc() {
	images := registry.docker_list_images()
	defer delete(images)
	if len(images) == 0 {
		fmt.println("No images found.")
		return
	}
	fmt.println("Images available to serve:")
	for img in images {
		fmt.printf("  %s\n", img)
	}
}

cmd_pull :: proc() {
	Flags :: struct {
		image: string `args:"pos=0,required" usage:"Image to pull (e.g. dustynv/ros:noetic-ros-base-l4t-r35.4.1)."`,
		from:  string `args:"required"       usage:"Registry host:port to pull from (e.g. 192.168.55.100:5000)."`,
	}

	opts: Flags
	_parse_subcommand(&opts, "pull")

	print_insecure_registry_hint(opts.from)

	full_ref := fmt.tprintf("%s/%s", opts.from, opts.image)
	fmt.printf("Pulling %s …\n", full_ref)

	state, _, stderr, err := os.process_exec(os.Process_Desc{
		command = []string{"docker", "pull", full_ref},
	}, context.allocator)
	defer delete(stderr)

	if err != nil || state.exit_code != 0 {
		fmt.fprintf(os.stderr, "docker pull failed:\n%s\n", string(stderr))
		os.exit(1)
	}

	fmt.printf("Done. Image available as: %s\n", full_ref)
}

_run_push_via_tunnel :: proc(ssh_target: string, image: string, port: int) -> bool {
	// Wait for both server and tunnel to be ready.
	fmt.printf("Starting registry server and SSH tunnel on port %d…\n", port)
	if !_wait_for_server(port) {
		fmt.fprintln(os.stderr, "error: registry server did not start in time")
		return false
	}
	if !_wait_for_tunnel(ssh_target, port) {
		fmt.fprintln(os.stderr, "error: SSH tunnel did not become ready in time")
		return false
	}

	// Trigger docker pull on the device. The tunnel makes the image appear at
	// localhost:<port> from the device's perspective. Wire stdout/stderr through
	// so Docker's per-layer progress is visible in the terminal.
	fmt.printf("Pushing %s → %s\n", image, ssh_target)
	image_ref := fmt.tprintf("localhost:%d/%s", port, image)
	push_proc, ssh_err := os.process_start(os.Process_Desc{
		command = []string{"ssh", ssh_target, fmt.tprintf("docker pull %s", image_ref)},
		stdout  = os.stdout,
		stderr  = os.stderr,
	})
	if ssh_err != nil {
		fmt.fprintf(os.stderr, "error: could not start ssh: %v\n", ssh_err)
		return false
	}

	state, wait_err := os.process_wait(push_proc)
	if wait_err != nil || state.exit_code != 0 {
		fmt.fprintf(os.stderr, "push to %s failed (exit %d)\n", ssh_target, state.exit_code)
		return false
	}
	return true
}

// Split "name:tag" or "registry/name:tag" into (name, tag).
// Tag defaults to "latest" if absent.
_split_image_ref :: proc(image: string) -> (name: string, ref: string) {
	if colon := strings.last_index(image, ":"); colon >= 0 {
		return image[:colon], image[colon+1:]
	}
	return image, "latest"
}

// Poll localhost:<port>/v2/ up to 6 seconds for a 200 response.
_wait_for_server :: proc(port: int) -> bool {
	for _ in 0..<30 {
		time.sleep(200 * time.Millisecond)
		ep := net.Endpoint{address = net.IP4_Loopback, port = port}
		sock, err := net.dial_tcp_from_endpoint(ep)
		if err != nil { continue }
		req: string = "GET /v2/ HTTP/1.0\r\nHost: localhost\r\n\r\n"
		net.send_tcp(sock, transmute([]byte)req)
		buf: [256]byte
		n, _ := net.recv_tcp(sock, buf[:])
		net.close(sock)
		// HTTP response status line: "HTTP/1.x 200 …" — bytes [9:12] are the code.
		if n >= 12 && string(buf[9:12]) == "200" { return true }
	}
	return false
}

// Poll the SSH reverse tunnel up to 6 seconds.
_wait_for_tunnel :: proc(ssh_target: string, port: int) -> bool {
	check_cmd := fmt.tprintf("bash -c 'exec 3<>/dev/tcp/localhost/%d 2>/dev/null'", port)
	for _ in 0..<30 {
		time.sleep(200 * time.Millisecond)
		state, _, _, err := os.process_exec(os.Process_Desc{
			command = []string{"ssh", ssh_target, check_cmd},
		}, context.allocator)
		if err == nil && state.exit_code == 0 { return true }
	}
	return false
}



// Parse subcommand flags from os.args[2:].
// On error or --help, prints usage and exits.
_parse_subcommand :: proc(model: ^$T, subcmd: string) {
	args: []string
	if len(os.args) > 2 { args = os.args[2:] }

	program := fmt.tprintf("%s %s", filepath.base(os.args[0]), subcmd)
	err := flags.parse(model, args, .Unix)
	if err != nil {
		flags.print_errors(type_of(model^), err, program, .Unix)
		_, was_help := err.(flags.Help_Request)
		os.exit(0 if was_help else 2)
	}
}

// Check the local daemon.json and print setup instructions if host is missing.
// Intended to run on the device — reads the device's own /etc/docker/daemon.json.
print_insecure_registry_hint :: proc(host: string) {
	daemon_json :: "/etc/docker/daemon.json"
	raw, err := os.read_entire_file_from_path(daemon_json, context.temp_allocator)
	if err == nil && strings.contains(string(raw), host) { return }

	fmt.fprintf(os.stderr,
		"\nNOTE: ensure %q is in insecure-registries.\n"+
		"  echo '{\"insecure-registries\":[\"%s\"]}' | sudo tee %s\n"+
		"  sudo systemctl restart docker\n\n",
		host, host, daemon_json)
}

expand_home :: proc(path: string) -> string {
	if path != "~" && !strings.has_prefix(path, "~/") { return path }
	home, ok := os.lookup_env("HOME", context.temp_allocator)
	if !ok || home == "" { return path }
	if path == "~" { return strings.clone(home, context.allocator) }
	result, _ := filepath.join([]string{home, path[2:]}, context.allocator)
	return result
}

_top_level_usage :: proc() {
	fmt.print("relay — layer-efficient Docker image transfer to Jetson over a cable\n\n")
	fmt.print("USAGE:\n  relay <command> [options]\n\nCOMMANDS:\n")
	for cmd in COMMANDS {
		fmt.printf("  %-8s  %s\n", cmd.name, cmd.summary)
	}
	fmt.print("\nRun 'relay <command> --help' for per-command options.\n")
}
