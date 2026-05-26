package registry

// DockerSaveStore
//
// Works with any Docker installation regardless of whether the containerd
// image store is enabled.  On first access it:
//   1. Runs `docker save <image> -o /tmp/…`
//   2. Parses the resulting OCI-format tar (blobs/sha256/<hex> layout)
//   3. Extracts each blob directly into <cache_dir>/blobs/ — no re-compression needed
//   4. Builds and caches a Docker schema-2 manifest JSON
//
// Subsequent requests for the same image are served from the on-disk cache.

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"


dockersave_get_manifest :: proc(
	s:    ^Store,
	name: string,
	ref:  string,
	allocator := context.allocator,
) -> (out_data: []byte, media_type: string, digest: string, err: Store_Error) {
	// Digest-based: Docker re-fetches the manifest by the digest it just received
	// to verify content integrity. The manifest was indexed by digest when prepared.
	if strings.has_prefix(ref, "sha256:") {
		hex := digest_hex(ref)
		blob_path, _ := filepath.join([]string{s.cache_dir, "blobs", hex}, context.temp_allocator)
		data, rerr := os.read_entire_file_from_path(blob_path, allocator)
		if rerr != nil { err = .Not_Found; return }
		media_type = manifest_sniff_media_type(data)
		digest     = strings.clone(ref, allocator)
		out_data   = data
		return
	}

	image := fmt.tprintf("%s:%s", name, ref)
	manifest_path := _manifest_cache_path(s, image, context.temp_allocator)

	// Return cached manifest if it exists and the image hasn't changed.
	if cached, rerr := os.read_entire_file_from_path(manifest_path, allocator); rerr == nil {
		id_path    := _image_id_cache_path(s, image, context.temp_allocator)
		cached_id, _ := os.read_entire_file_from_path(id_path, context.temp_allocator)
		current_id   := docker_image_id(image, context.temp_allocator)

		// If both IDs are known and differ, the image was updated — invalidate.
		if len(cached_id) > 0 && len(current_id) > 0 && string(cached_id) != current_id {
			log.infof("dockersave: image %q changed (ID mismatch), invalidating cache", image)
			old_hex  := bytes_sha256_hex(cached)
			old_blob, _ := filepath.join([]string{s.cache_dir, "blobs", old_hex}, context.temp_allocator)
			os.remove(manifest_path)
			os.remove(old_blob)
			delete(cached, allocator)
		} else {
			hex := bytes_sha256_hex(cached)
			media_type = MEDIA_TYPE_MANIFEST_V2
			digest     = digest_full(hex, allocator)
			out_data   = cached
			return
		}
	}

	// Prepare image (docker save → extract → gzip → cache)
	if perr := _prepare_image(s, image); perr != .None {
		err = perr
		return
	}

	fresh, rerr := os.read_entire_file_from_path(manifest_path, allocator)
	if rerr != nil {
		log.errorf("dockersave: read manifest after prepare: %v", rerr)
		err = .IO_Error
		return
	}

	hex        := bytes_sha256_hex(fresh)
	media_type  = MEDIA_TYPE_MANIFEST_V2
	digest      = digest_full(hex, allocator)
	out_data    = fresh
	return
}

dockersave_get_blob :: proc(s: ^Store, digest: string) -> (ref: Blob_Ref, err: Store_Error) {
	hex := digest_hex(digest)
	if hex == "" { err = .Not_Found; return }

	path, _ := filepath.join([]string{s.cache_dir, "blobs", hex}, context.temp_allocator)

	fi, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil { err = .Not_Found; return }
	defer os.file_info_delete(fi, context.temp_allocator)

	ref.path = strings.clone(path)
	ref.size = fi.size
	return
}

// ---- internal ---------------------------------------------------------------

_prepare_image :: proc(s: ^Store, image: string) -> Store_Error {
	log.infof("dockersave: preparing %q — this may take a while…", image)

	safe_name := _sanitize_name(image, context.temp_allocator)
	tar_path  := fmt.tprintf("/tmp/relay-%s.tar", safe_name)
	defer os.remove(tar_path)

	if !docker_save(image, tar_path) { return .Docker_CLI_Error }

	blobs_dir, _ := filepath.join([]string{s.cache_dir, "blobs"}, context.temp_allocator)
	os.make_directory_all(blobs_dir)

	reader, ok := tar_open(tar_path)
	if !ok { return .IO_Error }
	defer tar_close(&reader)

	manifest_json_data: []byte
	defer delete(manifest_json_data)

	for {
		h, done, _ := tar_next(&reader, context.temp_allocator)
		if done { break }
		if h.kind != .Regular { tar_skip_data(&reader, h.size); continue }

		base := filepath.base(h.name)

		switch {
		case base == "manifest.json":
			manifest_json_data, _ = tar_read_data(&reader, h.size, context.allocator)

		case strings.has_prefix(h.name, "blobs/sha256/"):
			dst, _ := filepath.join([]string{blobs_dir, base}, context.temp_allocator)
			if _, serr := os.stat(dst, context.temp_allocator); serr != nil {
				if err := tar_extract_to(&reader, h.size, dst); err != nil {
					log.warnf("dockersave: extract blob %s: %v", base, err)
				}
			} else {
				tar_skip_data(&reader, h.size)
			}

		case:
			tar_skip_data(&reader, h.size)
		}
	}

	if manifest_json_data == nil {
		log.errorf("dockersave: manifest.json not found in tar")
		return .Parse_Error
	}

	save_entries: []Docker_Save_Entry
	if jerr := json.unmarshal(manifest_json_data, &save_entries, allocator = context.temp_allocator); jerr != nil {
		log.errorf("dockersave: parse manifest.json: %v", jerr)
		return .Parse_Error
	}
	if len(save_entries) == 0 { return .Parse_Error }
	entry := save_entries[0]

	// Require OCI format — layer paths must look like "blobs/sha256/<hex>".
	// Old pre-BuildKit format (uncompressed layer.tar files) is not supported.
	if len(entry.layers) > 0 && !strings.has_prefix(entry.layers[0], "blobs/sha256/") {
		log.errorf("dockersave: old pre-BuildKit format detected — upgrade Docker to 20.10+ or set DOCKER_BUILDKIT=1")
		return .Parse_Error
	}

	layers        := make([]Layer_Info, len(entry.layers), context.temp_allocator)
	config_digest := ""
	config_size   := i64(0)

	for layer_path, i in entry.layers {
		hex      := filepath.base(layer_path)
		blob_dst, _ := filepath.join([]string{blobs_dir, hex}, context.temp_allocator)
		fi, serr := os.stat(blob_dst, context.temp_allocator)
		if serr != nil {
			log.errorf("dockersave: blob not found after extract: %s", hex)
			return .IO_Error
		}
		sz := fi.size
		os.file_info_delete(fi, context.temp_allocator)
		layers[i] = Layer_Info{
			digest = strings.clone(hex, context.temp_allocator),
			size   = sz,
		}
	}

	config_hex   := filepath.base(entry.config)
	cfg_dst, _   := filepath.join([]string{blobs_dir, config_hex}, context.temp_allocator)
	if fi, serr  := os.stat(cfg_dst, context.temp_allocator); serr == nil {
		config_digest = strings.clone(config_hex, context.temp_allocator)
		config_size   = fi.size
		os.file_info_delete(fi, context.temp_allocator)
	}

	// Build and cache a schema-2 manifest.
	manifest_str   := manifest_build_v2(config_digest, config_size, layers)
	manifest_bytes := transmute([]byte)manifest_str
	manifest_path  := _manifest_cache_path(s, image, context.temp_allocator)
	os.make_directory_all(filepath.dir(manifest_path))

	if werr := os.write_entire_file(manifest_path, manifest_bytes); werr != nil {
		log.errorf("dockersave: write manifest: %v", werr)
		return .IO_Error
	}

	// Index the manifest by digest so Docker's digest-based re-fetch works.
	manifest_sha256  := bytes_sha256_hex(manifest_bytes, context.temp_allocator)
	manifest_blob, _ := filepath.join([]string{blobs_dir, manifest_sha256}, context.temp_allocator)
	_ = os.write_entire_file(manifest_blob, manifest_bytes)

	// Write image ID sidecar so future cache hits can detect when the image changes.
	if image_id := docker_image_id(image, context.temp_allocator); image_id != "" {
		id_path := _image_id_cache_path(s, image, context.temp_allocator)
		_ = os.write_entire_file(id_path, transmute([]byte)image_id)
	}

	log.infof("dockersave: prepared %q (%d layers)", image, len(layers))
	return .None
}

_manifest_cache_path :: proc(s: ^Store, image: string, allocator := context.allocator) -> string {
	safe    := _sanitize_name(image, context.temp_allocator)
	fname   := fmt.tprintf("%s.json", safe)
	path, _ := filepath.join([]string{s.cache_dir, "manifests", fname}, allocator)
	return path
}

_image_id_cache_path :: proc(s: ^Store, image: string, allocator := context.allocator) -> string {
	safe    := _sanitize_name(image, context.temp_allocator)
	fname   := fmt.tprintf("%s.imageid", safe)
	path, _ := filepath.join([]string{s.cache_dir, "manifests", fname}, allocator)
	return path
}

_sanitize_name :: proc(name: string, allocator := context.allocator) -> string {
	return bytes_sha256_hex(transmute([]byte)name, allocator)
}

