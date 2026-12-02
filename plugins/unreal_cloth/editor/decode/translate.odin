package unreal_cloth_decode

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"
import mcloth "plugins:cloth/runtime"

// Shared cloth translation into native Mirai assets and components:
// builds a single-sheet simulation proxy .mesh (normalized MaxDistance painted
// into vertex color R and A), a Cloth component wired to that proxy, and
// bone-local Cloth_Colliders resolved against the target skeleton's bone names.

CLOTH_PROXY_MAX_VERTICES :: 1 << 18
CLOTH_PROXY_MAX_INDICES :: 1 << 20

Cloth_Config_Source :: struct {
    edge_stiffness:        f32,
    bend_stiffness:        f32,
    tether_stiffness:      f32,
    tether_scale:          f32,
    damping:               f32,
    local_damping:         f32,
    drag:                  f32,
    lift:                  f32,
    gravity_scale:         f32,
    use_gravity_override:  bool,
    gravity:               [3]f32, // Mirai metres/s^2
    anim_drive_stiffness:  f32,
    collision_thickness_m: f32,    // metres
    friction:              f32,
    inertia_scale:         f32,    // [0..1]
    use_legacy_backstop:   bool,
    subdivision_count:     int,
}

CLOTH_CONFIG_SOURCE_DEFAULT :: Cloth_Config_Source{
    edge_stiffness        = 1.0,
    bend_stiffness        = 1.0,
    tether_stiffness      = 1.0,
    tether_scale          = 1.0,
    damping               = 0.01,
    local_damping         = 0.0,
    drag                  = 0.035,
    lift                  = 0.035,
    gravity_scale         = 1.0,
    use_gravity_override  = false,
    gravity               = {0, -9.80665, 0},
    anim_drive_stiffness  = 0.0,
    collision_thickness_m = 0.01,
    friction              = 0.8,
    inertia_scale         = 0.75,
    use_legacy_backstop   = false,
    subdivision_count     = 1,
}

Cloth_Collider_Source :: struct {
    bone:     string,
    kind:     mcloth.Cloth_Collider_Kind,
    point_a:  [3]f32, // Mirai metres, bone-local
    point_b:  [3]f32, // Mirai metres, bone-local
    radius:   f32,    // metres
    friction: f32,    // [0..1]
}

// Single-sheet cloth description already converted into Mirai right-handed
// (+Y up, -Z forward, +X right) metres.
Cloth_Source :: struct {
    name:                 string,
    vertices:             [][3]f32,
    normals:              [][3]f32, // optional; recomputed from triangles when empty
    indices:              []u32,
    max_distance_m:       []f32,    // metres; 0 = pinned
    backstop_distance_m:  []f32,    // metres (optional)
    backstop_radius_m:    []f32,    // metres (optional)
    anim_drive_stiffness: []f32,    // [0..1] (optional)
    config:               Cloth_Config_Source,
    colliders:            []Cloth_Collider_Source,
}

@(private)
finite3 :: proc "contextless" (v: [3]f32) -> bool {
    return !math.is_nan(v[0]) && !math.is_inf(v[0]) &&
        !math.is_nan(v[1]) && !math.is_inf(v[1]) &&
        !math.is_nan(v[2]) && !math.is_inf(v[2])
}

@(private)
finite_f32 :: proc "contextless" (v: f32) -> bool {
    return !math.is_nan(v) && !math.is_inf(v)
}

// Maximum finite positive MaxDistance across the proxy vertices (metres).
cloth_source_max_distance :: proc(src: ^Cloth_Source) -> (max_d: f32, fixed_count: int) {
    if src == nil || len(src.max_distance_m) != len(src.vertices) {return 0, 0}
    for d in src.max_distance_m {
        if finite_f32(d) && d > max_d {max_d = d}
    }
    for d in src.max_distance_m {
        if !finite_f32(d) || d <= 0 || max_d <= 0 {fixed_count += 1}
    }
    return max_d, fixed_count
}

// Packs normalized per-vertex MaxDistance into RGBA8 (R=G=B=A) so both
// Cloth_Weight_Mode.Vertex_Color_R and .Vertex_Color_A read identical weights
// (0 = pinned, 1..255 = free up to max_distance_m).
@(private)
cloth_weight_color :: proc(d, max_d: f32) -> u32 {
    if !finite_f32(d) || d <= 0 || !(max_d > 0) {return 0}
    q := u32(clamp(int(math.round(f64(d) / f64(max_d) * 255.0)), 1, 255))
    return q | (q << 8) | (q << 16) | (q << 24)
}

@(private)
compute_proxy_normals :: proc(positions: [][3]f32, indices: []u32, allocator: mem.Allocator) -> [][3]f32 {
    norms := make([][3]f32, len(positions), allocator)
    for t := 0; t + 2 < len(indices); t += 3 {
        i0, i1, i2 := indices[t], indices[t + 1], indices[t + 2]
        n := linalg.cross(positions[i1] - positions[i0], positions[i2] - positions[i0])
        norms[i0] += n
        norms[i1] += n
        norms[i2] += n
    }
    for &n in norms {
        l := linalg.length(n)
        n = n / l if l > 1e-6 else {0, 1, 0}
    }
    return norms
}

@(private)
tangent_for_normal :: proc "contextless" (n: [3]f32) -> [3]f32 {
    ref := [3]f32{0, 1, 0} if abs(n.y) < 0.9 else [3]f32{1, 0, 0}
    t := linalg.cross(ref, n)
    l := linalg.length(t)
    return t / l if l > 1e-6 else {1, 0, 0}
}

// Builds a native Mirai .mesh binary for the single-sheet simulation proxy
// with MaxDistance encoded in vertex color R & A (Mesh_Flags.Has_Colors).
cloth_proxy_mesh_bytes :: proc(
    src: ^Cloth_Source,
    proxy_id: base.Asset_Id,
    import_info: ^asset.Import_Info = nil,
    allocator := context.allocator,
) -> (bytes: []u8, max_distance_m: f32, err: asset.Error) {
    if src == nil || len(src.vertices) == 0 || len(src.vertices) > CLOTH_PROXY_MAX_VERTICES {return nil, 0, .Invalid}
    if len(src.indices) < 3 || len(src.indices) % 3 != 0 || len(src.indices) > CLOTH_PROXY_MAX_INDICES {return nil, 0, .Invalid}
    nv := len(src.vertices)
    for v in src.vertices {
        if !finite3(v) {return nil, 0, .Invalid}
    }
    for idx in src.indices {
        if int(idx) >= nv {return nil, 0, .Invalid}
    }

    norms := src.normals
    if len(norms) != nv {
        norms = compute_proxy_normals(src.vertices, src.indices, context.temp_allocator)
    } else {
        clean := make([][3]f32, nv, context.temp_allocator)
        any_valid := false
        for n, i in norms {
            if finite3(n) {
                l := linalg.length(n)
                if l > 1e-6 {
                    clean[i] = n / l
                    any_valid = true
                    continue
                }
            }
            clean[i] = {0, 1, 0}
        }
        norms = any_valid ? clean : compute_proxy_normals(src.vertices, src.indices, context.temp_allocator)
    }

    max_d, _ := cloth_source_max_distance(src)
    has_weights := len(src.max_distance_m) == nv

    verts := make([]asset.Vertex, nv, context.temp_allocator)
    for pos, i in src.vertices {
        n := norms[i]
        t := tangent_for_normal(n)
        col := cloth_weight_color(src.max_distance_m[i], max_d) if has_weights else u32(0xffffffff)
        verts[i] = {
            position = pos,
            normal   = mm.normal_pack(n),
            tangent  = mm.tangent_pack(t, 1),
            color    = col,
            material = 0,
        }
    }

    geom: asset.Mesh_Geometry
    if !asset.mesh_build({vertices = verts, flags = {.Has_Colors}}, src.indices, &geom, context.temp_allocator) {
        return nil, 0, .Invalid
    }
    defer asset.mesh_geometry_delete(&geom, context.temp_allocator)

    slot := asset.Material_Slot{id = 1}
    asset.text_set(slot.label[:], src.name != "" ? src.name : "ClothProxy")
    slots := [1]asset.Material_Slot{slot}

    types: asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)

    doc: asset.Document
    err = asset.mesh_document(&doc, &types, {
        id       = proxy_id,
        geometry = geom,
        slots    = slots[:],
        source   = import_info,
    }, allocator)
    if err != .None {return nil, 0, err}
    defer asset.document_destroy(&doc)

    bytes, err = asset.document_bytes(&doc, allocator)
    if err != .None {return nil, 0, err}
    return bytes, max_d, .None
}

// Translates a Cloth_Source and its proxy Asset_Id into a native Mirai Cloth component.
cloth_component_from_source :: proc(src: ^Cloth_Source, proxy_id: base.Asset_Id) -> mcloth.Cloth {
    out := mcloth.CLOTH_DEFAULT
    out.proxy = proxy_id
    if src == nil {return out}

    max_d, _ := cloth_source_max_distance(src)
    out.weight_mode = .Vertex_Color_A if len(src.max_distance_m) == len(src.vertices) && len(src.vertices) > 0 else .Auto_Top
    out.max_distance = max(max_d, 0)

    cfg := src.config
    if cfg.subdivision_count > 1 {
        out.substeps = u8(clamp(cfg.subdivision_count, 1, 16))
    }

    es := clamp(cfg.edge_stiffness, 0, 1)
    bs := clamp(cfg.bend_stiffness, 0, 1)
    out.stretch_compliance = 0.0001 if es >= 0.999 else clamp((1.0 - es) * 0.01, 0.0001, 0.1)
    out.bend_compliance = clamp((1.0 - bs) * 0.1 + 0.005, 0.001, 0.25)

    out.tether_scale = clamp(cfg.tether_scale, 0.5, 2.0) if cfg.tether_stiffness > 0 && cfg.tether_scale > 0 else 0

    total_damp := max(cfg.damping, 0) + max(cfg.local_damping, 0)
    out.damping = clamp(total_damp * 5.0, 0, 10)
    out.wind_drag = max(cfg.drag, 0)
    out.wind_lift = max(cfg.lift, 0)

    if cfg.use_gravity_override && finite3(cfg.gravity) {
        out.gravity_scale = clamp(-cfg.gravity.y / 9.80665, -10, 10)
    } else if finite_f32(cfg.gravity_scale) {
        out.gravity_scale = clamp(cfg.gravity_scale, -10, 10)
    }

    if finite_f32(cfg.inertia_scale) {
        out.inertia_scale = clamp(cfg.inertia_scale, 0, 1)
    }
    if finite_f32(cfg.collision_thickness_m) && cfg.collision_thickness_m > 0 {
        out.collision_margin = clamp(cfg.collision_thickness_m, 0.001, 0.5)
    }
    if finite_f32(cfg.anim_drive_stiffness) && cfg.anim_drive_stiffness > 0 {
        out.anim_drive = clamp(cfg.anim_drive_stiffness * 10.0, 0, 50)
    }

    rad_sum, dist_sum: f32
    rad_n, dist_n: int
    for r in src.backstop_radius_m {
        if finite_f32(r) && r > 0 {rad_sum += r; rad_n += 1}
    }
    for d in src.backstop_distance_m {
        if finite_f32(d) && d > 0 {dist_sum += d; dist_n += 1}
    }
    if rad_n > 0 {
        mean_r := rad_sum / f32(rad_n)
        mean_d := dist_sum / f32(dist_n) if dist_n > 0 else f32(0)
        out.backstop_radius = mean_r
        if cfg.use_legacy_backstop {
            out.backstop_distance = max(mean_d - mean_r, 0)
        } else {
            out.backstop_distance = max(mean_d, 0)
        }
    }
    return out
}

// Maps bone-local colliders to the target skeleton's joint indices (case-insensitive)
// up to cloth.CLOTH_COLLIDERS_MAX.
cloth_colliders_from_source :: proc(src: ^Cloth_Source, bone_names: []string) -> (out: mcloth.Cloth_Colliders, dropped: int) {
    if src == nil {return}
    find_bone :: proc(names: []string, want: string) -> i32 {
        if want == "" {return -1}
        for name, i in names {
            if strings.equal_fold(name, want) {return i32(i)}
        }
        return -1
    }
    for c in src.colliders {
        if !finite3(c.point_a) || !finite3(c.point_b) || !finite_f32(c.radius) || !(c.radius > 0) {
            dropped += 1
            continue
        }
        joint: i32 = -1
        if len(bone_names) > 0 {
            joint = find_bone(bone_names, c.bone)
            if c.bone != "" && joint < 0 {
                dropped += 1
                continue
            }
        }
        if int(out.count) >= mcloth.CLOTH_COLLIDERS_MAX {
            dropped += 1
            continue
        }
        out.items[out.count] = {
            point_a  = c.point_a,
            radius   = c.radius,
            point_b  = c.point_b,
            bone     = joint,
            kind     = c.kind,
            friction = clamp(c.friction, 0, 1),
        }
        out.count += 1
    }
    return out, dropped
}
