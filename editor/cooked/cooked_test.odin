package cooked

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "mirai:asset"
import shaders "mirai:cook/shaders"
import "mirai:std/base"

@(test)
cooked_material_builds_native_v6_subsurface_and_foliage :: proc(t:^testing.T) {
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc:=mem.dynamic_arena_allocator(&arena)

    Case :: struct {
        json:string,
        alpha:asset.Alpha_Mode,
        unlit:bool,
        want_sss:bool,
        want_dt:bool,
    }
    cases:=[]Case{
        {
            json=`{"Name":"MI_Skin","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_Subsurface","TwoSided":false,
                "Scalars":{"Roughness":{"Value":0.45,"From":"MI_Skin"},"SubsurfaceOpacity":{"Value":0.2,"From":"MI_Skin"},"SubsurfaceRadius":{"Value":1.5,"From":"MI_Skin"}},
                "Vectors":{"BaseColor":{"Value":[0.8,0.6,0.5,1],"From":"MI_Skin"},"SubsurfaceColor":{"Value":[0.95,0.25,0.15,1],"From":"MI_Skin"}},
                "Textures":{"DiffuseMap":{"Value":"/Game/T_Skin_D.T_Skin_D","From":"MI_Skin"},"NormalMap":{"Value":"/Game/T_Skin_N.T_Skin_N","From":"MI_Skin"},"SpecularMasks":{"Value":"/Game/T_Skin_S.T_Skin_S","From":"MI_Skin"}}}`,
            alpha=.Opaque,want_sss=true,
        },
        {
            json=`{"Name":"MI_Leaf","BlendMode":"BLEND_Masked","ShadingModel":"MSM_TwoSidedFoliage","TwoSided":true,"OpacityMaskClipValue":0.4,
                "Vectors":{"BaseColor":{"Value":[0.2,0.5,0.1,1],"From":"MI_Leaf"},"SubsurfaceColor":{"Value":[0.4,0.8,0.1,1],"From":"MI_Leaf"}},
                "Textures":{"BaseColor":{"Value":"/Game/T_Leaf_D.T_Leaf_D","From":"MI_Leaf"},"OpacityMask":{"Value":"/Game/T_Leaf_M.T_Leaf_M","From":"MI_Leaf"}}}`,
            alpha=.Mask,want_dt=true,
        },
        {
            json=`{"Name":"MI_Slash","BlendMode":"BLEND_Additive","ShadingModel":"MSM_Unlit","TwoSided":true,
                "Scalars":{"EmissiveIntensity":4.0},"Vectors":{"EmissiveColor":[0.2,0.7,1.0,1.0]}}`,
            alpha=.Additive,unlit=true,
        },
    }
    for tc in cases {
        cm,err:=cooked_material_parse(tc.json,alloc)
        _,bad:=err.?
        if !testing.expect(t,!bad) {continue}
        testing.expect_value(t,cm.info.alpha_mode,tc.alpha)
        testing.expect_value(t,cm.info.unlit,tc.unlit)
        if tc.want_sss {
            // UE MSM_Subsurface inverts Opacity: 1 - 0.2 = 0.8 scatter weight.
            testing.expectf(t,abs(cm.info.subsurface.weight-0.8)<1e-4,"sss weight %v",cm.info.subsurface.weight)
            testing.expectf(t,abs(cm.info.subsurface.radius-0.015)<1e-4,"sss radius %v",cm.info.subsurface.radius)
            testing.expectf(t,abs(cm.info.subsurface.color.x-0.95)<1e-4,"sss color %v",cm.info.subsurface.color)
            testing.expect_value(t,cm.texture_paths[.Base_Color],"/Game/T_Skin_D.T_Skin_D")
            testing.expect_value(t,cm.texture_paths[.Normal],"/Game/T_Skin_N.T_Skin_N")
            // SpecularMasks MUST classify as Metallic_Roughness (never Mask) with Specular_Metallic_Roughness layout.
            testing.expect_value(t,cm.texture_paths[.Metallic_Roughness],"/Game/T_Skin_S.T_Skin_S")
            testing.expect_value(t,cm.texture_paths[.Mask],"")
            testing.expect_value(t,cm.smr_layout,SMR_Layout.Specular_Metallic_Roughness)
        }
        if tc.want_dt {
            testing.expect(t,cm.info.diffuse_transmission.weight>0.5)
            testing.expect_value(t,cm.info.subsurface.weight,f32(0))
            testing.expect_value(t,cm.texture_paths[.Mask],"/Game/T_Leaf_M.T_Leaf_M")
        }
        // Round-trip as real Mirai .mat v6 bytes!
        raw,berr:=cooked_material_bytes(&cm,alloc)
        testing.expect_value(t,berr,asset.Error.None)
        testing.expect(t,len(raw)>0)
        types:asset.Types
        asset.types_init(&types)
        defer asset.types_destroy(&types)
        a:asset.Asset
        testing.expect_value(t,asset.asset_open(&a,raw),asset.Error.None)
        defer asset.asset_close(&a)
        view,verr:=asset.material_view(&a,&types)
        testing.expect_value(t,verr,asset.Error.None)
        testing.expect_value(t,view.info.alpha_mode,tc.alpha)
        testing.expect_value(t,view.info.subsurface.weight,cm.info.subsurface.weight)
        testing.expect_value(t,view.info.diffuse_transmission.weight,cm.info.diffuse_transmission.weight)
    }
}

@(test)
cooked_sockets_and_anim_events_convert_cleanly :: proc(t:^testing.T) {
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc:=mem.dynamic_arena_allocator(&arena)

    // UE cm Z-up socket -> Mirai metres +Y up -Z forward: (100, 200, 50) cm -> (2.0, 0.5, -1.0) m.
    ue_json:=`{"Sockets":[{"SocketName":"WeaponTip","BoneName":"weapon_r","RelativeLocation":{"X":100,"Y":200,"Z":50},"RelativeRotation":{"Pitch":0,"Yaw":90,"Roll":0},"RelativeScale":{"X":1,"Y":2,"Z":3}}]}`
    socks,err:=cooked_sockets_parse(ue_json,alloc)
    _,bad:=err.?
    testing.expect(t,!bad && len(socks)==1)
    if len(socks)==1 {
        testing.expect_value(t,socks[0].name,"WeaponTip")
        testing.expect_value(t,socks[0].bone,"weapon_r")
        testing.expectf(t,math.abs(socks[0].position.x-2.0)<1e-5 && math.abs(socks[0].position.y-0.5)<1e-5 && math.abs(socks[0].position.z-(-1.0))<1e-5,"pos %v",socks[0].position)
        testing.expect_value(t,socks[0].scale,[3]f32{2,3,1})
    }

    // glTF node extras.socket preserves bone parent and right-handed metres.
    gltf_json:=`{"nodes":[{"name":"hand_r","children":[1]},{"name":"GripSocket","translation":[0.1,0.2,-0.3],"rotation":[0,0,0,1],"extras":{"socket":true}}]}`
    gsocks,gerr:=cooked_sockets_parse(gltf_json,alloc)
    _,gbad:=gerr.?
    testing.expect(t,!gbad && len(gsocks)==1)
    if len(gsocks)==1 {
        testing.expect_value(t,gsocks[0].name,"GripSocket")
        testing.expect_value(t,gsocks[0].bone,"hand_r")
        testing.expect_value(t,gsocks[0].position,[3]f32{0.1,0.2,-0.3})
    }

    // Cooked anim events JSON.
    ev_json:=`{"asset":"AM_Combo","length":1.25,"rate_scale":1.1,
        "notifies":[
            {"name":"SwingSFX","class":"AnimNotify_PlaySound","state":false,
             "time":0,"trigger_time":0.0001,"track":0},
            {"name":"HitWindow","class":"AnimNotifyState_Melee","state":true,
             "time":0.2,"trigger_time":0.2001,"end_trigger_time":0.5499,"start":0.2,"end":0.55,"duration":0.35,
             "track":6,"properties":{"Context":"MeleeSwing"}}],
        "sync_markers":[{"name":"RightFootDown","time":0.4}],
        "sections":[{"name":"Combo1","start":0,"end":0.75,"next":"Loop"},
                    {"name":"Loop","start":0.75,"end":1.25,"next":"Loop"}]}`
    ev,everr:=cooked_anim_events_parse(ev_json)
    defer cooked_anim_events_destroy(&ev)
    if !testing.expect(t,everr==nil) {return}
    testing.expect_value(t,ev.name,"AM_Combo")
    testing.expect_value(t,ev.length,f32(1.25))
    testing.expect_value(t,ev.rate_scale,f32(1.1))
    if testing.expect_value(t,len(ev.notifies),2) {
        point,state:=ev.notifies[0],ev.notifies[1]
        testing.expect(t,!point.state && point.name=="SwingSFX" && point.time==0)
        testing.expect_value(t,point.trigger_time,f32(0.0001))
        testing.expect_value(t,point.end_trigger_time,point.trigger_time)
        testing.expect_value(t,state.end_trigger_time,f32(0.5499))
        testing.expect(t,state.state && state.class=="AnimNotifyState_Melee")
        testing.expect_value(t,state.track,6)
        testing.expect_value(t,state.start,f32(0.2))
        testing.expect_value(t,state.end,f32(0.55))
        testing.expect_value(t,state.duration,f32(0.35))
        testing.expect_value(t,json_str(state.properties["Context"]),"MeleeSwing")
    }
    if testing.expect_value(t,len(ev.sync_markers),1) {
        testing.expect_value(t,ev.sync_markers[0],Cooked_Anim_Sync{"RightFootDown",0.4})
    }
    if testing.expect_value(t,len(ev.sections),2) {
        testing.expect_value(t,ev.sections[1],Cooked_Anim_Section{"Loop",0.75,1.25,"Loop"})
    }
    for bad in ([?]string{
        `{"Name":"Legacy","Length":1}`,
        `{"asset":"A","length":1,"notifies":[{"state":false,"time":0,"name":"N","track":"1"}]}`,
        `{"asset":"A","length":1,"notifies":[{"state":true,"time":0,"name":"N","track":0,
          "start":0.5,"end":0.2}]}`,
        `{"asset":"A","length":1,"notifies":[{"state":false,"time":0,"name":"N","track":0,
          "trigger_time":"0"}]}`,
        `{"asset":"A","length":1,"notifies":[{"state":true,"time":0,"name":"N","track":0,
          "start":0,"end":0.2,"end_trigger_time":-0.1}]}`,
        `{"asset":"A","length":1,"sections":[null]}`,
    }) {
        rejected,err:=cooked_anim_events_parse(bad)
        testing.expect(t,err!=nil)
        cooked_anim_events_destroy(&rejected)
    }

    // Hostile JSON returns structured Error without crashing.
    _,herr:=cooked_material_parse("{broken",alloc)
    _,hbad:=herr.?
    testing.expect(t,hbad)
}

// Table-driven check across all 6 native Mirai cooked material archetype templates:
// verifies canonical sidecar parsing, .mat v6 round-trip, and real slangc compilation.
@(test)
cooked_material_six_archetypes_roundtrip_and_compile_slang :: proc(t:^testing.T) {
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc:=mem.dynamic_arena_allocator(&arena)

    Case :: struct {
        label:string,
        json:string,
        want_arch:Material_Archetype,
        want_alpha:asset.Alpha_Mode,
        want_two_sided:bool,
        want_sss:bool,
        want_dt:bool,
        want_stylized:bool,
        want_snippets:[]string,
    }
    cases:=[]Case{
        {
            label="standard_smr",
            json=`{"name":"MI_MetalProp","archetype":"standard","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
                "parameters":{"RoughnessMin":0.2,"RoughnessMax":0.85,"Metallic":0.1,"SubsurfaceWeight":0.4,"BaseColor":[0.7,0.7,0.75,1]},
                "textures":{"Diffuse":"/Game/T_Prop_D.T_Prop_D","Normal":"/Game/T_Prop_N.T_Prop_N","SpecularMasks":"/Game/T_Prop_S.T_Prop_S","MasksTexture":"/Game/T_Prop_M.T_Prop_M"}}`,
            want_arch=.Standard_SMR,want_alpha=.Opaque,want_sss=true,
            want_snippets={"//! mirai surface Cooked_Standard_SMR","cooked_normal_gl","s.subsurface_weight","s.occlusion"},
        },
        {
            label="foliage_3color",
            json=`{"name":"MI_PineTree","archetype":"foliage","BlendMode":"BLEND_Masked","ShadingModel":"MSM_TwoSidedFoliage","TwoSided":true,"OpacityMaskClipValue":0.35,
                "parameters":{"Color1_Base":[0.18,0.42,0.1,1],"Color2_Lit":[0.35,0.65,0.15,1],"Color3_Shadows":[0.08,0.2,0.05,1],
                    "FlowerColorMult":[0.95,0.4,0.6,1],"IsFlowers":true,"RoughnessMin":0.3,"RoughnessMax":0.8},
                "textures":{"Diffuse":"/Game/T_Leaf_D.T_Leaf_D","Normal":"/Game/T_Leaf_N.T_Leaf_N","MasksTexture":"/Game/T_Leaf_M.T_Leaf_M"}}`,
            want_arch=.Foliage_3Color,want_alpha=.Mask,want_two_sided=true,want_dt=true,
            want_snippets={"//! mirai surface Cooked_Foliage_3Color","masks.b * 2.0","flower_color_mult","s.diffuse_transmission_color"},
        },
        {
            label="layered_uv1",
            json=`{"name":"MI_Building_Brick","archetype":"layered","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
                "parameters":{"Tiling":2.0,"RoughnessMin":0.3,"RoughnessMax":0.9},
                "textures":{"Diffuse":"/Game/T_L1_D.T_L1_D","Diffuse_Texture_2":"/Game/T_L2_D.T_L2_D","Diffuse_Texture_3":"/Game/T_L3_D.T_L3_D",
                    "Normal_Texture_2":"/Game/T_L2_N.T_L2_N","ORM_Texture_6":"/Game/T_L6_ORM.T_L6_ORM"}}`,
            want_arch=.Layered_UV1,want_alpha=.Opaque,
            want_snippets={"//! mirai surface Cooked_Layered_UV1","ctx.uv1.x","t_diff_5","t_orm_5"},
        },
        {
            label="toon",
            json=`{"name":"MI_Hero_Toon","archetype":"toon","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
                "parameters":{"BaseColor":[0.9,0.25,0.2,1],"ShadowColor":[0.3,0.15,0.25,1],"ToonSteps":4,"SpecThreshold":0.7},
                "textures":{"Diffuse":"/Game/T_Toon_D.T_Toon_D","Normal":"/Game/T_Toon_N.T_Toon_N"}}`,
            want_arch=.Stylized,want_alpha=.Opaque,want_stylized=true,
        },
        {
            label="glass",
            json=`{"name":"MI_Window_Glass","archetype":"glass","BlendMode":"BLEND_Translucent","ShadingModel":"MSM_ThinTranslucent",
                "parameters":{"BaseColor":[0.85,0.95,1.0,1],"Opacity":0.3,"IOR":1.52,"FresnelExponent":4.0},
                "textures":{"Normal":"/Game/T_Glass_N.T_Glass_N"}}`,
            want_arch=.Glass,want_alpha=.Blend,
            want_snippets={"//! mirai surface Cooked_Glass","glass_params","s.specular_ior"},
        },
        {
            label="skin_sss",
            json=`{"name":"MI_Char_Skin","archetype":"skin","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_SubsurfaceProfile",
                "parameters":{"BaseColor":[0.85,0.62,0.5,1],"SubsurfaceColor":[0.95,0.3,0.18,1],"SubsurfaceOpacity":0.9,"SubsurfaceRadius":1.2,"RoughnessMin":0.25,"RoughnessMax":0.7},
                "textures":{"Diffuse":"/Game/T_Skin_D.T_Skin_D","Normal":"/Game/T_Skin_N.T_Skin_N","SpecularMasks":"/Game/T_Skin_S.T_Skin_S","MasksTexture":"/Game/T_Skin_M.T_Skin_M"}}`,
            want_arch=.Skin_SSS,want_alpha=.Opaque,want_sss=true,
            want_snippets={"//! mirai surface Cooked_Skin_SSS","s.subsurface_weight = saturate(p.skin_bounds.z * m.b)","s.subsurface_radius"},
        },
    }

    folder:=".mirai/tmp/cooked-archetypes-test"
    _=os.make_directory_all(folder)
    root,cwd_err:=os.get_working_directory(context.temp_allocator)

    for tc in cases {
        cm,err:=cooked_material_parse(tc.json,alloc)
        _,bad:=err.?
        if !testing.expectf(t,!bad,"%s parse failed: %v",tc.label,err) {continue}
        testing.expect_value(t,cm.archetype,tc.want_arch)
        testing.expect_value(t,cm.info.alpha_mode,tc.want_alpha)
        testing.expect_value(t,cm.info.two_sided,tc.want_two_sided)
        if tc.want_sss {testing.expectf(t,cm.info.subsurface.weight>0,"%s expected subsurface weight > 0",tc.label)}
        if tc.want_dt {testing.expectf(t,cm.info.diffuse_transmission.weight>0,"%s expected diffuse transmission > 0",tc.label)}
        testing.expect_value(t,cm.info.stylized.enabled,tc.want_stylized)
        if tc.want_stylized {
            layers:=asset.material_layers(&cm.info)
            testing.expectf(t,layers==asset.Material_Layers{.Stylized},"%s layers %v",tc.label,layers)
            testing.expectf(t,cm.program_source=="" && cm.program_name=="" && base.text_get(cm.info.program[:])=="","%s needs no program",tc.label)
            testing.expectf(t,cm.texture_paths[.Base_Color]!="" && cm.texture_paths[.Normal]!="","%s keeps its maps",tc.label)
        }
        for snip in tc.want_snippets {
            testing.expectf(t,strings.contains(cm.program_source,snip),"%s missing %q in Slang:\n%s",tc.label,snip,cm.program_source)
        }
        // Round-trip .mat v6 bytes (including program_parameters).
        raw,berr:=cooked_material_bytes(&cm,alloc)
        testing.expect_value(t,berr,asset.Error.None)
        types:asset.Types
        asset.types_init(&types)
        a:asset.Asset
        testing.expect_value(t,asset.asset_open(&a,raw),asset.Error.None)
        view,verr:=asset.material_view(&a,&types)
        testing.expect_value(t,verr,asset.Error.None)
        testing.expect_value(t,len(view.parameters),len(cm.program_parameters))
        asset.asset_close(&a)
        asset.types_destroy(&types)
        // Verify Slang compiles cleanly with Mirai's shader checker / slangc (must actually run).
        if !tc.want_stylized && testing.expectf(t,cwd_err==nil,"cwd failed: %v",cwd_err) {
            shader_path,_:=filepath.join({folder,fmt.tprintf("%s.slang",cm.program_name)},context.temp_allocator)
            _=os.write_entire_file(shader_path,transmute([]u8)cm.program_source)
            res:=shaders.program_check({root=root,project=folder,path=shader_path},context.temp_allocator)
            testing.expectf(t,res.error=="" && res.errors==0 && res.compiled,"%s Slang compile failed: %s %v",tc.label,res.error,res.diagnostics)
        }
    }
}

// The stylized layer of a cel material: softness from the ramp (softness, then sharpness, then
// bands), shade from a tint or a shadow color over the base color, hostile values kept in range.
@(test)
stylized_softness_and_shade_come_from_the_cel_ramp :: proc(t:^testing.T) {
    nan:=math.nan_f32()
    inf:=math.inf_f32(1)
    Case :: struct {
        label:string,
        scalars:[]Cooked_Scalar,
        vectors:[]Cooked_Vector,
        base:[3]f32,
        softness:f32,
        shade:[3]f32,
    }
    cases:=[]Case{
        {label="defaults",base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,1}},
        {label="one band",scalars={{name="ToonSteps",value=1}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,1}},
        {label="two bands",scalars={{name="ToonSteps",value=2}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,1}},
        {label="six bands",scalars={{name="CelBands",value=6}},base={1,1,1},softness=0.5,shade={1,1,1}},
        {label="ten bands",scalars={{name="RampSteps",value=10}},base={1,1,1},softness=1,shade={1,1,1}},
        {label="huge bands",scalars={{name="ToonSteps",value=1e30}},base={1,1,1},softness=1,shade={1,1,1}},
        {label="infinite bands",scalars={{name="ToonSteps",value=inf}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,1}},
        {label="negative bands",scalars={{name="ToonSteps",value=-3}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,1}},
        {label="nan bands",scalars={{name="ToonSteps",value=nan}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,1}},
        {label="smooth ramp",scalars={{name="RampSmoothness",value=0.3},{name="ToonSteps",value=2}},base={1,1,1},softness=0.3,shade={1,1,1}},
        {label="softness over range",scalars={{name="ToonSoftness",value=7}},base={1,1,1},softness=1,shade={1,1,1}},
        {label="negative softness",scalars={{name="ShadowSoftness",value=-1}},base={1,1,1},softness=0,shade={1,1,1}},
        {label="sharp ramp",scalars={{name="RampSharpness",value=0.9}},base={1,1,1},softness=0.1,shade={1,1,1}},
        {label="nan sharpness falls to bands",scalars={{name="ToonSharpness",value=nan},{name="CelBands",value=6}},base={1,1,1},softness=0.5,shade={1,1,1}},
        {label="shadow color over base",vectors={{name="ShadowColor",value={0.45,0.125,0.5,1}}},base={0.9,0.25,0.5},softness=STYLIZED_HARD_EDGE,shade={0.5,0.5,1}},
        {label="shadow color brighter than base",vectors={{name="ToonShadowColor",value={2,0.5,0,1}}},base={0.5,0,0.5},softness=STYLIZED_HARD_EDGE,shade={1,1,0}},
        {label="hostile shadow color",vectors={{name="ShadowColor",value={nan,-4,1e30,1}}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,0,1}},
        {label="tint as it is",vectors={{name="ShadowTint",value={0.45,0.4,0.7,1}},{name="ShadowColor",value={0,0,0,1}}},base={0.2,0.2,0.2},softness=STYLIZED_HARD_EDGE,shade={0.45,0.4,0.7}},
        {label="hostile tint",vectors={{name="ShadeTint",value={inf,nan,-1,1}}},base={1,1,1},softness=STYLIZED_HARD_EDGE,shade={1,1,0}},
    }
    for tc in cases {
        m:Cooked_Material
        m.scalars,m.vectors=tc.scalars,tc.vectors
        m.info.base_color=tc.base
        st:=stylized_from_ramp(&m)
        testing.expectf(t,st.enabled,"%s: enabled",tc.label)
        testing.expectf(t,abs(st.softness-tc.softness)<1e-5,"%s: softness %v, want %v",tc.label,st.softness,tc.softness)
        for c in 0..<3 {
            testing.expectf(t,abs(st.shade[c]-tc.shade[c])<1e-5,"%s: shade %v, want %v",tc.label,st.shade,tc.shade)
        }
    }
}

// Verifies SpecularMasks vs ORM packing detection, no blind SSS on Standard_SMR,
// strict mutual exclusivity between subsurface and diffuse_transmission,
// collision-free <= 63-byte program names, active texture binding, nearest-later
// marker pairing, and zero memory leaks under Odin's default tracking allocator.
@(test)
cooked_review_invariants_and_zero_leaks :: proc(t:^testing.T) {
    // 1. Standard_SMR with MasksTexture + SpecularMasks (SwizzleRoughnessToGreen) must NOT blindly enable SSS,
    //    and opaque PBR MasksTexture binds to program t_masks rather than alpha-cutout maps.mask.
    std_json:=`{"name":"MI_Rock","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
        "StaticSwitches":{"SwizzleRoughnessToGreen":true},
        "textures":{"Diffuse":"/Game/T_Rock_D","SpecularMasks":"/Game/T_Rock_S","MasksTexture":"/Game/T_Rock_M"}}`
    cm,err:=cooked_material_parse(std_json)
    defer cooked_material_destroy(&cm)
    _,bad:=err.?
    testing.expect(t,!bad)
    testing.expect_value(t,cm.archetype,Material_Archetype.Standard_SMR)
    testing.expect_value(t,cm.info.subsurface.weight,f32(0))
    testing.expect_value(t,cm.smr_layout,SMR_Layout.Specular_Roughness_Metallic)
    testing.expect_value(t,cm.texture_paths[.Metallic_Roughness],"/Game/T_Rock_S")
    testing.expect_value(t,cm.texture_paths[.Mask],"")
    testing.expect(t,strings.contains(cm.program_source,"cooked_unpack_smr("))

    // Word-boundary token matching: "T_Uniform_D", "T_Storm_D", "T_Transform_D" must stay Base_Color, never ORM.
    for uname in ([]string{"T_Uniform_D","T_Storm_D","T_Transform_D"}) {
        kind,matched:=classify_texture_slot(uname)
        testing.expectf(t,matched && kind==.Base_Color,"%s misclassified as %v",uname,kind)
    }
    orm_kind,orm_ok:=classify_texture_slot("T_Prop_ORM")
    testing.expect(t,orm_ok && orm_kind==.Metallic_Roughness)

    // Foliage MasksTexture records mask_alpha_channel=0 (R->A swizzle note) and omits dead s.alpha = masks.r / fake backface hack.
    fol_json:=`{"name":"MI_Foliage_Test","archetype":"foliage","BlendMode":"BLEND_Masked","ShadingModel":"MSM_TwoSidedFoliage",
        "textures":{"Diffuse":"/Game/T_Leaf_D","MasksTexture":"/Game/T_Leaf_M"}}`
    cm_fol,fol_err:=cooked_material_parse(fol_json)
    defer cooked_material_destroy(&cm_fol)
    testing.expect(t,fol_err==nil)
    testing.expect_value(t,cm_fol.mask_alpha_channel,u8(0))
    testing.expect(t,len(cm_fol.notes)>0)
    testing.expect(t,!strings.contains(cm_fol.program_source,"s.alpha = masks.r"))
    testing.expect(t,!strings.contains(cm_fol.program_source,"dot(ctx.normal, ctx.vertex_normal)"))

    // Glass emits honest notes without fake dot(n, vertex_normal) view hacks or 0.15 emission.
    glass_json:=`{"name":"MI_CleanGlass","archetype":"glass","parameters":{"IOR":1.52,"FresnelExponent":4.0}}`
    cm_glass,g_err:=cooked_material_parse(glass_json)
    defer cooked_material_destroy(&cm_glass)
    testing.expect(t,g_err==nil && len(cm_glass.notes)>0)
    testing.expect(t,!strings.contains(cm_glass.program_source,"dot(n, normalize(ctx.vertex_normal))"))
    testing.expect(t,!strings.contains(cm_glass.program_source,"s.emission"))

    // A cel material is Mirai's stylized layer, never light quantized in a program: its spec band
    // and its bands past one edge are notes; a clean one has none.
    Toon_Case :: struct {json:string,arch:Material_Archetype,notes:int}
    toon_cases:=[]Toon_Case{
        {`{"name":"MI_CleanToon","archetype":"toon"}`,.Stylized,0},
        {`{"name":"MI_Hero","StaticSwitches":{"CelShading":true},"parameters":{"ToonSteps":4,"SpecThreshold":0.7}}`,.Stylized,2},
        {`{"name":"MI_Hero_Toon","parameters":{"ToonSteps":2}}`,.Stylized,0},
        {`{"name":"MI_Outline_Toon","ShadingModel":"MSM_Unlit"}`,.Standard_SMR,0},
    }
    for tc in toon_cases {
        cm_toon,t_err:=cooked_material_parse(tc.json)
        testing.expectf(t,t_err==nil,"%s: %v",tc.json,t_err)
        testing.expectf(t,cm_toon.archetype==tc.arch && len(cm_toon.notes)==tc.notes,"%s: %v with notes %v",tc.json,cm_toon.archetype,cm_toon.notes)
        testing.expect_value(t,cm_toon.info.stylized.enabled,tc.arch==.Stylized)
        testing.expect(t,!strings.contains(cm_toon.program_source,"floor(shade"))
        cooked_material_destroy(&cm_toon)
    }

    // Bind textures into both Material_Info.maps and program_parameters and round-trip .mat v6.
    resolver :: proc(path:string,user:rawptr) -> base.Asset_Id {
        return {base.hash64(transmute([]u8)path)|1,1}
    }
    cooked_material_bind_textures(&cm,resolver)
    testing.expect(t,cm.info.maps.base_color.texture!={})
    testing.expect(t,cm.info.maps.metallic_roughness.texture!={})
    bound_params:=0
    for p in cm.program_parameters {if p.kind==.Texture && p.texture!={} {bound_params+=1}}
    testing.expect_value(t,bound_params,3)
    raw,berr:=cooked_material_bytes(&cm)
    defer delete(raw)
    testing.expect_value(t,berr,asset.Error.None)

    // 2. Mutual exclusivity: conflicting ShadingModel + archetype override still passes asset.material_check.
    conflict_fol:=`{"name":"MI_Conflict_Fol","archetype":"foliage","ShadingModel":"MSM_Subsurface",
        "Scalars":{"SubsurfaceOpacity":0.2},"Vectors":{"SubsurfaceColor":[0.9,0.2,0.1,1]}}`
    cf,ferr:=cooked_material_parse(conflict_fol)
    defer cooked_material_destroy(&cf)
    testing.expect(t,ferr==nil)
    testing.expect_value(t,cf.info.subsurface.weight,f32(0))
    testing.expect(t,cf.info.diffuse_transmission.weight>0)
    fraw,fberr:=cooked_material_bytes(&cf)
    defer delete(fraw)
    testing.expect_value(t,fberr,asset.Error.None)

    conflict_skin:=`{"name":"MI_Conflict_Skin","archetype":"skin","ShadingModel":"MSM_TwoSidedFoliage",
        "Vectors":{"SubsurfaceColor":[2.5,0.4,-0.2,1]}}`
    cs,serr:=cooked_material_parse(conflict_skin)
    defer cooked_material_destroy(&cs)
    testing.expect(t,serr==nil)
    testing.expect_value(t,cs.info.diffuse_transmission.weight,f32(0))
    testing.expect(t,cs.info.subsurface.weight>0)
    // Clamped SSS color in both Material_Info and sss_params.
    testing.expect(t,cs.info.subsurface.color.x<=1 && cs.info.subsurface.color.z>=0)
    for &p in cs.program_parameters {
        if base.text_get(p.name[:])=="sss_params" {
            testing.expect(t,p.value[0]<=1 && p.value[2]>=0)
        }
    }
    sraw,sberr:=cooked_material_bytes(&cs)
    defer delete(sraw)
    testing.expect_value(t,sberr,asset.Error.None)

    // 3. Long program names stay <= 63 bytes, match info.program verbatim, and never collide.
    long_a:=`{"name":"MI_VeryLongExampleMaterialAssetNameThatExceedsMiraiSixtyFourByteLimit_VariantA"}`
    long_b:=`{"name":"MI_VeryLongExampleMaterialAssetNameThatExceedsMiraiSixtyFourByteLimit_VariantB"}`
    ca,_:=cooked_material_parse(long_a)
    defer cooked_material_destroy(&ca)
    cb,_:=cooked_material_parse(long_b)
    defer cooked_material_destroy(&cb)
    testing.expect(t,len(ca.program_name)<=asset.MATERIAL_NAME_BYTES-1)
    testing.expect(t,len(cb.program_name)<=asset.MATERIAL_NAME_BYTES-1)
    testing.expect(t,ca.program_name!=cb.program_name)
    testing.expect_value(t,base.text_get(ca.info.program[:]),ca.program_name)
    testing.expect_value(t,base.text_get(cb.info.program[:]),cb.program_name)

    // 4. Sockets & anim events destroy cleanly with 0 leaks + unsorted multi-pair markers pair with nearest later end.
    socks,_:=cooked_sockets_parse(`{"Sockets":[{"SocketName":"Tip","BoneName":"hand_r","RelativeLocation":{"X":10,"Y":0,"Z":0}}]}`)
    defer cooked_sockets_destroy(socks)
    testing.expect_value(t,len(socks),1)

    ev,_:=cooked_anim_events_parse(`{"asset":"AM_Combo","length":2.0,"notifies":[
        {"name":"Trail_Off","state":false,"track":0,"time":1.20},
        {"name":"Trail_On","state":false,"track":0,"time":0.10},
        {"name":"Trail_On","state":false,"track":0,"time":0.80},
        {"name":"Trail_Off","state":false,"track":0,"time":0.40}
    ],"sync_markers":[{"name":"Step","time":0.5}]}`)
    defer cooked_anim_events_destroy(&ev)
    markers:=cooked_anim_markers(&ev)
    defer cooked_anim_markers_destroy(markers)
    tl:=cooked_anim_timeline_events(&ev)
    defer cooked_anim_timeline_events_destroy(tl)
    paired:=cooked_anim_paired_spans(&ev)
    defer cooked_anim_paired_spans_destroy(paired)
    if testing.expect_value(t,len(paired),2) {
        testing.expectf(t,math.abs(paired[0].start_time-0.10)<1e-4 && math.abs(paired[0].end_time-0.40)<1e-4,"pair0 %v",paired[0])
        testing.expectf(t,math.abs(paired[1].start_time-0.80)<1e-4 && math.abs(paired[1].end_time-1.20)<1e-4,"pair1 %v",paired[1])
    }
}

// Verifies animation events emit Mirai Animation_Marker_Desc spans (.Span_Begin/.Span_End)
// and paired point marker spans compatible with vfx_animation.Particle_Animation_Span
// and abilities.Ability_Window.span.
@(test)
cooked_anim_events_emit_mirai_spans_and_paired_markers :: proc(t:^testing.T) {
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc:=mem.dynamic_arena_allocator(&arena)

    ev_json:=`{"asset":"AM_Slash","length":1.2,"rate_scale":1.0,
        "notifies":[
            {"name":"FortMeleeAnimTrails_On","state":false,"track":0,"class":"AnimNotify_Trail","time":0.12},
            {"name":"SwingSFX","state":false,"track":0,"class":"AnimNotify_PlaySound","time":0.15},
            {"name":"FortMeleeAnimTrails_Off","state":false,"track":0,"class":"AnimNotify_Trail","time":0.42},
            {"name":"MeleeHitWindow","class":"AnimNotifyState_Melee","state":true,
             "time":0.18,"track":2,"start":0.18,"end":0.40}
        ],
        "sync_markers":[{"name":"FootPlant","time":0.30}],
        "sections":[{"name":"Slash1","start":0.0,"end":0.55},{"name":"Recovery","start":0.55,"end":1.2}]}`

    ev,err:=cooked_anim_events_parse(ev_json,alloc)
    _,bad:=err.?
    if !testing.expect(t,!bad) {return}

    // Native Mirai Animation_Marker_Desc (duration > 0 -> .Span_Begin/.Span_End).
    markers:=cooked_anim_markers(&ev,alloc)
    testing.expect_value(t,len(markers),7)
    found_hit:=false
    for m in markers {
        if m.name=="MeleeHitWindow" {
            found_hit=true
            testing.expectf(t,math.abs(m.time-0.18)<1e-4 && math.abs(m.duration-0.22)<1e-4,"hit window %v",m)
        }
    }
    testing.expect(t,found_hit)

    // Timeline expansion (.Span_Begin / .Span_End + .Marker).
    tl:=cooked_anim_timeline_events(&ev,alloc)
    testing.expect_value(t,len(tl),6)
    begins,ends,points:=0,0,0
    for e in tl {
        switch e.kind {
        case .Span_Begin: begins+=1
        case .Span_End: ends+=1
        case .Marker: points+=1
        }
    }
    testing.expect(t,begins==1 && ends==1 && points==4)

    // Paired point markers for Particle_Animation_Span (span + end_marker).
    paired:=cooked_anim_paired_spans(&ev,alloc)
    if testing.expect_value(t,len(paired),1) {
        testing.expect_value(t,paired[0].base_name,"FortMeleeAnimTrails")
        testing.expect_value(t,paired[0].start_marker,"FortMeleeAnimTrails_On")
        testing.expect_value(t,paired[0].end_marker,"FortMeleeAnimTrails_Off")
        testing.expectf(t,math.abs(paired[0].start_time-0.12)<1e-4 && math.abs(paired[0].end_time-0.42)<1e-4,"paired times %v",paired[0])
    }
}

// A master shared by many materials declares parameters this one never set: only what the
// instance chain sets (Overridden, or its own name as the origin) gives a tint, an emission or
// a texture, and a trunk of the tree master takes its Trunk_ textures.
@(test)
cooked_material_takes_only_what_the_instance_sets :: proc(t:^testing.T) {
    arena:mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena)
    defer mem.dynamic_arena_destroy(&arena)
    alloc:=mem.dynamic_arena_allocator(&arena)
    blade,err:=cooked_material_parse(`{"Name":"MI_Blade","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
        "Scalars":{"emissive mult":{"Value":5.0,"From":"MI_Blade","Overridden":true},"Roughness":{"Value":0.1,"From":"M_Master"}},
        "Vectors":{"Tint":{"Value":[0,3.8,6,1],"From":"M_Master"},"Emissive Color":{"Value":[1.5,1.5,1.5,1],"From":"MI_Blade","Overridden":true}},
        "Textures":{"Diffuse":{"Value":"/Game/T_Blade_D.T_Blade_D","From":"MI_Blade","Overridden":true},"Detail_Diffuse":{"Value":"/Game/T_Detail_D.T_Detail_D","From":"M_Master"}},
        "Evaluated":{"BaseColorTint":{"R":0,"G":3.8,"B":6,"A":1,"Source":"Tint"}}}`,alloc)
    _,bad:=err.?
    if !testing.expect(t,!bad) {return}
    testing.expect_value(t,blade.info.base_color,[3]f32{1,1,1})
    testing.expect_value(t,blade.info.emission,[3]f32{7.5,7.5,7.5})
    testing.expect_value(t,blade.info.roughness,asset.MATERIAL_DEFAULTS.roughness)
    testing.expect_value(t,blade.texture_paths[.Base_Color],"/Game/T_Blade_D.T_Blade_D")

    off,off_err:=cooked_material_parse(`{"Name":"MI_Body","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
        "StaticSwitches":{"Emissive":{"Value":false,"From":"M_Master"}},
        "Vectors":{"EmissiveColor":{"Value":[0,0.79,1,1],"From":"MI_Body","Overridden":true}}}`,alloc)
    _,bad=off_err.?
    if !testing.expect(t,!bad) {return}
    testing.expect_value(t,off.info.emission,[3]f32{0,0,0})

    trunk,trunk_err:=cooked_material_parse(`{"Name":"MI_Trunk","BlendMode":"BLEND_Opaque","ShadingModel":"MSM_DefaultLit",
        "StaticSwitches":{"IsTrunk":{"Value":true,"From":"MI_Trunk","Overridden":true}},
        "Vectors":{"Color1_Base":{"Value":[0.5,0.4,0.45,1],"From":"MI_Leaves","Overridden":true}},
        "Textures":{"Diffuse":{"Value":"/Game/T_Leaf_D.T_Leaf_D","From":"MI_Leaves","Overridden":true},
            "Trunk_BaseColor":{"Value":"/Game/T_Bark_D.T_Bark_D","From":"MI_Trunk","Overridden":true},
            "Trunk_Normal":{"Value":"/Game/T_Bark_N.T_Bark_N","From":"MI_Trunk","Overridden":true}}}`,alloc)
    _,bad=trunk_err.?
    if !testing.expect(t,!bad) {return}
    testing.expect_value(t,trunk.texture_paths[.Base_Color],"/Game/T_Bark_D.T_Bark_D")
    testing.expect_value(t,trunk.texture_paths[.Normal],"/Game/T_Bark_N.T_Bark_N")
    testing.expect_value(t,trunk.info.base_color,[3]f32{1,1,1})

    leaves,leaves_err:=cooked_material_parse(`{"Name":"MI_Leaves","BlendMode":"BLEND_Masked","ShadingModel":"MSM_DefaultLit",
        "Vectors":{"Color1_Base":{"Value":[0.5,0.4,0.45,1],"From":"MI_Leaves","Overridden":true}}}`,alloc)
    _,bad=leaves_err.?
    if !testing.expect(t,!bad) {return}
    testing.expect_value(t,leaves.info.base_color,[3]f32{0.5,0.4,0.45})
}

// A material keeps what ue5parse says of its refraction and of the motion
// vectors of its flipbook, and whether it distorts: blended, its Refraction
// connected or saying it distorts, with a method other than None. A blended
// lit layer lit through a volume has no highlight, and through one without
// its direction lets half of what it scatters through; one shaded per pixel
// keeps its highlight.
@(test)
cooked_material_keeps_refraction_motion_and_translucent_light :: proc(t:^testing.T) {
    Case :: struct {
        name,json:string,
        distorts:bool,
        method:string,
        motion,scale_parameter:string,
        scale:f32,
        scaled:bool,
        lighting:string,
        specular:f32,     // specular_factor
        transmission:f32, // diffuse_transmission.weight
    }
    cases:=[?]Case{
        {name="refracts",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","ShadingModel":"MSM_Unlit","Refraction":{"Connected":true,"UsesDistortion":false,"Method":"ERefractionMode::RM_IndexOfRefraction","DepthBias":2}}`,
            distorts=true,method="RM_IndexOfRefraction",specular=1},
        {name="flag",json=`{"Name":"M_A","BlendMode":"BLEND_Additive","ShadingModel":"MSM_Unlit","Refraction":{"Connected":false,"UsesDistortion":true,"Method":"ERefractionMode::RM_PixelNormalOffset"}}`,
            distorts=true,method="RM_PixelNormalOffset",specular=1},
        {name="none",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","ShadingModel":"MSM_Unlit","Refraction":{"Connected":true,"Method":"ERefractionMode::RM_None"}}`,
            method="RM_None",specular=1},
        {name="opaque",json=`{"Name":"M_A","BlendMode":"BLEND_Opaque","Refraction":{"Connected":true,"Method":"ERefractionMode::RM_IndexOfRefraction"}}`,
            method="RM_IndexOfRefraction",specular=1},
        {name="motion",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","ShadingModel":"MSM_Unlit","FlipbookMotion":{"Parameter":"MV","Texture":"/Game/T_MV.T_MV","ScaleParameter":"MV Strength","Scale":0.04}}`,
            motion="/Game/T_MV.T_MV",scale_parameter="MV Strength",scale=0.04,scaled=true,specular=1},
        {name="motion unscaled",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","ShadingModel":"MSM_Unlit","FlipbookMotion":{"Parameter":"MV","Texture":"/Game/T_MV.T_MV"}}`,
            motion="/Game/T_MV.T_MV",scale=1,specular=1},
        {name="per pixel",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","TranslucencyLightingMode":"ETranslucencyLightingMode::TLM_SurfacePerPixelLighting"}`,
            lighting="TLM_SurfacePerPixelLighting",specular=1},
        {name="volume",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","TranslucencyLightingMode":"TLM_VolumetricDirectional"}`,
            lighting="TLM_VolumetricDirectional"},
        {name="around",json=`{"Name":"M_A","BlendMode":"BLEND_Translucent","TranslucencyLightingMode":"TLM_VolumetricNonDirectional"}`,
            lighting="TLM_VolumetricNonDirectional",transmission=0.5},
        {name="opaque lighting",json=`{"Name":"M_A","BlendMode":"BLEND_Opaque","TranslucencyLightingMode":"TLM_VolumetricNonDirectional"}`,
            lighting="TLM_VolumetricNonDirectional",specular=1},
    }
    for c in cases {
        m,err:=cooked_material_parse(c.json)
        defer cooked_material_destroy(&m)
        if !testing.expectf(t,err==nil,"%s: %v",c.name,err) {continue}
        testing.expectf(t,cooked_material_distorts(&m)==c.distorts && m.refraction.method==c.method,"%s: %v",c.name,m.refraction)
        motion:=m.flipbook_motion
        testing.expectf(t,motion.texture==c.motion && motion.scale_parameter==c.scale_parameter && motion.scale==c.scale && motion.scaled==c.scaled,"%s: %v",c.name,motion)
        testing.expectf(t,m.translucency_lighting==c.lighting,"%s: %q",c.name,m.translucency_lighting)
        testing.expectf(t,m.info.specular_factor==c.specular && m.info.diffuse_transmission.weight==c.transmission,"%s: specular %v, transmission %v",
            c.name,m.info.specular_factor,m.info.diffuse_transmission.weight)
    }
}
