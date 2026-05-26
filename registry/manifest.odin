package registry

import "core:encoding/json"
import "core:fmt"
import "core:log"

// Docker Registry v2 / OCI media types
MEDIA_TYPE_MANIFEST_V2    :: "application/vnd.docker.distribution.manifest.v2+json"
MEDIA_TYPE_MANIFEST_LIST  :: "application/vnd.docker.distribution.manifest.list.v2+json"
MEDIA_TYPE_OCI_MANIFEST   :: "application/vnd.oci.image.manifest.v1+json"
MEDIA_TYPE_OCI_INDEX      :: "application/vnd.oci.image.index.v1+json"
MEDIA_TYPE_CONFIG         :: "application/vnd.docker.container.image.v1+json"
MEDIA_TYPE_LAYER_GZIP     :: "application/vnd.docker.image.rootfs.diff.tar.gzip"
MEDIA_TYPE_OCI_LAYER_GZIP :: "application/vnd.oci.image.layer.v1.tar+gzip"

// OCI descriptor used in manifests
OCI_Descriptor :: struct {
	media_type: string `json:"mediaType"`,
	size:       i64    `json:"size"`,
	digest:     string `json:"digest"`,
}

// Docker image manifest schema v2
Docker_Manifest :: struct {
	schema_version: int              `json:"schemaVersion"`,
	media_type:     string           `json:"mediaType"`,
	config:         OCI_Descriptor   `json:"config"`,
	layers:         []OCI_Descriptor `json:"layers"`,
}

// OCI image index (manifest list)
OCI_Platform :: struct {
	architecture: string `json:"architecture"`,
	os:           string `json:"os"`,
	variant:      string `json:"variant"`,
}

OCI_Index_Manifest :: struct {
	media_type: string       `json:"mediaType"`,
	size:       i64          `json:"size"`,
	digest:     string       `json:"digest"`,
	platform:   OCI_Platform `json:"platform"`,
}

OCI_Index :: struct {
	schema_version: int                  `json:"schemaVersion"`,
	media_type:     string               `json:"mediaType"`,
	manifests:      []OCI_Index_Manifest `json:"manifests"`,
}

// docker save manifest.json entry
Docker_Save_Entry :: struct {
	config:    string   `json:"Config"`,
	repo_tags: []string `json:"RepoTags"`,
	layers:    []string `json:"Layers"`,
}

// Detect the media type of a manifest blob by parsing its mediaType field.
// Parsing the actual field avoids false-positives from substring scanning
// (e.g. a layer digest or description that happens to contain a media type string).
manifest_sniff_media_type :: proc(data: []byte) -> string {
	Probe :: struct { media_type: string `json:"mediaType"` }

	probe: Probe
	if json.unmarshal(data, &probe, allocator = context.temp_allocator) == nil {
		defer delete(probe.media_type, context.temp_allocator)
		switch probe.media_type {
		case MEDIA_TYPE_OCI_INDEX:     return MEDIA_TYPE_OCI_INDEX
		case MEDIA_TYPE_MANIFEST_LIST: return MEDIA_TYPE_MANIFEST_LIST
		case MEDIA_TYPE_OCI_MANIFEST:  return MEDIA_TYPE_OCI_MANIFEST
		case MEDIA_TYPE_MANIFEST_V2:   return MEDIA_TYPE_MANIFEST_V2
		}
	}
	return MEDIA_TYPE_MANIFEST_V2
}

// Layer info used when building a schema-2 manifest.
Layer_Info :: struct {
	digest: string, // plain hex (no "sha256:" prefix)
	size:   i64,
}

// Build a Docker schema-2 manifest JSON string.
manifest_build_v2 :: proc(
	config_digest: string,
	config_size:   i64,
	layers:        []Layer_Info,
	allocator := context.allocator,
) -> string {
	layer_descs := make([]OCI_Descriptor, len(layers), context.temp_allocator)
	for l, i in layers {
		layer_descs[i] = OCI_Descriptor{
			media_type = MEDIA_TYPE_LAYER_GZIP,
			size       = l.size,
			digest     = fmt.tprintf("sha256:%s", l.digest),
		}
	}

	m := Docker_Manifest{
		schema_version = 2,
		media_type     = MEDIA_TYPE_MANIFEST_V2,
		config = OCI_Descriptor{
			media_type = MEDIA_TYPE_CONFIG,
			size       = config_size,
			digest     = fmt.tprintf("sha256:%s", config_digest),
		},
		layers = layer_descs,
	}

	data, err := json.marshal(m, allocator = allocator)
	if err != nil {
		log.errorf("manifest_build_v2: marshal error: %v", err)
		return ""
	}
	return string(data)
}
