package registry

import "core:crypto/hash"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"

Store_Error :: enum {
	None,
	Not_Found,
	IO_Error,
	Parse_Error,
	Docker_CLI_Error,
}

Store_Kind :: enum {
	Containerd,
	Docker_Save,
}

Store :: struct {
	kind:      Store_Kind,
	cs_root:   string, // ContainerdStore: path to containerd content store root
	cache_dir: string, // DockerSaveStore: cache directory for prepared blobs
}

// Blob_Ref describes a blob available for serving from disk.
Blob_Ref :: struct {
	path: string,
	size: i64,
}

// Initialise a store: try ContainerdStore first, fall back to DockerSaveStore.
store_init :: proc(cache_dir: string) -> (s: Store) {
	s.cache_dir = cache_dir

	containerd_root := "/var/lib/docker/containerd/daemon/io.containerd.content.v1.content"
	if os.is_directory(containerd_root) {
		s.kind    = .Containerd
		s.cs_root = containerd_root
		log.infof("store: ContainerdStore at %s", containerd_root)
		return
	}

	s.kind = .Docker_Save
	log.infof("store: ContainerdStore not available, using DockerSaveStore")
	ensure_cache_dirs(cache_dir)
	return
}

// name is the image name (e.g. "dustynv/ros"), ref is either a tag or a
// digest (sha256:…) — together they form the Registry v2 "reference".
store_get_manifest :: proc(
	s:    ^Store,
	name: string,
	ref:  string,
	allocator := context.allocator,
) -> (data: []byte, media_type: string, digest: string, err: Store_Error) {
	switch s.kind {
	case .Containerd:
		data, media_type, digest, err = containerd_get_manifest(s, name, ref, allocator)
		if err == .None { return }
		log.warnf("ContainerdStore failed for %s:%s (%v), falling back", name, ref, err)
		fallthrough
	case .Docker_Save:
		data, media_type, digest, err = dockersave_get_manifest(s, name, ref, allocator)
	}
	return
}

store_get_blob :: proc(s: ^Store, digest: string) -> (ref: Blob_Ref, err: Store_Error) {
	if s.cs_root != "" {
		ref, err = containerd_get_blob(s, digest)
		if err == .None { return }
	}
	ref, err = dockersave_get_blob(s, digest)
	return
}

store_list_images :: proc(s: ^Store, allocator := context.allocator) -> []string {
	return docker_list_images(allocator)
}

// ---- helpers ----------------------------------------------------------------

ensure_cache_dirs :: proc(cache_dir: string) {
	blobs_dir, _ := filepath.join([]string{cache_dir, "blobs"}, context.temp_allocator)
	manifests_dir, _ := filepath.join([]string{cache_dir, "manifests"}, context.temp_allocator)
	if err := os.make_directory_all(blobs_dir); err != nil {
		log.warnf("store: mkdir %s: %v", blobs_dir, err)
	}
	if err := os.make_directory_all(manifests_dir); err != nil {
		log.warnf("store: mkdir %s: %v", manifests_dir, err)
	}
}

digest_hex :: proc(digest: string) -> string {
	if len(digest) > 7 && digest[:7] == "sha256:" {
		return digest[7:]
	}
	return digest
}

digest_full :: proc(hex_str: string, allocator := context.allocator) -> string {
	return fmt.aprintf("sha256:%s", hex_str, allocator = allocator)
}

bytes_sha256_hex :: proc(data: []byte, allocator := context.allocator) -> string {
	digest := hash.hash_bytes(.SHA256, data)
	defer delete(digest)
	return bytes_to_hex(digest, allocator)
}

bytes_to_hex :: proc(b: []byte, allocator := context.allocator) -> string {
	hex_table: [16]u8 = {'0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f'}
	result := make([]byte, len(b)*2, allocator)
	for val, i in b {
		result[i*2]   = hex_table[val>>4]
		result[i*2+1] = hex_table[val&0xf]
	}
	return string(result)
}
