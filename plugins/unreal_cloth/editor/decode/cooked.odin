package unreal_cloth_decode

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "mirai:std/base"
import mcloth "plugins:cloth/runtime"
import cooked "project:plugins/unreal/editor/cooked"

// Cooked cloth bridge: consumes `ue5parse cloth` JSON (`schema: "ue5parse.cloth/1"`)
// and builds a native Mirai single-sheet cloth proxy .mesh asset, Cloth component,
// and bone-local Cloth_Colliders component.

COOKED_CLOTH_SCHEMA :: "ue5parse.cloth/1"

Cooked_Cloth_Asset :: struct {
    name:              string,
    proxy_id:          base.Asset_Id,
    proxy_mesh_bytes:  []u8,
    cloth:             mcloth.Cloth,
    colliders:         mcloth.Cloth_Colliders,
    dropped_colliders: int,
    warnings:          []string,
    allocator:         mem.Allocator,
}

cooked_cloth_destroy :: proc(a: ^Cooked_Cloth_Asset) {
    if a == nil || a.allocator.procedure == nil {return}
    alloc := a.allocator
    delete(a.name, alloc)
    delete(a.proxy_mesh_bytes, alloc)
    for w in a.warnings {delete(w, alloc)}
    delete(a.warnings, alloc)
    a^ = {}
}

@(private="file")
Space_Kind :: enum u8 {
    Mirai,
    GLTF,
    Unreal,
}

@(private="file")
point_to_mirai :: proc(space: Space_Kind, p: [3]f32) -> [3]f32 {
    switch space {
    case .Mirai:  return p
    case .GLTF:   return {p.z, p.y, -p.x}
    case .Unreal: return cooked.unreal_position_to_mirai(p)
    }
    return p
}

@(private="file")
dir_to_mirai :: proc(space: Space_Kind, d: [3]f32) -> [3]f32 {
    switch space {
    case .Mirai:  return d
    case .GLTF:   return {d.z, d.y, -d.x}
    case .Unreal: return cooked.unreal_direction_to_mirai(d)
    }
    return d
}

@(private="file")
j_obj :: proc(v: json.Value) -> (json.Object, bool) {
    o, ok := v.(json.Object)
    return o, ok
}

@(private="file")
j_arr :: proc(v: json.Value) -> (json.Array, bool) {
    a, ok := v.(json.Array)
    return a, ok
}

@(private="file")
j_str :: proc(v: json.Value, def := "") -> string {
    s, ok := v.(json.String)
    return ok ? string(s) : def
}

@(private="file")
j_bool :: proc(v: json.Value, def := false) -> bool {
    b, ok := v.(json.Boolean)
    return ok ? bool(b) : def
}

@(private="file")
j_f32 :: proc(v: json.Value, def: f32 = 0) -> (f32, bool) {
    #partial switch x in v {
    case json.Float:
        if math.is_nan(x) || math.is_inf(x) {return def, false}
        return f32(x), true
    case json.Integer:
        return f32(x), true
    }
    return def, false
}

@(private="file")
j_vec3 :: proc(v: json.Value, def: [3]f32 = {}) -> ([3]f32, bool) {
    if arr, ok := j_arr(v); ok && len(arr) >= 3 {
        x, xok := j_f32(arr[0], def[0])
        y, yok := j_f32(arr[1], def[1])
        z, zok := j_f32(arr[2], def[2])
        if !xok || !yok || !zok {return def, false}
        return {x, y, z}, true
    }
    if obj, ok := j_obj(v); ok {
        x, xok := j_f32(obj["X"], def[0])
        y, yok := j_f32(obj["Y"], def[1])
        z, zok := j_f32(obj["Z"], def[2])
        if !xok || !yok || !zok {return def, false}
        return {x, y, z}, true
    }
    return def, false
}

@(private="file")
j_f32_slice :: proc(v: json.Value, limit: int, scale: f32, allocator: mem.Allocator) -> ([]f32, bool) {
    arr, ok := j_arr(v)
    if !ok || len(arr) == 0 {return nil, true}
    if len(arr) > limit {return nil, false}
    out := make([]f32, len(arr), allocator)
    for item, i in arr {
        val, vok := j_f32(item, 0)
        if !vok {return nil, false}
        out[i] = val * scale
    }
    return out, true
}

// Parses a `ue5parse cloth` JSON document into a Mirai-space Cloth_Source.
cooked_cloth_source_parse :: proc(
    json_text: string,
    allocator := context.allocator,
    bone_names: []string = nil,
) -> (src: Cloth_Source, err: Maybe(cooked.Error)) {
    if len(json_text) == 0 {return {}, cooked.Error{"cloth", "empty JSON input"}}
    root_val, perr := json.parse_string(json_text, allocator = context.temp_allocator)
    if perr != .None {return {}, cooked.Error{"cloth", "malformed JSON"}}
    root, ok := j_obj(root_val)
    if !ok {return {}, cooked.Error{"cloth", "root JSON value must be an object"}}

    schema := j_str(root["schema"])
    if schema != "" && schema != COOKED_CLOTH_SCHEMA {
        return {}, cooked.Error{"cloth", fmt.tprintf("unsupported cloth schema %q", schema)}
    }

    space := Space_Kind.Mirai
    unit_scale: f32 = 1.0
    switch strings.to_lower(j_str(root["space"], "mirai"), context.temp_allocator) {
    case "mirai", "":
        space = .Mirai
        unit_scale = 1.0
    case "gltf":
        space = .GLTF
        unit_scale = 1.0
    case "unreal":
        space = .Unreal
        unit_scale = cooked.UNREAL_TO_MIRAI_SCALE
    case:
        return {}, cooked.Error{"cloth", fmt.tprintf("unsupported coordinate space %q", j_str(root["space"]))}
    }

    src.name = strings.clone(j_str(root["name"], "ClothProxy"), allocator)
    src.config = CLOTH_CONFIG_SOURCE_DEFAULT
    if ref_b, rok := j_f32(root["reference_bone_index"], 0); rok && ref_b >= 0 {
        src.reference_bone_index = int(ref_b)
    }

    if ubn_arr, has_ubn := j_arr(root["used_bone_names"]); has_ubn && len(ubn_arr) > 0 && len(ubn_arr) <= 65536 {
        src.used_bone_names = make([]string, len(ubn_arr), allocator)
        for item, i in ubn_arr {
            src.used_bone_names[i] = strings.clone(j_str(item), allocator)
        }
    }
    if ubi_arr, has_ubi := j_arr(root["used_bone_indices"]); has_ubi && len(ubi_arr) > 0 && len(ubi_arr) <= 65536 {
        src.used_bone_indices = make([]i32, len(ubi_arr), allocator)
        for item, i in ubi_arr {
            if v, vok := j_f32(item, -1); vok {
                src.used_bone_indices[i] = i32(v)
            } else {
                src.used_bone_indices[i] = -1
            }
        }
    }

    mesh_obj, has_mesh := j_obj(root["mesh"])
    if !has_mesh {return {}, cooked.Error{"cloth", "missing mesh object"}}
    v_arr, has_v := j_arr(mesh_obj["vertices"])
    i_arr, has_i := j_arr(mesh_obj["indices"])
    if !has_v || len(v_arr) == 0 || len(v_arr) > CLOTH_PROXY_MAX_VERTICES {
        return {}, cooked.Error{"cloth", "invalid or empty mesh.vertices"}
    }
    if !has_i || len(i_arr) < 3 || len(i_arr) % 3 != 0 || len(i_arr) > CLOTH_PROXY_MAX_INDICES {
        return {}, cooked.Error{"cloth", "invalid mesh.indices (must be a non-empty multiple of 3)"}
    }

    src.vertices = make([][3]f32, len(v_arr), allocator)
    for item, i in v_arr {
        p, pok := j_vec3(item)
        if !pok {return {}, cooked.Error{"cloth", fmt.tprintf("invalid vertex at %d", i)}}
        src.vertices[i] = point_to_mirai(space, p)
    }

    if n_arr, has_n := j_arr(mesh_obj["normals"]); has_n && len(n_arr) == len(v_arr) {
        src.normals = make([][3]f32, len(n_arr), allocator)
        for item, i in n_arr {
            n, nok := j_vec3(item, {0, 1, 0})
            if !nok {return {}, cooked.Error{"cloth", fmt.tprintf("invalid normal at %d", i)}}
            src.normals[i] = dir_to_mirai(space, n)
        }
    }

    src.indices = make([]u32, len(i_arr), allocator)
    for item, i in i_arr {
        f, fok := j_f32(item, -1)
        idx := int(f)
        if !fok || idx < 0 || idx >= len(v_arr) {
            return {}, cooked.Error{"cloth", fmt.tprintf("mesh index %d out of range", i)}
        }
        src.indices[i] = u32(idx)
    }

    if wm, has_wm := j_obj(mesh_obj["weight_maps"]); has_wm {
        ok_md, ok_bd, ok_br, ok_ad: bool
        if v, has := wm["max_distance_m"]; has {
            src.max_distance_m, ok_md = j_f32_slice(v, CLOTH_PROXY_MAX_VERTICES, 1.0, allocator)
        } else if v, has_cm := wm["max_distance_cm"]; has_cm {
            src.max_distance_m, ok_md = j_f32_slice(v, CLOTH_PROXY_MAX_VERTICES, cooked.UNREAL_TO_MIRAI_SCALE, allocator)
        } else {
            ok_md = true
        }
        src.backstop_distance_m, ok_bd = j_f32_slice(wm["backstop_distance_m"], CLOTH_PROXY_MAX_VERTICES, 1.0, allocator)
        src.backstop_radius_m, ok_br = j_f32_slice(wm["backstop_radius_m"], CLOTH_PROXY_MAX_VERTICES, 1.0, allocator)
        src.anim_drive_stiffness, ok_ad = j_f32_slice(wm["anim_drive_stiffness"], CLOTH_PROXY_MAX_VERTICES, 1.0, allocator)
        if !ok_md || !ok_bd || !ok_br || !ok_ad {
            return {}, cooked.Error{"cloth", "invalid weight_maps array"}
        }
    }

    if bd_arr, has_bd := j_arr(mesh_obj["bone_data"]); has_bd && len(bd_arr) > 0 {
        if len(bd_arr) != len(v_arr) {
            return {}, cooked.Error{"cloth", "mesh.bone_data length differs from mesh.vertices"}
        }
        bone_map := src.used_bone_indices
        if len(bone_map) == 0 && len(src.used_bone_names) > 0 && len(bone_names) > 0 {
            resolved := make([]i32, len(src.used_bone_names), context.temp_allocator)
            for name, k in src.used_bone_names {
                resolved[k] = -1
                for target, j in bone_names {
                    if strings.equal_fold(target, name) {
                        resolved[k] = i32(j)
                        break
                    }
                }
            }
            bone_map = resolved
        }
        src.bone_data = make([]Cloth_Bone_Influence, len(bd_arr), allocator)
        for item, i in bd_arr {
            bo, is_obj := j_obj(item)
            if !is_obj {
                return {}, cooked.Error{"cloth", fmt.tprintf("invalid mesh.bone_data entry at %d", i)}
            }
            skel_arr, has_skel := j_arr(bo["skeleton_indices"])
            idx_arr, has_idx := j_arr(bo["indices"])
            w_arr, has_w := j_arr(bo["weights"])
            if !has_w {continue}
            use_skel := has_skel && len(skel_arr) > 0
            src_arr := skel_arr if use_skel else idx_arr
            if !use_skel && !has_idx {continue}
            cnt := min(len(src_arr), len(w_arr), 16)
            raw_idx: [16]u16
            raw_w: [16]f32
            for k in 0 ..< cnt {
                bi, bi_ok := j_f32(src_arr[k], -1)
                bw, bw_ok := j_f32(w_arr[k], -1)
                if !bi_ok || !bw_ok || bi < 0 || bi > f32(max(u16)) || bw < 0 {
                    return {}, cooked.Error{"cloth", fmt.tprintf("invalid skin influence at vertex %d[%d]", i, k)}
                }
                raw_idx[k] = u16(bi)
                raw_w[k] = bw
            }
            map_slice: []i32 = nil if use_skel else bone_map
            src.bone_data[i] = cloth_normalize_influences(raw_idx[:cnt], raw_w[:cnt], map_slice, src.reference_bone_index)
        }
    }

    if cfg_obj, has_cfg := j_obj(root["config"]); has_cfg {
        cfg := &src.config
        if v, ok0 := j_f32(cfg_obj["edge_stiffness"], cfg.edge_stiffness); ok0 {cfg.edge_stiffness = v}
        if v, ok0 := j_f32(cfg_obj["bend_stiffness"], cfg.bend_stiffness); ok0 {cfg.bend_stiffness = v}
        if v, ok0 := j_f32(cfg_obj["tether_stiffness"], cfg.tether_stiffness); ok0 {cfg.tether_stiffness = v}
        if v, ok0 := j_f32(cfg_obj["tether_scale"], cfg.tether_scale); ok0 {cfg.tether_scale = v}
        if v, ok0 := j_f32(cfg_obj["damping"], cfg.damping); ok0 {cfg.damping = v}
        if v, ok0 := j_f32(cfg_obj["local_damping"], cfg.local_damping); ok0 {cfg.local_damping = v}
        if v, ok0 := j_f32(cfg_obj["drag"], cfg.drag); ok0 {cfg.drag = v}
        if v, ok0 := j_f32(cfg_obj["lift"], cfg.lift); ok0 {cfg.lift = v}
        if v, ok0 := j_f32(cfg_obj["gravity_scale"], cfg.gravity_scale); ok0 {cfg.gravity_scale = v}
        cfg.use_gravity_override = j_bool(cfg_obj["use_gravity_override"], cfg.use_gravity_override)
        if g, gok := j_vec3(cfg_obj["gravity"], cfg.gravity); gok {
            cfg.gravity = point_to_mirai(space, g)
        }
        if v, ok0 := j_f32(cfg_obj["anim_drive_stiffness"], cfg.anim_drive_stiffness); ok0 {cfg.anim_drive_stiffness = v}
        if v, ok0 := j_f32(cfg_obj["anim_drive_stiffness_high"], cfg.anim_drive_stiffness_high); ok0 {cfg.anim_drive_stiffness_high = v}
        if v, ok0 := j_f32(cfg_obj["collision_thickness_m"], cfg.collision_thickness_m); ok0 {cfg.collision_thickness_m = v}
        if v, ok0 := j_f32(cfg_obj["friction"], cfg.friction); ok0 {cfg.friction = v}
        if v, ok0 := j_f32(cfg_obj["inertia_scale"], cfg.inertia_scale); ok0 {cfg.inertia_scale = v}
        cfg.use_legacy_backstop = j_bool(cfg_obj["use_legacy_backstop"], cfg.use_legacy_backstop)
        if v, ok0 := j_f32(cfg_obj["subdivision_count"], f32(cfg.subdivision_count)); ok0 {cfg.subdivision_count = int(v)}
    }

    if col_arr, has_cols := j_arr(root["colliders"]); has_cols && len(col_arr) > 0 {
        cols := make([dynamic]Cloth_Collider_Source, 0, len(col_arr), allocator)
        for item in col_arr {
            co, is_o := j_obj(item)
            if !is_o {continue}
            kind_str := strings.to_lower(j_str(co["kind"], "sphere"), context.temp_allocator)
            kind := mcloth.Cloth_Collider_Kind.Capsule if kind_str == "capsule" else mcloth.Cloth_Collider_Kind.Sphere
            rad, rok := j_f32(co["radius"], 0)
            rad *= unit_scale
            rad_b := rad
            if rb_raw, rb_ok := j_f32(co["radius_b"], 0); rb_ok {
                rad_b = rb_raw * unit_scale
            }
            if !rok || rad < 0 || rad_b < 0 || !(max(rad, rad_b) > 0) {continue}
            pa, pa_ok := j_vec3(co["point_a"])
            pb, pb_ok := j_vec3(co["point_b"])
            if !pa_ok || !pb_ok {
                c, cok := j_vec3(co["center"])
                if !cok {continue}
                pa, pb = c, c
            }
            fric, _ := j_f32(co["friction"], src.config.friction)
            append(&cols, Cloth_Collider_Source{
                bone     = strings.clone(j_str(co["bone"]), allocator),
                kind     = kind,
                point_a  = point_to_mirai(space, pa),
                point_b  = point_to_mirai(space, pb),
                radius   = rad,
                radius_b = rad_b if kind == .Capsule else rad,
                friction = clamp(fric, 0, 1),
            })
        }
        src.colliders = cols[:]
    }

    return src, nil
}

// Translates a `ue5parse cloth` JSON document directly into a native Mirai
// proxy .mesh asset, a Cloth component, and bone-local Cloth_Colliders.
cooked_cloth_translate :: proc(
    json_text: string,
    bone_names: []string,
    proxy_id: base.Asset_Id = {},
    allocator := context.allocator,
) -> (out: Cooked_Cloth_Asset, err: Maybe(cooked.Error)) {
    src, perr := cooked_cloth_source_parse(json_text, context.temp_allocator, bone_names)
    if perr != nil {return {}, perr}

    id := proxy_id
    if id == {} {id = base.asset_id_named(fmt.tprintf("cloth_proxy:%s", src.name))}

    mesh_bytes, _, merr := cloth_proxy_mesh_bytes(&src, id, nil, allocator)
    if merr != .None {
        return {}, cooked.Error{"cloth", fmt.tprintf("could not encode proxy .mesh (%v)", merr)}
    }

    cols, dropped := cloth_colliders_from_source(&src, bone_names)
    warns := make([dynamic]string, allocator)
    if dropped > 0 {
        append(&warns, fmt.aprintf("%d cloth colliders omitted (unknown bone or past %d limit)", dropped, mcloth.CLOTH_COLLIDERS_MAX, allocator = allocator))
    }

    out = {
        name              = strings.clone(src.name, allocator),
        proxy_id          = id,
        proxy_mesh_bytes  = mesh_bytes,
        cloth             = cloth_component_from_source(&src, id),
        colliders         = cols,
        dropped_colliders = dropped,
        warnings          = warns[:],
        allocator         = allocator,
    }
    return out, nil
}
