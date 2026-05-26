package registry_tests

import "core:encoding/json"
import "core:strings"
import "core:testing"

import reg "../registry"

// ---- manifest_sniff_media_type ----------------------------------------------

@(test)
test_sniff_docker_v2 :: proc(t: ^testing.T) {
	data := `{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{},"layers":[]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_MANIFEST_V2)
}

@(test)
test_sniff_oci_manifest :: proc(t: ^testing.T) {
	data := `{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{},"layers":[]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_OCI_MANIFEST)
}

@(test)
test_sniff_manifest_list :: proc(t: ^testing.T) {
	data := `{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.list.v2+json","manifests":[]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_MANIFEST_LIST)
}

@(test)
test_sniff_oci_index :: proc(t: ^testing.T) {
	data := `{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_OCI_INDEX)
}

@(test)
test_sniff_defaults_to_v2 :: proc(t: ^testing.T) {
	data := `{"schemaVersion":2,"config":{},"layers":[]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_MANIFEST_V2)
}

@(test)
test_sniff_unknown_media_type_defaults_to_v2 :: proc(t: ^testing.T) {
	// An unrecognised mediaType value should fall back to the v2 default.
	data := `{"schemaVersion":2,"mediaType":"application/vnd.some.unknown.type"}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_MANIFEST_V2)
}

@(test)
test_sniff_invalid_json_defaults_to_v2 :: proc(t: ^testing.T) {
	// Unparseable input should fall back gracefully.
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)string("not json {")), reg.MEDIA_TYPE_MANIFEST_V2)
	testing.expect_value(t, reg.manifest_sniff_media_type([]byte{}), reg.MEDIA_TYPE_MANIFEST_V2)
}

@(test)
test_sniff_no_false_positive_manifests_substring :: proc(t: ^testing.T) {
	// A v2 manifest whose layer digest or description contains the word "manifests"
	// must NOT be misidentified as a manifest list. The old substring scan would
	// false-positive here; the JSON field parse must not.
	data := `{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"mediaType":"application/vnd.docker.container.image.v1+json","size":1,"digest":"sha256:abc"},"layers":[{"mediaType":"application/vnd.docker.image.rootfs.diff.tar.gzip","size":1,"digest":"sha256:blobs/sha256/manifests-lookalike"}]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_MANIFEST_V2)
}

@(test)
test_sniff_no_false_positive_oci_type_in_layer :: proc(t: ^testing.T) {
	// A v2 manifest whose layer mediaType contains the OCI manifest type string
	// must NOT be misidentified as an OCI manifest.
	data := `{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"mediaType":"application/vnd.oci.image.manifest.v1+json-but-not-really","size":1,"digest":"sha256:x"},"layers":[]}`
	testing.expect_value(t, reg.manifest_sniff_media_type(transmute([]byte)data), reg.MEDIA_TYPE_MANIFEST_V2)
}

// ---- manifest_build_v2 ------------------------------------------------------

@(test)
test_build_v2_no_layers :: proc(t: ^testing.T) {
	got := reg.manifest_build_v2("configdigest", 512, []reg.Layer_Info{}, context.temp_allocator)
	testing.expect(t, strings.contains(got, `"schemaVersion":2`), "missing schemaVersion")
	testing.expect(t, strings.contains(got, `"mediaType":"application/vnd.docker.distribution.manifest.v2+json"`), "missing mediaType")
	testing.expect(t, strings.contains(got, `"sha256:configdigest"`), "missing config digest")
	testing.expect(t, strings.contains(got, `"size":512`), "missing config size")
	testing.expect(t, strings.contains(got, `"layers":[]`), "missing empty layers")
}

@(test)
test_build_v2_one_layer :: proc(t: ^testing.T) {
	layers := []reg.Layer_Info{{digest = "layerhex", size = 1024}}
	got := reg.manifest_build_v2("cfghex", 256, layers, context.temp_allocator)
	testing.expect(t, strings.contains(got, `"sha256:layerhex"`), "layer digest missing")
	testing.expect(t, strings.contains(got, `"size":1024`), "layer size missing")
	testing.expect(t, strings.contains(got, `"sha256:cfghex"`), "config digest missing")
	testing.expect(t, strings.contains(got, reg.MEDIA_TYPE_LAYER_GZIP), "layer mediaType missing")
}

@(test)
test_build_v2_multiple_layers :: proc(t: ^testing.T) {
	layers := []reg.Layer_Info{
		{digest = "aaaa", size = 100},
		{digest = "bbbb", size = 200},
		{digest = "cccc", size = 300},
	}
	got := reg.manifest_build_v2("cfgdigest", 64, layers, context.temp_allocator)
	testing.expect(t, strings.contains(got, `"sha256:aaaa"`), "layer aaaa missing")
	testing.expect(t, strings.contains(got, `"sha256:bbbb"`), "layer bbbb missing")
	testing.expect(t, strings.contains(got, `"sha256:cccc"`), "layer cccc missing")
}

@(test)
test_build_v2_valid_json :: proc(t: ^testing.T) {
	layers := []reg.Layer_Info{{digest = "abc", size = 42}}
	got := reg.manifest_build_v2("def", 10, layers, context.temp_allocator)

	m: map[string]json.Value
	err := json.unmarshal_string(got, &m, allocator = context.temp_allocator)
	testing.expect(t, err == nil, "manifest JSON should parse without error")
}

@(test)
test_build_v2_schema_version :: proc(t: ^testing.T) {
	got := reg.manifest_build_v2("x", 1, []reg.Layer_Info{}, context.temp_allocator)
	m: reg.Docker_Manifest
	err := json.unmarshal_string(got, &m, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil, "unmarshal failed") { return }
	testing.expect_value(t, m.schema_version, 2)
}

@(test)
test_build_v2_round_trips_as_docker_manifest :: proc(t: ^testing.T) {
	// Verify that the output can be parsed back into a Docker_Manifest with correct fields.
	layers := []reg.Layer_Info{
		{digest = "aaaa1111", size = 100},
		{digest = "bbbb2222", size = 200},
	}
	got := reg.manifest_build_v2("cfgcfgcfg", 512, layers, context.temp_allocator)
	if !testing.expect(t, got != "", "manifest_build_v2 returned empty string") { return }

	m: reg.Docker_Manifest
	err := json.unmarshal_string(got, &m, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil, "round-trip unmarshal failed") { return }

	testing.expect_value(t, m.schema_version, 2)
	testing.expect_value(t, m.media_type,     reg.MEDIA_TYPE_MANIFEST_V2)
	testing.expect_value(t, m.config.media_type, reg.MEDIA_TYPE_CONFIG)
	testing.expect_value(t, m.config.size,       i64(512))
	testing.expect_value(t, m.config.digest,     "sha256:cfgcfgcfg")
	testing.expect_value(t, len(m.layers), 2)
	if len(m.layers) == 2 {
		testing.expect_value(t, m.layers[0].digest, "sha256:aaaa1111")
		testing.expect_value(t, m.layers[0].size,   i64(100))
		testing.expect_value(t, m.layers[1].digest, "sha256:bbbb2222")
		testing.expect_value(t, m.layers[1].size,   i64(200))
	}
}

@(test)
test_build_v2_layer_order_preserved :: proc(t: ^testing.T) {
	layers := []reg.Layer_Info{
		{digest = "first_layer",  size = 1},
		{digest = "second_layer", size = 2},
	}
	got := reg.manifest_build_v2("cfg", 0, layers, context.temp_allocator)
	first_pos  := strings.index(got, "first_layer")
	second_pos := strings.index(got, "second_layer")
	testing.expect(t, first_pos  >= 0, "first_layer not found")
	testing.expect(t, second_pos >= 0, "second_layer not found")
	testing.expect(t, first_pos < second_pos, "layer order not preserved")
}
