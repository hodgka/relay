package registry

// ContainerdStore (Approach B)
//
// Serves blobs directly from Docker's containerd content store on disk:
//   <cs_root>/blobs/sha256/<hex>
//
// Because these are the original compressed bytes pulled from the registry,
// their sha256 digests match Docker Hub exactly. This means layers on 
// the remote device will not be transferred.

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"

containerd_get_manifest :: proc(
	s:    ^Store,
	image_name: string,
	image_ref:  string,
	allocator := context.allocator,
) -> (data: []byte, media_type: string, digest: string, err: Store_Error) {
	if strings.has_prefix(image_ref, "sha256:") {
		return _read_container_store_blob(s, image_ref, allocator)
	}

	// Tag-based: ask Docker which manifest digest it has for this image
	image := fmt.tprintf("%s:%s", image_name, image_ref)
	repo_ref := get_docker_repo_digest(image, context.temp_allocator)
	if repo_ref == "" {
		log.debugf("containerd: no RepoDigest for %s", image)
		err = .Not_Found
		return
	}

	// repo_ref = "dustynv/ros@sha256:abc123…"
	at := strings.last_index(repo_ref, "@")
	if at < 0 {
		err = .Parse_Error
		return
	}
	manifest_digest := repo_ref[at+1:] // "sha256:abc123…"
	return _read_container_store_blob(s, manifest_digest, allocator)
}

containerd_get_blob :: proc(s: ^Store, digest: string) -> (ref: Blob_Ref, err: Store_Error) {
	hex := digest_hex(digest)
	if hex == "" { err = .Not_Found; return }

	path, _ := filepath.join([]string{s.cs_root, "blobs", "sha256", hex}, context.temp_allocator)

	fi, stat_err := os.stat(path, context.temp_allocator)
	if stat_err != nil {
		err = .Not_Found
		return
	}
	defer os.file_info_delete(fi, context.temp_allocator)

	ref.path = strings.clone(path)
	ref.size = fi.size
	return
}

// ---- internal ---------------------------------------------------------------

_read_container_store_blob :: proc(
	s:       ^Store,
	digest:  string,
	allocator := context.allocator,
) -> (data: []byte, media_type: string, out_digest: string, err: Store_Error) {
	ref, berr := containerd_get_blob(s, digest)
	if berr != .None {
		err = berr
		return
	}

	file_data, rerr := os.read_entire_file_from_path(ref.path, allocator)
	if rerr != nil {
		log.errorf("containerd: read blob %s: %v", ref.path, rerr)
		err = .IO_Error
		return
	}

	data       = file_data
	media_type = manifest_sniff_media_type(data)
	out_digest = strings.clone(digest, allocator)
	return
}
