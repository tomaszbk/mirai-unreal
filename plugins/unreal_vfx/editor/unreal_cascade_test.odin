package unreal_vfx_editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import importer "mirai:cook/import"
import fixture "project:plugins/unreal/editor/fixture/files"
import fx "project:plugins/unreal/editor/material/fixture"
import unreal_scene "project:plugins/unreal/editor/scene"
import "mirai:project"
import "mirai:store"
import vfx "plugins:vfx/runtime"
import "plugins:vfx/runtime/effect"

// A Cascade system of a level, its distributions as the tables the package
// bakes, placed by an Emitter: the modules give what Unreal evaluates (bursts
// at their seconds, a color over life that replaces the start color times the
// scales, sizes that multiply, the speed a sphere gives by distance, the cone
// of its integer angles) and a module Mirai has no field for, or the lights of
// its particles, is a warning that names it.
@(test)
a_cascade_system_gives_its_effect_what_unreal_evaluates :: proc(t:^testing.T) {
    top:=cascade_top("evaluates")
    defer os.remove_all(top)
    report,written,info,ok:=cascade_import(t,top,{1,3})
    if !ok {return}
    defer unreal_scene.level_report_destroy(&report)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    near :: proc(a,b:f32) -> bool {return abs(a-b)<=1e-4*max(abs(b),1)}
    testing.expectf(t,near(info.rate,20) && info.duration==2,"rate times its scale, the cycle: %v %v",info.rate,info.duration)
    testing.expectf(t,info.bursts[0]=={time=0.5,count=5,cycles=1},"a burst at its seconds, the middle of its counts times its scale, up: %v",info.bursts[0])
    testing.expectf(t,info.lifetime=={1,3},"a random lifetime between both of its table: %v",info.lifetime)
    testing.expectf(t,near(info.size[0],0.2) && near(info.size[1],0.2),"%v",info.size)
    // ColorOverLife (2,1,0.5) to (4,2,1) with alpha 1 to 0, times ColorScaleOverLife 0.5: its peak, 2, is the intensity.
    testing.expectf(t,near(info.intensity,2) && info.colors[0]=={1,1,1,1},"%v %v",info.intensity,info.colors)
    g:=info.color_over_life
    testing.expectf(t,g.times[0]==0 && g.times[1]==1 && g.colors[0]=={0.5,0.25,0.125,1} && g.colors[1]=={1,0.5,0.25,0},"%v",g)
    // SizeMultiplyLife from 1 to 3 times SizeScale 2.
    s:=info.size_over_life
    testing.expectf(t,s.times[0]==0 && s.times[1]==1 && near(s.values[0],2) && near(s.values[1],6),"%v",s)
    // A surface of 50 cm that sends its particles off at twice their distance from the center.
    testing.expectf(t,info.shape==.Sphere && near(info.shape_size.x,0.5) && info.shell==1 && near(info.speed[0],1) && near(info.speed[1],1),"%v %v %v %v",info.shape,info.shape_size,info.shell,info.speed)
    // Four sub-images from the first to the last over the life.
    testing.expectf(t,info.flipbook=={2,2} && info.flipbook_speed==0,"%v %v",info.flipbook,info.flipbook_speed)
    warned :: proc(report:^unreal_scene.Level_Report,parts:..string) -> bool {
        next: for w in report.imports.warnings {
            for part in parts {if !strings.contains(w,part) {continue next}}
            return true
        }
        return false
    }
    testing.expectf(t,warned(&report,"Torch, Flame","nothing for ParticleModuleKillBox"),"a module without a field is named: %v",report.imports.warnings)
    testing.expectf(t,warned(&report,"Torch, Flame","ParticleModuleLight","is not a light"),"the lights of its particles are named: %v",report.imports.warnings)
    testing.expectf(t,!warned(&report,"ParticleModuleSubUV"),"%v",report.imports.warnings)
    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_load(&scene,&types,report.scene_path),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    placed:=false
    for row in 0..<asset.scene_entity_count(&scene) {
        e:=asset.scene_entity(&scene,row)
        if shown,found:=asset.scene_get(&scene,e.id,"Particle_Emitter",vfx.Particle_Emitter);found && e.name=="Torch" {placed=shown.particle==written.id && shown.active}
    }
    testing.expect(t,placed,"the Emitter is an entity that shows the effect")
    // A cone of Angle 0.25 is a quarter turn of integer units read as degrees.
    testing.expect(t,abs(math.trunc(0.25*math.RAD_PER_DEG*CASCADE_ROTATOR_UNITS)-45)<1e-6)
}

// A Cascade particle whose lifetime is 0, or that no lifetime module gives
// one, never dies in Unreal: its effect gives it a life that does not end.
@(test)
a_cascade_particle_without_an_end_lives_on :: proc(t:^testing.T) {
    cases:=[?]struct{name:string,lifetime:[]f32}{{"zero",{0}},{"none",nil}}
    for c in cases {
        top:=cascade_top(c.name)
        defer os.remove_all(top)
        report,_,info,ok:=cascade_import(t,top,c.lifetime)
        if !ok {continue}
        defer unreal_scene.level_report_destroy(&report)
        testing.expectf(t,info.lifetime=={UNENDING_SECONDS,UNENDING_SECONDS},"%s: %v",c.name,info.lifetime)
        testing.expectf(t,info.max_particles>0,"%s: room for the births that stay",c.name)
        testing.expectf(t,effect.particle_validate({info=info}).message=="","%s: the engine takes it",c.name)
    }
}

// Unreal draws the sprites of a square ScreenAlignment as tall as they are
// wide, whatever the height of their StartSize: their effect keeps a square
// scale. A rectangle or one along the velocity takes the height it is given.
@(test)
a_cascade_sprite_is_square_unless_its_alignment_gives_it_a_height :: proc(t:^testing.T) {
    cases:=[?]struct{alignment:string,render:effect.Particle_Render,scale:[3]f32}{
        {"",.Billboard,{}},
        {"PSA_Square",.Billboard,{}},
        {"PSA_FacingCameraPosition",.Billboard,{}},
        {"PSA_FacingCameraDistanceBlend",.Billboard,{}},
        {"PSA_Rectangle",.Billboard,{1,0.1,1}},
        {"PSA_Velocity",.Velocity,{1,0.1,1}},
    }
    for c in cases {
        top:=cascade_top(fmt.tprintf("align%s",c.alignment))
        defer os.remove_all(top)
        report,_,info,ok:=cascade_import(t,top,{1},{alignment=c.alignment,size={20,2,20}})
        if !ok {continue}
        defer unreal_scene.level_report_destroy(&report)
        near:=abs(info.size[0]-0.2)<1e-5 && abs(info.size[1]-0.2)<1e-5
        for i in 0..<3 {near&&=abs(info.scale[i]-c.scale[i])<1e-5}
        testing.expectf(t,info.render==c.render && near,"%s: %v %v %v",c.alignment,info.render,info.size,info.scale)
    }
}

// A Cascade material that refracts distorts by how far its refraction is
// above one, and the motion vectors its parameters give move the frames of a
// flipbook whose sub-images blend, written as a .tex of two linear channels
// (BC5) with the strength of their parameter. A flipbook shown one sub-image
// at a time keeps them out and says so.
@(test)
a_cascade_material_distorts_and_moves_its_frames :: proc(t:^testing.T) {
    cases:=[?]struct{interpolation:string,moves:bool}{{"PSUVIM_Linear_Blend",true},{"PSUVIM_Linear",false}}
    for c in cases {
        top:=cascade_top(c.interpolation)
        defer os.remove_all(top)
        report,_,info,ok:=cascade_import(t,top,{1},{material=true,interpolation=c.interpolation})
        if !ok {continue}
        defer unreal_scene.level_report_destroy(&report)
        testing.expectf(t,info.blend==.Distort && abs(info.distortion-0.88*0.25)<1e-5,"%s: %v %v",c.interpolation,info.blend,info.distortion)
        testing.expectf(t,effect.particle_validate({info=info}).message=="","%s: the engine takes it",c.interpolation)
        if !c.moves {
            warned:=false
            for w in report.imports.warnings {warned||=strings.contains(w,"Flipbook_MotionVectors") && strings.contains(w,"one at a time")}
            testing.expectf(t,info.flipbook_motion=={} && warned,"%s: %v %v",c.interpolation,info.flipbook_motion,report.imports.warnings)
            continue
        }
        testing.expectf(t,info.flipbook_motion!={} && abs(info.flipbook_motion_scale-0.03)<1e-6,"%v %v",info.flipbook_motion,info.flipbook_motion_scale)
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        found:=false
        for a in report.imports.assets {
            if a.id!=info.flipbook_motion {continue}
            found=true
            s,opened:=store.open(fmt.tprintf("%s/project/.mirai/store",top),context.temp_allocator)
            if !testing.expect_value(t,opened,store.Error.None) {break}
            defer store.close(&s)
            tex:asset.Asset
            if !testing.expect_value(t,asset.asset_open_object(&tex,&s,a.object),asset.Error.None) {break}
            defer asset.asset_close(&tex)
            view,view_error:=asset.texture_open(&tex,&types)
            if !testing.expect_value(t,view_error,asset.Error.None) {break}
            testing.expectf(t,view.info.format==.BC5 && .Vectors in view.info.flags,"%v %v",view.info.format,view.info.flags)
        }
        testing.expectf(t,found,"the motion vectors are a .tex of the import: %v",report.imports.assets)
    }
}

// What a Cascade system of a test draws with: its material (look_material,
// refracting and with motion vectors), how its sub-images follow each other,
// its ScreenAlignment (none: Unreal's default) and its StartSize in
// centimetres (none: 20 on every axis).
@(private="file")
Cascade_Look :: struct {material:bool,interpolation:string,alignment:string,size:[3]f32}

// A folder of its own for the project of a test.
@(private="file")
cascade_top :: proc(name:string) -> string {
    directory,_:=os.temp_directory(context.temp_allocator)
    top:=fmt.tprintf("%s/mirai-cascade-%s-%d",directory,name,os.get_pid())
    os.remove_all(top)
    return top
}

// A level whose Emitter places the system of cascade_fixture, imported in a
// project under top, and the effect it wrote.
@(private="file")
cascade_import :: proc(t:^testing.T,top:string,lifetime:[]f32,look:=Cascade_Look{}) -> (report:unreal_scene.Level_Report,written:importer.Written,info:effect.Particle_Info,ok:bool) {
    root:=fmt.tprintf("%s/project",top)
    os.make_directory_all(fmt.tprintf("%s/assets/Unreal/Content/Maps",root))
    os.make_directory_all(fmt.tprintf("%s/assets/Unreal/Content/FX",root))
    m:=project.manifest_default("Levels")
    project.manifest_write(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),&m)
    _=os.write_entire_file(fmt.tprintf("%s/assets/Unreal/Levels.uproject",root),"{}")
    _=os.write_entire_file(fmt.tprintf("%s/assets/Unreal/Content/FX/P_Torch.uasset",root),cascade_fixture(lifetime,look))
    if look.material {
        smoke:=Look_Material{mode="BLEND_Translucent",shading="MSM_Unlit",refraction=.Expression,value=1.25,motion="/Game/FX/T_Smoke_MV",strength=0.03}
        _=os.write_entire_file(fmt.tprintf("%s/assets/Unreal/Content/FX/M_Smoke.uasset",root),look_material("/Game/FX/M_Smoke","M_Smoke",smoke))
        pixels:=make([]u8,4*4*4,context.temp_allocator)
        for i in 0..<16 {pixels[i*4],pixels[i*4+1],pixels[i*4+2],pixels[i*4+3]=128,u8(100+i),u8(140-i),255}
        _=os.write_entire_file(fmt.tprintf("%s/assets/Unreal/Content/FX/T_Smoke_MV.uasset",root),fx.texture_package("/Game/FX/T_Smoke_MV","T_Smoke_MV",pixels,4,4,"TC_Vectordisplacementmap",false))
    }
    l:=fixture.level_begin("/Game/Maps/Cave")
    system:=fixture.package_object(&l.w,"/Game/FX/P_Torch","/Script/Engine","ParticleSystem","P_Torch")
    actor:=fixture.actor_add(&l,fixture.engine_class(&l.w,"Emitter"),"Emitter_0","Torch")
    props:=fixture.bytes_make()
    fixture.object_property(&props,&l.w,"Template",system)
    fixture.actor_set(&l,actor,fixture.component_add(&l,actor,fixture.engine_class(&l.w,"ParticleSystemComponent"),"ParticleSystemComponent0",props))
    map_path:=fmt.tprintf("%s/assets/Unreal/Content/Maps/Cave.umap",root)
    _=os.write_entire_file(map_path,fixture.level_bytes(&l))
    provider:=vfx_unreal_default().provider
    imports:=fixture.store_open(root)
    defer fixture.store_close(imports)
    imported,error:=unreal_scene.level_import(map_path,fixture.into(root,imports),provider.translators[:provider.count],"-")
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    for a in imported.imports.assets {if a.kind==effect.PARTICLE_KIND {written=a}}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    a:asset.Asset
    loaded:=testing.expectf(t,written.id!={},"the system is an effect: %v",imported.imports.warnings) && testing.expect_value(t,asset.asset_load(&a,written.path),asset.Error.None)
    defer if loaded {asset.asset_close(&a)}
    desc:effect.Particle_Desc
    view_error:=asset.Error.Corrupt
    if loaded {desc,view_error=effect.particle_view(&a,&types)}
    if !loaded || !testing.expect_value(t,view_error,asset.Error.None) {
        unreal_scene.level_report_destroy(&imported)
        return
    }
    return imported,written,desc.info,true
}

// The package of a Cascade system: one emitter whose modules keep the
// tables their distributions bake. lifetime: of its lifetime module, the
// least and the most or one value; nil: it has none.
@(private="file")
cascade_fixture :: proc(lifetime:[]f32,look:Cascade_Look) -> []u8 {
    w:=fixture.writer_make({package_name="/Game/FX/P_Torch"})
    end :: proc(w:^fixture.Writer,class,outer:i32,name:string,props:^fixture.Bytes) -> i32 {
        fixture.none(props,w)
        fixture.put_u32(props,0)
        return fixture.export_add(w,{class=class,outer=outer,name=name,data=props.data[:]})
    }
    // A table: Op 1 keeps a value an entry, 2 the least and the most.
    table :: proc(w:^fixture.Writer,b:^fixture.Bytes,property,raw:string,op,count,stride:int,values:[]f32) {
        t:=fixture.bytes_make()
        fixture.float_property(&t,w,"TimeScale",f32(max(count-1,0)))
        fixture.tag(&t,w,"Values","ArrayProperty",4+4*len(values),{inner="FloatProperty"})
        fixture.put_u32(&t,u32(len(values)))
        for v in values {fixture.put_f32(&t,v)}
        for field in ([4]struct{name:string,value:int}{{"Op",op},{"EntryCount",count},{"EntryStride",stride},{"SubEntryStride",op==1?0:stride/2}}) {
            if field.value==0 {continue}
            fixture.tag(&t,w,field.name,"ByteProperty",1)
            fixture.put_u8(&t,u8(field.value))
        }
        distribution:=fixture.bytes_make()
        fixture.struct_property(&distribution,w,"Table","DistributionLookupTable",&t)
        fixture.struct_property(b,w,property,raw,&distribution)
    }
    float :: proc(w:^fixture.Writer,b:^fixture.Bytes,property:string,values:..f32) {
        table(w,b,property,"RawDistributionFloat",1,len(values),1,values)
    }
    vector :: proc(w:^fixture.Writer,b:^fixture.Bytes,property:string,values:..f32) {
        table(w,b,property,"RawDistributionVector",1,len(values)/3,3,values)
    }
    system_class:=fixture.engine_class(&w,"ParticleSystem")
    system:=fixture.export_add(&w,{class=system_class,name="P_Torch"})
    emitter:=fixture.export_add(&w,{class=fixture.engine_class(&w,"ParticleSpriteEmitter"),outer=system,name="ParticleSpriteEmitter_0"})
    lod:=fixture.export_add(&w,{class=fixture.engine_class(&w,"ParticleLODLevel"),outer=emitter,name="ParticleLODLevel_0"})
    required:=fixture.bytes_make()
    fixture.float_property(&required,&w,"EmitterDuration",2)
    fixture.int_property(&required,&w,"SubImages_Horizontal",2)
    fixture.int_property(&required,&w,"SubImages_Vertical",2)
    fixture.enum_property(&required,&w,"InterpolationMethod","EParticleSubUVInterpMethod",look.interpolation if look.interpolation!="" else "PSUVIM_Linear")
    if look.alignment!="" {fixture.enum_property(&required,&w,"ScreenAlignment","EParticleScreenAlignment",look.alignment)}
    if look.material {fixture.object_property(&required,&w,"Material",fixture.package_object(&w,"/Game/FX/M_Smoke","/Script/Engine","Material","M_Smoke"))}
    required_ref:=end(&w,fixture.engine_class(&w,"ParticleModuleRequired"),system,"ParticleModuleRequired_0",&required)
    spawn:=fixture.bytes_make()
    float(&w,&spawn,"Rate",10)
    float(&w,&spawn,"RateScale",2)
    float(&w,&spawn,"BurstScale",1.5)
    burst:=fixture.bytes_make()
    fixture.int_property(&burst,&w,"Count",4)
    fixture.int_property(&burst,&w,"CountLow",2)
    fixture.float_property(&burst,&w,"Time",0.5)
    fixture.struct_array_property(&spawn,&w,"BurstList","ParticleBurst",{burst})
    spawn_ref:=end(&w,fixture.engine_class(&w,"ParticleModuleSpawn"),system,"ParticleModuleSpawn_0",&spawn)
    modules:=make([dynamic]i32,context.temp_allocator)
    module :: proc(w:^fixture.Writer,modules:^[dynamic]i32,system:i32,class:string,props:^fixture.Bytes) {
        append(modules,end(w,fixture.engine_class(w,class),system,fmt.tprintf("%s_0",class),props))
    }
    if len(lifetime)>0 {
        lives:=fixture.bytes_make()
        table(&w,&lives,"Lifetime","RawDistributionFloat",len(lifetime)==2?2:1,1,len(lifetime),lifetime)
        module(&w,&modules,system,"ParticleModuleLifetime",&lives)
    }
    size:=fixture.bytes_make()
    start:=look.size if look.size!={} else {20,20,20}
    vector(&w,&size,"StartSize",start.x,start.y,start.z)
    module(&w,&modules,system,"ParticleModuleSize",&size)
    scale:=fixture.bytes_make()
    vector(&w,&scale,"ColorScaleOverLife",0.5,0.5,0.5)
    float(&w,&scale,"AlphaScaleOverLife",1)
    module(&w,&modules,system,"ParticleModuleColorScaleOverLife",&scale)
    over:=fixture.bytes_make()
    vector(&w,&over,"ColorOverLife",2,1,0.5,4,2,1)
    float(&w,&over,"AlphaOverLife",1,0)
    module(&w,&modules,system,"ParticleModuleColorOverLife",&over)
    module(&w,&modules,system,"ParticleModuleColorScaleOverLife",&scale)
    multiply:=fixture.bytes_make()
    vector(&w,&multiply,"LifeMultiplier",1,1,1,3,3,3)
    module(&w,&modules,system,"ParticleModuleSizeMultiplyLife",&multiply)
    size_scale:=fixture.bytes_make()
    vector(&w,&size_scale,"SizeScale",2,2,2)
    module(&w,&modules,system,"ParticleModuleSizeScale",&size_scale)
    sphere:=fixture.bytes_make()
    float(&w,&sphere,"StartRadius",50)
    fixture.bool_property(&sphere,&w,"SurfaceOnly",true)
    fixture.bool_property(&sphere,&w,"Velocity",true)
    float(&w,&sphere,"VelocityScale",2)
    module(&w,&modules,system,"ParticleModuleLocationPrimitiveSphere",&sphere)
    light:=fixture.bytes_make()
    float(&w,&light,"BrightnessOverLife",2000)
    vector(&w,&light,"ColorScaleOverLife",1,1,1)
    float(&w,&light,"RadiusScale",3)
    fixture.float_property(&light,&w,"SpawnFraction",0.5)
    module(&w,&modules,system,"ParticleModuleLight",&light)
    sub_uv:=fixture.bytes_make()
    float(&w,&sub_uv,"SubImageIndex",0,3)
    module(&w,&modules,system,"ParticleModuleSubUV",&sub_uv)
    kill:=fixture.bytes_make()
    module(&w,&modules,system,"ParticleModuleKillBox",&kill)
    level_props:=fixture.bytes_make()
    fixture.object_property(&level_props,&w,"RequiredModule",required_ref)
    fixture.object_property(&level_props,&w,"SpawnModule",spawn_ref)
    fixture.objects_property(&level_props,&w,"Modules",modules[:])
    fixture.none(&level_props,&w);fixture.put_u32(&level_props,0)
    w.exports[lod-1].data=level_props.data[:]
    emitter_props:=fixture.bytes_make()
    fixture.name_property(&emitter_props,&w,"EmitterName","Flame")
    fixture.objects_property(&emitter_props,&w,"LODLevels",{lod})
    fixture.none(&emitter_props,&w);fixture.put_u32(&emitter_props,0)
    w.exports[emitter-1].data=emitter_props.data[:]
    system_props:=fixture.bytes_make()
    fixture.objects_property(&system_props,&w,"Emitters",{emitter})
    fixture.none(&system_props,&w);fixture.put_u32(&system_props,0)
    w.exports[system-1].data=system_props.data[:]
    return fixture.package_bytes(&w)
}
