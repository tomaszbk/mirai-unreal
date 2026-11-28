package unreal_vfx_editor

import "core:strings"
import "core:testing"
import fx "project:plugins/unreal/editor/material/fixture"
import "project:plugins/unreal/editor/level"
import unreal "project:plugins/unreal/editor/package"
import "plugins:vfx/runtime/effect"

// A curve of Unreal with more keys than an effect keeps is sampled at evenly
// spread times, and one that fits keeps its keys; the curves of several
// modules multiply, at the keys of all.
@(test)
unreal_curves_keep_their_keys_or_their_shape :: proc(t:^testing.T) {
    d:Dist
    for i in 0..<3 {d.times[i],d.values[i]=f32(i)*0.5,{f32(i),0,0}}
    d.key_count=3
    c:=life_curve({d})
    testing.expect(t,c.times[0]==0 && c.times[1]==0.5 && c.times[2]==1 && c.values[2]==2 && c.values[7]==2)
    half:=Dist{min={0.5,0.5,0.5},max={0.5,0.5,0.5},found=true}
    ramp:Dist
    ramp.times[0],ramp.times[1],ramp.values[0],ramp.values[1],ramp.key_count=0.25,0.75,{1,1,1},{3,3,3},2
    c=life_curve({d,half,ramp})
    testing.expectf(t,c.times[0]==0 && c.times[1]==0.25 && c.times[2]==0.5 && c.times[3]==0.75 && c.times[4]==1,"%v",c.times)
    testing.expectf(t,c.values[1]==0.5*0.5*1 && c.values[2]==1*0.5*2 && c.values[4]==2*0.5*3,"%v",c.values)
    for i in 0..<20 {d.times[i],d.values[i]=f32(i)/19,{f32(i)/19*4,0,0}}
    d.key_count=20
    c=life_curve({d})
    for i in 0..<effect.PARTICLE_CURVE_KEYS {
        testing.expectf(t,abs(c.values[i]-c.times[i]*4)<1e-4,"key %d of a line: %v at %v",i,c.values[i],c.times[i])
    }
    testing.expect(t,dist_at(d,2)=={4,0,0} && dist_at(d,-1)=={0,0,0})
}

// Colors of Unreal above one give their peak to the intensity of the effect.
@(test)
unreal_colors_above_one_go_to_the_intensity :: proc(t:^testing.T) {
    info:=UNREAL_PARTICLE_DEFAULTS
    colors_set(&info,{4,2,0,1},{1,1,1,2})
    testing.expect(t,info.intensity==4)
    testing.expect(t,info.colors[0]=={1,0.5,0,1} && info.colors[1]=={0.25,0.25,0.25,1})
    testing.expect(t,effect.particle_validate({info=info}).message=="")
}

// How a material of a test gives its refraction.
@(private)
Look_Refraction :: enum u8 {None,Constant,Expression,Parameter}

// A material of a test: what it says of how it blends, is lit and refracts,
// and the parameters of the motion vectors of its flipbook.
@(private)
Look_Material :: struct {
    mode,shading,method:string, // BlendMode, ShadingModel and RefractionMethod; "" not saved
    refraction:Look_Refraction,
    value:f32,                  // of the refraction
    distorts:bool,              // bUsesDistortion
    motion:string,              // the package of the texture of its motion vectors; "" none
    strength:f32,               // of its motion vectors; 0: no parameter gives it
}

// The package of a material of a test, named path, its object name; its
// refraction parameter is "Refract".
@(private)
look_material :: proc(path,name:string,m:Look_Material) -> []u8 {
    p:=fx.package_make()
    master:=fx.export(&p,fx.class(&p,"/Script/Engine","Material"),0,name,nil)
    expression :: proc(p:^fx.Package,master:i32,class,name:string,w:^fx.Writer) -> i32 {
        return fx.export(p,fx.class(p,"/Script/Engine",strings.concatenate({"MaterialExpression",class},context.temp_allocator)),master,name,fx.finish(w))
    }
    w:=fx.writer(&p)
    if m.mode!="" {fx.enum_put(&w,"BlendMode","EBlendMode",m.mode)}
    if m.shading!="" {fx.enum_put(&w,"ShadingModel","EMaterialShadingModel",m.shading)}
    if m.method!="" {fx.enum_put(&w,"RefractionMethod","ERefractionMode",m.method)}
    if m.distorts {fx.bool_put(&w,"bUsesDistortion",true)}
    switch m.refraction {
    case .None:
    case .Constant:
        fx.input_put(&w,"Refraction","ScalarMaterialInput",{use_constant=true,constant={m.value,0,0,0}})
    case .Expression:
        e:=fx.writer(&p)
        fx.float_put(&e,"R",m.value)
        fx.input_put(&w,"Refraction","ScalarMaterialInput",{expression=expression(&p,master,"Constant","Refract",&e)})
    case .Parameter:
        e:=fx.writer(&p)
        fx.name_property_put(&e,"ParameterName","Refract")
        fx.float_put(&e,"DefaultValue",m.value)
        fx.input_put(&w,"Refraction","ScalarMaterialInput",{expression=expression(&p,master,"ScalarParameter","Refract",&e)})
    }
    if m.motion!="" {
        e:=fx.writer(&p)
        fx.name_property_put(&e,"ParameterName","Flipbook_MotionVectors")
        fx.object_put(&e,"Texture",fx.external(&p,m.motion,"/Script/Engine","Texture2D",m.motion[strings.last_index_byte(m.motion,'/')+1:]))
        expression(&p,master,"TextureSampleParameter2D","Flipbook_MotionVectors",&e)
    }
    if m.strength>0 {
        e:=fx.writer(&p)
        fx.name_property_put(&e,"ParameterName","Motion Vector Strength")
        fx.float_put(&e,"DefaultValue",m.strength)
        expression(&p,master,"ScalarParameter","Motion Vector Strength",&e)
    }
    p.exports[0].data=fx.finish(&w)
    return fx.package_bytes(&p,path)
}

// An instance of /Game/FX/M_Look that makes it translucent and gives its
// parameters Refract and Motion Vector Strength values.
@(private="file")
look_instance :: proc(refract,strength:f32) -> []u8 {
    p:=fx.package_make()
    w:=fx.writer(&p)
    fx.object_put(&w,"Parent",fx.external(&p,"/Game/FX/M_Look","/Script/Engine","Material","M_Look"))
    values:=make([dynamic][]u8,context.temp_allocator)
    for each in ([2]struct{name:string,value:f32}{{"Refract",refract},{"Motion Vector Strength",strength}}) {
        info:=fx.writer(&p)
        fx.name_property_put(&info,"Name",each.name)
        fx.enum_put(&info,"Association","EMaterialParameterAssociation","GlobalParameter")
        fx.int_put(&info,"Index",-1)
        value:=fx.writer(&p)
        fx.struct_put(&value,"ParameterInfo","MaterialParameterInfo",fx.end(&info))
        fx.float_put(&value,"ParameterValue",each.value)
        append(&values,fx.end(&value))
    }
    fx.structs_put(&w,"ScalarParameterValues","ScalarParameterValue",values[:])
    overrides:=fx.writer(&p)
    fx.bool_put(&overrides,"bOverride_BlendMode",true)
    fx.enum_put(&overrides,"BlendMode","EBlendMode","BLEND_Translucent")
    fx.struct_put(&w,"BasePropertyOverrides","MaterialInstanceBasePropertyOverrides",fx.end(&overrides))
    fx.export(&p,fx.class(&p,"/Script/Engine","MaterialInstanceConstant"),0,"MI_Look",fx.finish(&w))
    return fx.package_bytes(&p,"/Game/FX/MI_Look")
}

// A material blends as its BlendMode says (Additive, Modulate and Translucent
// as Additive, Multiply and Alpha) and is lit but Unlit, the closest instance
// that overrides them first. A translucent one whose Refraction is connected,
// or that says it distorts, distorts unless its method is None: by its
// refraction above one when a constant or a parameter gives it, else by
// Mirai's default; a refraction of one shifts nothing. The parameters of its
// chain give the motion vectors of its flipbook and their strength.
@(test)
material_look_reads_blend_light_refraction_and_motion :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        m:Look_Material,
        instance:bool, // looked at through look_instance(1.3, 0.05)
        blend:effect.Particle_Blend,
        lit:bool,
        distortion:f32,
        motion:bool,
        scale:f32,
        scaled:bool,
    }
    DEFAULT :: effect.PARTICLE_DEFAULTS.distortion
    MOTION :: "/Game/FX/T_MV"
    cases:=[?]Case{
        {name="additive",m={mode="BLEND_Additive",shading="MSM_Unlit"},blend=.Additive,distortion=DEFAULT,scale=1},
        {name="modulate",m={mode="BLEND_Modulate"},blend=.Multiply,lit=true,distortion=DEFAULT,scale=1},
        {name="translucent",m={mode="BLEND_Translucent",shading="MSM_DefaultLit"},blend=.Alpha,lit=true,distortion=DEFAULT,scale=1},
        {name="constant",m={mode="BLEND_Translucent",refraction=.Constant,value=1.2},blend=.Distort,lit=true,distortion=0.88*0.2,scale=1},
        {name="expression",m={mode="BLEND_Additive",refraction=.Expression,value=1.5},blend=.Distort,lit=true,distortion=0.88*0.5,scale=1},
        {name="distorts",m={mode="BLEND_Translucent",distorts=true},blend=.Distort,lit=true,distortion=DEFAULT,scale=1},
        {name="method none",m={mode="BLEND_Translucent",method="RM_None",refraction=.Constant,value=1.2},blend=.Alpha,lit=true,distortion=DEFAULT,scale=1},
        {name="2d offset",m={mode="BLEND_Translucent",method="RM_2DOffset",refraction=.Constant,value=1.2},blend=.Distort,lit=true,distortion=DEFAULT,scale=1},
        {name="opaque",m={refraction=.Constant,value=1.2},blend=.Alpha,lit=true,distortion=DEFAULT,scale=1},
        {name="air",m={mode="BLEND_Translucent",refraction=.Expression,value=1},blend=.Alpha,lit=true,distortion=DEFAULT,scale=1},
        {name="motion",m={mode="BLEND_Translucent",motion=MOTION,strength=0.02},blend=.Alpha,lit=true,distortion=DEFAULT,motion=true,scale=0.02,scaled=true},
        {name="motion unscaled",m={mode="BLEND_Translucent",motion=MOTION},blend=.Alpha,lit=true,distortion=DEFAULT,motion=true,scale=1},
        {name="instance",m={shading="MSM_Unlit",refraction=.Parameter,value=1.1,motion=MOTION,strength=0.02},instance=true,
            blend=.Distort,distortion=0.88*0.3,motion=true,scale=0.05,scaled=true},
    }
    for c in cases {
        lib:level.Library
        level.library_init(&lib,nil,context.temp_allocator)
        packages:=[3][2]string{
            {"/Game/FX/M_Look",string(look_material("/Game/FX/M_Look","M_Look",c.m))},
            {MOTION,string(fx.texture_package(MOTION,"T_MV",{128,128,128,255},1,1,"TC_Vectordisplacementmap",false))},
            {"/Game/FX/MI_Look",string(look_instance(1.3,0.05))},
        }
        indices:[3]int
        opened:=true
        for pkg,i in packages {
            p,err:=unreal.package_open(transmute([]u8)pkg[1],context.temp_allocator)
            opened&&=testing.expectf(t,err.code==.None,"%s: %s: %v",c.name,pkg[0],err)
            indices[i],_=level.library_add(&lib,pkg[0],&p)
        }
        if !opened {continue}
        d:=level.Document{library=&lib,allocator=context.temp_allocator}
        d.properties.allocator,d.templates.allocator,d.by_ref.allocator=context.temp_allocator,context.temp_allocator,context.temp_allocator
        look:=material_look(&d,{i32(indices[2] if c.instance else indices[0]),1})
        testing.expectf(t,look.blend==c.blend && look.lit==c.lit,"%s: %v lit=%v",c.name,look.blend,look.lit)
        testing.expectf(t,abs(look.distortion-c.distortion)<1e-5,"%s: distortion %v, not %v",c.name,look.distortion,c.distortion)
        testing.expectf(t,(look.motion.object!=0)==c.motion && (!c.motion || look.motion.pkg==i32(indices[1])),"%s: motion %v",c.name,look.motion)
        testing.expectf(t,abs(look.motion_scale-c.scale)<1e-6 && look.motion_scaled==c.scaled,"%s: motion scale %v %v",c.name,look.motion_scale,look.motion_scaled)
    }
}

// Non-uniform Niagara sprite and mesh sizes preserve per-axis ratios in Particle_Info.scale.
@(test)
niagara_non_uniform_size_sets_particle_scale :: proc(t:^testing.T) {
    v:Niagara_Values
    v.values=make([dynamic]Niagara_Value,context.temp_allocator)
    v.switches=make([dynamic]Niagara_Switch,context.temp_allocator)
    append(&v.switches,Niagara_Switch{"InitializeParticle.Sprite Size Mode","Non-Uniform"})
    append(&v.values,Niagara_Value{key="InitializeParticle.Sprite Size",values={0=20,1=10},count=2})
    info:=UNREAL_PARTICLE_DEFAULTS
    switched:=make([dynamic]string,context.temp_allocator)
    niagara_size(&v,&info,"Sprite Size","Uniform Sprite Size","Sprite Size",1,&switched)
    testing.expectf(t,abs(info.size[0]-0.2)<1e-5 && abs(info.scale.x-1)<1e-5 && abs(info.scale.y-0.5)<1e-5,"%v %v",info.size,info.scale)

    clear(&v.switches);clear(&v.values)
    append(&v.switches,Niagara_Switch{"InitializeParticle.Mesh Scale Mode","Non-Uniform"})
    // Unreal (X=1, Y=2, Z=4) -> Mirai (X=2, Y=4, Z=1), peak 4 -> scale (0.5, 1, 0.25).
    append(&v.values,Niagara_Value{key="InitializeParticle.Mesh Scale",values={0=1,1=2,2=4},count=3})
    info=UNREAL_PARTICLE_DEFAULTS
    niagara_size(&v,&info,"Mesh Scale","Mesh Uniform Scale","Mesh Scale",100,&switched)
    testing.expectf(t,abs(info.size[0]-4)<1e-5 && abs(info.scale.x-0.5)<1e-5 && abs(info.scale.y-1)<1e-5 && abs(info.scale.z-0.25)<1e-5,"%v %v",info.size,info.scale)
}
