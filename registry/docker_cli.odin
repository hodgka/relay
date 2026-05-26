package registry

// Docker Engine API wrappers.
// All operations talk directly to the Docker daemon Unix socket
// via docker_socket.odin — no docker CLI subprocess required.

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"

// Partial parse targets for Docker Engine API JSON responses.

_Image_Inspect :: struct { // GET /images/<name>/json
	id:           string   `json:"Id"`,
	repo_digests: []string `json:"RepoDigests"`,
}

_Image_List_Entry :: struct { // GET /images/json  (one entry per image)
	repo_tags: []string `json:"RepoTags"`,
}

// Return the content ID for an image, e.g. "sha256:abc123…"
// Changes whenever the image content changes (pulled or locally built).
// Returns "" if the image is not found or the daemon is unreachable.
docker_image_id :: proc(image: string, allocator := context.allocator) -> string {
	api_path := fmt.tprintf("/v1.41/images/%s/json", image)
	body, ok := docker_api_get(api_path, context.temp_allocator)
	if !ok { return "" }
	defer delete(body, context.temp_allocator)

	info: _Image_Inspect
	if err := json.unmarshal(body, &info, allocator = context.temp_allocator); err != nil {
		log.warnf("docker_image_id: parse response for %q: %v", image, err)
		return ""
	}
	defer delete(info.repo_digests, context.temp_allocator)

	return strings.clone(info.id, allocator)
}

// Return the first RepoDigest for an image, e.g. "dustynv/ros@sha256:abc123…"
// Returns "" for locally-built images that were never pushed to a registry.
get_docker_repo_digest :: proc(image: string, allocator := context.allocator) -> string {
	api_path := fmt.tprintf("/v1.41/images/%s/json", image)
	body, ok := docker_api_get(api_path, context.temp_allocator)
	if !ok { return "" }
	defer delete(body, context.temp_allocator)

	info: _Image_Inspect
	if err := json.unmarshal(body, &info, allocator = context.temp_allocator); err != nil {
		log.warnf("get_docker_repo_digest: parse response for %q: %v", image, err)
		return ""
	}
	defer delete(info.repo_digests, context.temp_allocator)

	if len(info.repo_digests) == 0 { return "" }
	return strings.clone(info.repo_digests[0], allocator)
}

// Stream the image tar to out_path using the Docker Engine API.
// Equivalent to `docker save <image> -o <out_path>` but without a subprocess.
docker_save :: proc(image: string, out_path: string) -> bool {
	api_path := fmt.tprintf("/v1.41/images/%s/get", image)
	if !docker_api_save(api_path, out_path) {
		log.errorf("docker_save: failed to save %q to %s", image, out_path)
		return false
	}
	return true
}

// Return all image:tag pairs known to the local Docker daemon.
// Filters out untagged images (<none>:<none>).
docker_list_images :: proc(allocator := context.allocator) -> []string {
	body, ok := docker_api_get("/v1.41/images/json", context.temp_allocator)
	if !ok { return nil }
	defer delete(body, context.temp_allocator)

	images: []_Image_List_Entry
	if err := json.unmarshal(body, &images, allocator = context.temp_allocator); err != nil {
		log.warnf("docker_list_images: parse response: %v", err)
		return nil
	}
	defer {
		for img in images { delete(img.repo_tags, context.temp_allocator) }
		delete(images, context.temp_allocator)
	}

	result: [dynamic]string
	result.allocator = allocator
	for img in images {
		for tag in img.repo_tags {
			if tag != "<none>:<none>" {
				append(&result, strings.clone(tag, allocator))
			}
		}
	}
	return result[:]
}
