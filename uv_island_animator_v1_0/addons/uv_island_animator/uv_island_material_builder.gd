@tool
extends RefCounted
class_name UVIslandMaterialBuilder

## v0.6 - material preservation.
##
## Instead of replacing the user's material with a prototype shader, we keep
## the material's own shader and only PREPEND a tiny UV transform to its
## vertex() function:
##
##   * BaseMaterial3D / StandardMaterial3D / ORMMaterial3D: an equivalent of
##     the shader Godot generates is written from the material's properties,
##     then vertex() is patched. Features it leaves out are reported as a
##     warning (see unsupported_features()).
##   * ShaderMaterial (text shader): the user's code is patched as-is, all
##     parameters are kept.
##
## The transform runs at the START of vertex(), i.e. on the raw mesh UV, so the
## material's own uv1_scale/offset (tiling) still applies afterwards.
## The original resources are never modified; the patched material is a copy.

const MAX_ISLANDS := 256
const MARKER_META := "uvi_patched"
const SOURCE_META := "uvi_source"
const PARAM_M := "uvi_m"
const PARAM_T := "uvi_t"
## Flip to true if your engine build only accepts PackedColorArray for vec4[].
const USE_COLOR_ARRAY := false

# ------------------------------------------------------------------ public

## Returns { "material": ShaderMaterial or null, "mode": String,
##           "warnings": PackedStringArray, "error": String }
static func build_patched(source: Material, uv_channel: int) -> Dictionary:
    var warnings := PackedStringArray()
    var src := source
    if src == null:
        src = StandardMaterial3D.new()
        warnings.append("Surface had no material; a default StandardMaterial3D was used.")

    if src is ShaderMaterial:
        return _from_shader_material(src as ShaderMaterial, uv_channel, warnings)
    if src is BaseMaterial3D:
        return _from_base_material(src as BaseMaterial3D, uv_channel, warnings)
    return {"material": null, "mode": "unsupported", "warnings": warnings,
            "error": "Unsupported material type '%s'." % src.get_class()}

static func is_patched(material: Material) -> bool:
    return material != null and material.has_meta(MARKER_META)

static func make_default_arrays() -> Array:
    var m := PackedVector4Array()
    var t := PackedVector4Array()
    m.resize(MAX_ISLANDS)
    t.resize(MAX_ISLANDS)
    return [m, t]

static func push_arrays(material: ShaderMaterial, m: PackedVector4Array, t: PackedVector4Array) -> void:
    if USE_COLOR_ARRAY:
        var mc := PackedColorArray()
        var tc := PackedColorArray()
        for v in m:
            mc.append(Color(v.x, v.y, v.z, v.w))
        for v in t:
            tc.append(Color(v.x, v.y, v.z, v.w))
        material.set_shader_parameter(PARAM_M, mc)
        material.set_shader_parameter(PARAM_T, tc)
    else:
        material.set_shader_parameter(PARAM_M, m)
        material.set_shader_parameter(PARAM_T, t)

## Best-effort albedo-like texture of a source material, for previews.
static func find_preview_texture(source: Material) -> Texture2D:
    if source is BaseMaterial3D:
        return (source as BaseMaterial3D).albedo_texture
    if source is ShaderMaterial and (source as ShaderMaterial).shader != null:
        var sm := source as ShaderMaterial
        var fallback: Texture2D = null
        for info in sm.shader.get_shader_uniform_list():
            var value = sm.get_shader_parameter(info["name"])
            if value is Texture2D:
                var n := String(info["name"]).to_lower()
                if n.contains("albedo") or n.contains("base") or n.contains("diffuse") or n.contains("color"):
                    return value
                if fallback == null:
                    fallback = value
        return fallback
    return null

# --------------------------------------------------------------- internals

static func _from_shader_material(sm: ShaderMaterial, uv_channel: int, warnings: PackedStringArray) -> Dictionary:
    if sm.shader == null:
        return {"material": null, "mode": "shader", "warnings": warnings, "error": "ShaderMaterial has no shader."}
    if sm.shader is VisualShader:
        warnings.append("VisualShader was converted to a text-shader copy; edits to the original VisualShader will not carry over until you refresh.")
    var patched := patch_shader_code(sm.shader.code, uv_channel)
    if not String(patched["error"]).is_empty():
        return {"material": null, "mode": "shader", "warnings": warnings, "error": patched["error"]}
    var out := sm.duplicate() as ShaderMaterial
    var shader := Shader.new()
    shader.code = patched["code"]
    out.shader = shader
    _finish(out, sm)
    return {"material": out, "mode": "shader", "warnings": warnings, "error": ""}

static func _from_base_material(bm: BaseMaterial3D, uv_channel: int, warnings: PackedStringArray) -> Dictionary:
    var out := _convert_base_material(bm)
    var patched := patch_shader_code(out.shader.code, uv_channel)
    if not String(patched["error"]).is_empty():
        return {"material": null, "mode": "base_material_3d", "warnings": warnings, "error": patched["error"]}
    out.shader.code = patched["code"]
    _finish(out, bm)
    var lost := unsupported_features(bm)
    if not lost.is_empty():
        warnings.append("These material features are not carried over: %s. To keep them, use Godot's Convert to ShaderMaterial on the original first." % ", ".join(lost))
    return {"material": out, "mode": "base_material_3d", "warnings": warnings, "error": ""}

static func _finish(out: ShaderMaterial, source: Material) -> void:
    out.set_meta(MARKER_META, true)
    out.set_meta(SOURCE_META, source)
    if out.resource_name.is_empty():
        out.resource_name = (source.resource_name if not source.resource_name.is_empty() else source.get_class()) + " (UV Island)"
    var arrays := make_default_arrays()
    push_arrays(out, arrays[0], arrays[1])

## Features of a BaseMaterial3D that _convert_base_material() leaves out.
static func unsupported_features(bm: BaseMaterial3D) -> PackedStringArray:
    var lost := PackedStringArray()
    var features := {
        BaseMaterial3D.FEATURE_RIM: "rim", BaseMaterial3D.FEATURE_CLEARCOAT: "clearcoat",
        BaseMaterial3D.FEATURE_ANISOTROPY: "anisotropy", BaseMaterial3D.FEATURE_HEIGHT_MAPPING: "height map",
        BaseMaterial3D.FEATURE_SUBSURFACE_SCATTERING: "subsurface scattering",
        BaseMaterial3D.FEATURE_SUBSURFACE_TRANSMITTANCE: "transmittance",
        BaseMaterial3D.FEATURE_BACKLIGHT: "backlight", BaseMaterial3D.FEATURE_REFRACTION: "refraction",
        BaseMaterial3D.FEATURE_DETAIL: "detail layer", BaseMaterial3D.FEATURE_BENT_NORMAL_MAPPING: "bent normal map",
    }
    for f in features:
        if bm.get_feature(f):
            lost.append(features[f])
    if bm.uv1_triplanar or bm.uv2_triplanar:
        lost.append("triplanar mapping (it ignores mesh UVs, so islands could not move)")
    if bm.billboard_mode != BaseMaterial3D.BILLBOARD_DISABLED:
        lost.append("billboard")
    if bm.grow:
        lost.append("grow")
    if bm.proximity_fade_enabled:
        lost.append("proximity fade")
    if bm.distance_fade_mode != BaseMaterial3D.DISTANCE_FADE_DISABLED:
        lost.append("distance fade")
    if bm.stencil_mode != BaseMaterial3D.STENCIL_MODE_DISABLED:
        lost.append("stencil")
    if bm.fixed_size:
        lost.append("fixed size")
    if bm.use_point_size:
        lost.append("point size")
    if bm.use_particle_trails:
        lost.append("particle trails")
    if bm.albedo_texture_msdf:
        lost.append("MSDF albedo")
    if bm.alpha_antialiasing_mode != BaseMaterial3D.ALPHA_ANTIALIASING_OFF and bm.transparency in [
            BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR, BaseMaterial3D.TRANSPARENCY_ALPHA_HASH]:
        lost.append("alpha antialiasing")
    return lost

## Writes the shader Godot generates for a BaseMaterial3D (same uniforms and
## formulas as BaseMaterial3D::_update_shader in scene/resources/material.cpp).
## Godot does not let scripts read the generated one.
static func _convert_base_material(bm: BaseMaterial3D) -> ShaderMaterial:
    var orm := bm is ORMMaterial3D
    var filter: String = {
        BaseMaterial3D.TEXTURE_FILTER_NEAREST: "filter_nearest",
        BaseMaterial3D.TEXTURE_FILTER_LINEAR: "filter_linear",
        BaseMaterial3D.TEXTURE_FILTER_NEAREST_WITH_MIPMAPS: "filter_nearest_mipmap",
        BaseMaterial3D.TEXTURE_FILTER_NEAREST_WITH_MIPMAPS_ANISOTROPIC: "filter_nearest_mipmap_anisotropic",
        BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC: "filter_linear_mipmap_anisotropic",
    }.get(bm.texture_filter, "filter_linear_mipmap")
    filter += ", repeat_enable" if bm.texture_repeat else ", repeat_disable"
    var alpha := bm.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED or bm.shadow_to_opacity
    var params := {"albedo": bm.albedo_color, "texture_albedo": bm.albedo_texture,
        "uv1_scale": bm.uv1_scale, "uv1_offset": bm.uv1_offset,
        "uv2_scale": bm.uv2_scale, "uv2_offset": bm.uv2_offset}
    var u := PackedStringArray([
        "uniform vec4 albedo : source_color;",
        "uniform sampler2D texture_albedo : source_color, %s;" % filter,
        "uniform vec3 uv1_scale;", "uniform vec3 uv1_offset;",
        "uniform vec3 uv2_scale;", "uniform vec3 uv2_offset;",
    ])
    var v := PackedStringArray()
    var f := PackedStringArray(["vec4 albedo_tex = texture(texture_albedo, UV);"])

    if bm.vertex_color_is_srgb:
        v.append("if (!OUTPUT_IS_SRGB) { COLOR.rgb = mix(pow((COLOR.rgb + vec3(0.055)) * (1.0 / (1.0 + 0.055)), vec3(2.4)), COLOR.rgb * (1.0 / 12.92), lessThan(COLOR.rgb, vec3(0.04045))); }")
    v.append("UV = UV * uv1_scale.xy + uv1_offset.xy;")
    v.append("UV2 = UV2 * uv2_scale.xy + uv2_offset.xy;")

    if bm.albedo_texture_force_srgb:
        f.append("albedo_tex.rgb = mix(pow((albedo_tex.rgb + vec3(0.055)) * (1.0 / (1.0 + 0.055)), vec3(2.4)), albedo_tex.rgb * (1.0 / 12.92), lessThan(albedo_tex.rgb, vec3(0.04045)));")
    if bm.vertex_color_use_as_albedo:
        f.append("albedo_tex *= COLOR;")
    f.append("ALBEDO = albedo.rgb * albedo_tex.rgb;")

    if orm:
        u.append("uniform sampler2D texture_orm : hint_roughness_g, %s;" % filter)
        params["texture_orm"] = bm.orm_texture
        f.append("vec4 orm_tex = texture(texture_orm, UV);")
        f.append("ROUGHNESS = orm_tex.g;")
        f.append("METALLIC = orm_tex.b;")
    else:
        u.append_array(["uniform float roughness;", "uniform float metallic;", "uniform float specular;",
            "uniform vec4 metallic_texture_channel;", "uniform vec4 roughness_texture_channel;",
            "uniform sampler2D texture_metallic : hint_default_white, %s;" % filter,
            "uniform sampler2D texture_roughness : hint_roughness_%s, %s;" % [
                ["r", "g", "b", "a", "gray"][bm.roughness_texture_channel], filter]])
        params.merge({"roughness": bm.roughness, "metallic": bm.metallic, "specular": bm.metallic_specular,
            "metallic_texture_channel": _channel(bm.metallic_texture_channel),
            "roughness_texture_channel": _channel(bm.roughness_texture_channel),
            "texture_metallic": bm.metallic_texture, "texture_roughness": bm.roughness_texture})
        v.append("ROUGHNESS = roughness;")
        f.append("METALLIC = dot(texture(texture_metallic, UV), metallic_texture_channel) * metallic;")
        f.append("SPECULAR = specular;")
        f.append("ROUGHNESS = dot(texture(texture_roughness, UV), roughness_texture_channel) * roughness;")

    if bm.normal_enabled:
        u.append_array(["uniform sampler2D texture_normal : hint_roughness_normal, %s;" % filter, "uniform float normal_scale;"])
        params.merge({"texture_normal": bm.normal_texture, "normal_scale": bm.normal_scale})
        f.append("NORMAL_MAP = texture(texture_normal, UV).rgb;")
        f.append("NORMAL_MAP_DEPTH = normal_scale;")

    if bm.emission_enabled:
        u.append_array(["uniform sampler2D texture_emission : source_color, hint_default_black, %s;" % filter,
            "uniform vec4 emission : source_color;", "uniform float emission_energy;"])
        # The generated shader gets energy x nits with physical light units on.
        var energy := bm.emission_energy_multiplier
        if ProjectSettings.get_setting("rendering/lights_and_shadows/use_physical_light_units", false):
            energy *= bm.emission_intensity
        params.merge({"texture_emission": bm.emission_texture, "emission": bm.emission, "emission_energy": energy})
        f.append("vec3 emission_tex = texture(texture_emission, %s).rgb;" % ("UV2" if bm.emission_on_uv2 else "UV"))
        f.append("EMISSION = (emission.rgb %s emission_tex) * emission_energy;" % (
            "+" if bm.emission_operator == BaseMaterial3D.EMISSION_OP_ADD else "*"))

    if alpha:
        f.append("ALPHA *= albedo.a * albedo_tex.a;")
    if bm.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
        u.append("uniform float alpha_scissor_threshold;")
        params["alpha_scissor_threshold"] = bm.alpha_scissor_threshold
        f.append("ALPHA_SCISSOR_THRESHOLD = alpha_scissor_threshold;")
    elif bm.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_HASH:
        u.append("uniform float alpha_hash_scale;")
        params["alpha_hash_scale"] = bm.alpha_hash_scale
        f.append("ALPHA_HASH_SCALE = alpha_hash_scale;")

    if bm.ao_enabled:
        u.append("uniform float ao_light_affect;")
        params["ao_light_affect"] = bm.ao_light_affect
        if orm:
            f.append("AO = orm_tex.r;")
        else:
            u.append_array(["uniform sampler2D texture_ambient_occlusion : hint_default_white, %s;" % filter,
                "uniform vec4 ao_texture_channel;"])
            params.merge({"texture_ambient_occlusion": bm.ao_texture, "ao_texture_channel": _channel(bm.ao_texture_channel)})
            f.append("AO = dot(texture(texture_ambient_occlusion, %s), ao_texture_channel);" % ("UV2" if bm.ao_on_uv2 else "UV"))
        f.append("AO_LIGHT_AFFECT = ao_light_affect;")

    var shader := Shader.new()
    shader.code = "shader_type spatial;\nrender_mode %s;\n%s\nvoid vertex() {\n    %s\n}\nvoid fragment() {\n    %s\n}\n" % [
        ", ".join(_render_modes(bm)), "\n".join(u), "\n    ".join(v), "\n    ".join(f)]
    var out := ShaderMaterial.new()
    out.shader = shader
    for pname in params:
        if params[pname] != null:
            out.set_shader_parameter(pname, params[pname])
    out.render_priority = bm.render_priority
    out.next_pass = bm.next_pass
    return out

static func _channel(c: BaseMaterial3D.TextureChannel) -> Vector4:
    return [Vector4(1, 0, 0, 0), Vector4(0, 1, 0, 0), Vector4(0, 0, 1, 0), Vector4(0, 0, 0, 1),
        Vector4(0.333333, 0.333333, 0.333333, 0)][c]

static func _render_modes(bm: BaseMaterial3D) -> PackedStringArray:
    var m := PackedStringArray([
        ["blend_mix", "blend_add", "blend_sub", "blend_mul", "blend_premul_alpha"][bm.blend_mode],
        ["depth_draw_opaque", "depth_draw_always", "depth_draw_never"][bm.depth_draw_mode],
        ["cull_back", "cull_front", "cull_disabled"][bm.cull_mode],
        ["diffuse_burley", "diffuse_lambert", "diffuse_lambert_wrap", "diffuse_toon"][bm.diffuse_mode],
        ["specular_schlick_ggx", "specular_toon", "specular_disabled"][bm.specular_mode],
    ])
    if bm.shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED:
        m.append("unshaded")
    elif bm.shading_mode == BaseMaterial3D.SHADING_MODE_PER_VERTEX:
        m.append("vertex_lighting")
    if bm.no_depth_test:
        m.append("depth_test_disabled")
    elif bm.depth_test == BaseMaterial3D.DEPTH_TEST_INVERTED:
        m.append("depth_test_inverted")
    if bm.disable_receive_shadows:
        m.append("shadows_disabled")
    if bm.disable_ambient_light:
        m.append("ambient_light_disabled")
    if bm.shadow_to_opacity:
        m.append("shadow_to_opacity")
    if bm.disable_fog:
        m.append("fog_disabled")
    if bm.disable_specular_occlusion:
        m.append("specular_occlusion_disabled")
    if bm.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS:
        m.append("depth_prepass_alpha")
    return m

# ------------------------------------------------------------ shader patch

## Inserts the uniforms + a UV transform at the start of vertex().
## Returns { "code": String, "error": String }
static func patch_shader_code(code: String, uv_channel: int) -> Dictionary:
    var masked := _mask_comments(code)
    var shader_type_re := RegEx.create_from_string("shader_type\\s+(\\w+)")
    var type_match := shader_type_re.search(masked)
    if type_match == null or type_match.get_string(1) != "spatial":
        return {"code": code, "error": "only spatial shaders are supported"}
    if masked.contains(PARAM_M):
        return {"code": code, "error": "shader already contains %s (already patched?)" % PARAM_M}

    var uv_name := "UV" if uv_channel == 0 else "UV2"
    var decl := "uniform vec4 %s[%d];\nuniform vec4 %s[%d];\n" % [PARAM_M, MAX_ISLANDS, PARAM_T, MAX_ISLANDS]
    var snippet := "\n".join([
        "    { // UV Island Animator",
        "        int uvi_i = int(floor(CUSTOM0.r + 0.5));",
        "        if (uvi_i >= 0 && uvi_i < %d) {" % MAX_ISLANDS,
        "            vec4 uvi_mm = %s[uvi_i] + vec4(1.0, 0.0, 0.0, 1.0);" % PARAM_M,
        "            %s = vec2(dot(uvi_mm.xy, %s), dot(uvi_mm.zw, %s)) + %s[uvi_i].xy;" % [uv_name, uv_name, uv_name, PARAM_T],
        "        }",
        "    }",
        "",
    ])

    var vertex_re := RegEx.create_from_string("void\\s+vertex\\s*\\(\\s*\\)\\s*\\{")
    var m := vertex_re.search(masked)
    var out := code
    if m != null:
        # Insert later index first so earlier indices stay valid.
        out = out.insert(m.get_end(), "\n" + snippet)
        out = out.insert(m.get_start(), decl)
    else:
        out += "\n" + decl + "void vertex() {\n" + snippet + "}\n"
    return {"code": out, "error": ""}

## Replaces comment characters with spaces (same length) so regex hits map 1:1
## onto the original string.
static func _mask_comments(code: String) -> String:
    var out := PackedStringArray()
    var i := 0
    var n := code.length()
    while i < n:
        var c := code[i]
        if c == "/" and i + 1 < n and code[i + 1] == "/":
            while i < n and code[i] != "\n":
                out.append(" ")
                i += 1
        elif c == "/" and i + 1 < n and code[i + 1] == "*":
            out.append("  ")
            i += 2
            while i < n and not (code[i] == "*" and i + 1 < n and code[i + 1] == "/"):
                out.append("\n" if code[i] == "\n" else " ")
                i += 1
            if i < n:
                out.append("  ")
                i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)
