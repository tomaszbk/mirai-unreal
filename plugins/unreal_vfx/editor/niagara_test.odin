package unreal_vfx_editor

import "core:strings"
import "core:testing"
import fixture "project:plugins/unreal/editor/fixture/files"
import "project:plugins/unreal/editor/level"
import unreal "project:plugins/unreal/editor/package"

@(test)
niagara_names_are_the_symbols_its_translator_writes :: proc(t:^testing.T) {
    cases:=[?][2]string{
        {"Constants.Emitter.ShapeLocation.Box Size","Constants_Emitter_ShapeLocation_BoxSize"},
        {"Constants.Emitter.ShapeLocation.Yaw/Pitch/Roll","Constants_Emitter_ShapeLocation_YawASC47PitchASC47Roll"},
        {"Emitter.Attribute Reader","Emitter_AttributeReader"},
        {"User.2D Grid","User_INTEGER_2DGrid"},
        {"Emitter.My__Value","Emitter_MyASC95ASC95Value"},
    }
    for each in cases {testing.expect_value(t,niagara_symbol(each[0]),each[1])}
    testing.expect_value(t,niagara_emitter_alias("Constants.Grid_Read.ShapeLocation.Box Size"),"Constants.Emitter.ShapeLocation.Box Size")
    testing.expect_value(t,niagara_emitter_alias("User.Mesh"),"User.Mesh")
}

// A 2D render target is flat along y, as a texture of the world: its cell
// (x, y) is (x, 0, y) of the grid, and what the scripts read keeps the order
// of Niagara. A 3D one keeps its axes.
@(test)
a_2d_grid_is_flat_along_y :: proc(t:^testing.T) {
    w:Niagara_Writer
    flat:=Niagara_Di{kind=.Render_Target,resource="di_rt"}
    body,ok:=niagara_grid_body(&w,&flat,"SetRenderTargetValue","",{{"bool","Enabled"},{"int","X"},{"int","Y"},{"float4","Value"}})
    testing.expect(t,ok && strings.contains(body,"niagara_grid_write4(di_rt, int3(X, 0, Y), Value)"),body)
    body,ok=niagara_grid_body(&w,&flat,"GetRenderTargetSize","",{{"out int","Width"},{"out int","Height"}})
    testing.expect(t,ok && strings.contains(body,"Width = niagara_grid_cells(di_rt).xzy.x;") && strings.contains(body,"Height = niagara_grid_cells(di_rt).xzy.y;"),body)
    body,ok=niagara_grid_body(&w,&flat,"SampleRenderTarget","",{{"float2","UV"},{"out float4","Value"}})
    testing.expect(t,ok && strings.contains(body,"niagara_grid_sample(di_rt, float3((UV).x, 0.5, (UV).y), 0)"),body)
    volume:=Niagara_Di{kind=.Render_Target,resource="di_rt",three=true}
    body,ok=niagara_grid_body(&w,&volume,"SetRenderTargetValue","",{{"bool","Enabled"},{"int","X"},{"int","Y"},{"int","Z"},{"float4","Value"}})
    testing.expect(t,ok && strings.contains(body,"int3(X, Y, Z)"),body)
    // The scripts of an emitter name its grid Emitter. and those of the system by the emitter: one grid.
    e:=Unreal_Emitter{name="Sprites"}
    own:=Niagara_Di{name="Emitter.Render Target 2D",class="RenderTarget2D"}
    named:=Niagara_Di{name="Sprites.Render Target 2D",class="RenderTarget2D"}
    testing.expect_value(t,niagara_grid_key(&w,&e,&named),niagara_grid_key(&w,&e,&own))
}

// A texture or vector field is bound as a texture parameter of the Vfx program
// and sampled through mirai_vfx_texture.
@(test)
a_texture_and_vector_field_sample_through_texture_parameters :: proc(t:^testing.T) {
    w:Niagara_Writer
    di:=Niagara_Di{kind=.Texture,param="niagara_param_tex_0",texture={cells={64,32},mips=4}}
    body,sampled:=niagara_texture_body(&w,&di,"SampleTexture2D",{{"float2","UV"},{"out float4","Value"}})
    testing.expect(t,sampled && strings.contains(body,"Value = niagara_texture_sample(niagara_param_tex_0, UV);"),body)
    body,sampled=niagara_texture_body(&w,&di,"GetTextureDimensions",{{"int","Mip"},{"out float2","Size"}})
    testing.expect(t,sampled && strings.contains(body,"Size = float2(64, 32);"),body)
    body,sampled=niagara_texture_body(&w,&di,"GetNumMipLevels",{{"out int","Mips"}})
    testing.expect(t,sampled && strings.contains(body,"Mips = 4;"),body)
    vf:=Niagara_Di{kind=.Vector_Field,param="niagara_param_vf_0",field={cells={8,4,2},low={-10,-10,-10},high={10,10,10}},tile={true,false,true}}
    body,sampled=niagara_vector_field_body(&w,&vf,"SampleField",{{"float3","Pos"},{"out float3","Vel"}})
    testing.expect(t,sampled && strings.contains(body,"niagara_field_sample(niagara_param_vf_0, int3(8, 4, 2), Pos,"),body)
}

@(test)
niagara_attributes_a_specifier_names_are_the_last_of_it :: proc(t:^testing.T) {
    testing.expect_value(t,niagara_attribute_named("_AttributePrevious_Position"),"Previous_Position")
    testing.expect_value(t,niagara_attribute_named("_AttributeRGBA"),"RGBA")
    testing.expect_value(t,niagara_attribute_named("_NoAttribute"),"")
}

// An event handler of an emitter is not translated: its problem names its
// script and its event, and what to use instead.
@(test)
niagara_event_handlers_say_what_to_use_instead :: proc(t:^testing.T) {
    w:=fixture.writer_make({package_name="/Game/FX/NS_Events"})
    empty:=fixture.bytes_make()
    fixture.none(&empty,&w)
    fixture.put_u32(&empty,0)
    script:=fixture.export_add(&w,{class=fixture.script_class(&w,"/Script/Niagara","NiagaraScript"),name="EventHandler_Location",data=empty.data[:]})
    handler:=fixture.bytes_make()
    fixture.object_property(&handler,&w,"Script",script)
    fixture.name_property(&handler,&w,"SourceEventName","LocationEvent")
    props:=fixture.bytes_make()
    fixture.struct_array_property(&props,&w,"EventHandlerScriptProps","NiagaraEventScriptProperties",{handler})
    fixture.none(&props,&w)
    fixture.put_u32(&props,0)
    emitter:=fixture.export_add(&w,{class=fixture.script_class(&w,"/Script/Niagara","NiagaraEmitter"),name="Sparks",data=props.data[:]})
    p,error:=unreal.package_open(fixture.package_bytes(&w),context.temp_allocator)
    if !testing.expect_value(t,error.code,unreal.Error_Code.None) {return}
    lib:level.Library
    level.library_init(&lib,nil,context.temp_allocator)
    index,_:=level.library_add(&lib,"/Game/FX/NS_Events",&p)
    d:=level.Document{library=&lib,allocator=context.temp_allocator}
    d.properties.allocator,d.templates.allocator,d.by_ref.allocator=context.temp_allocator,context.temp_allocator,context.temp_allocator
    ref:=level.Ref{i32(index),unreal.Object_Ref(emitter)}
    held,held_error:=level.object_properties(&d,ref)
    if !testing.expect(t,held_error.code==.None && held!=nil) {return}
    f:=level.Found{pkg=level.library_package(&lib,index),origin=.Authored}
    problems:=niagara_event_handlers(&d,ref,f,&held.list)
    if !testing.expect_value(t,len(problems),1) {return}
    for part in ([]string{"EventHandler_Location","LocationEvent","sub_particle","Particle_Channel"}) {
        testing.expectf(t,strings.contains(problems[0],part),"the problem names %s: %s",part,problems[0])
    }
}

// A trace of the CPU of CollisionQuery is a ray through the traced scene from
// its start to its end, which a skipped trace does not cast; what the scene
// does not keep (the query of the next frame, the material) is zero.
@(test)
niagara_traces_of_the_cpu_are_rays_through_the_scene :: proc(t:^testing.T) {
    params:=[]Hlsl_Field{
        {"int","In_InstanceData"},{"int","In_PreviousFrameQueryID"},{"float3","In_TraceStartWorld"},{"float3","In_TraceEndWorld"},
        {"int","In_TraceChannel"},{"bool","In_SkipTrace"},{"out int","Out_NextFrameQueryID"},{"out int","Out_CollisionValid"},
        {"out bool","Out_IsTraceInsideMesh"},{"out float3","Out_CollisionPosWorld"},{"out float3","Out_CollisionNormal"},
        {"out float","Out_CollisionMaterialFriction"},{"out float","Out_CollisionMaterialRestitution"},{"out int","Out_CollisionMaterialIndex"},
    }
    body,ok:=niagara_collision_body("PerformCollisionQueryAsyncCPU",params)
    if !testing.expect(t,ok) {return}
    for line in ([]string{
        "float3 along = mirai_point(In_TraceEndWorld) - from;",
        "if (!bool(In_SkipTrace)) h = mirai_vfx_trace(niagara_ctx, from, along, length(along));",
        "Out_CollisionValid = (int)(h.hit);",
        "Out_CollisionPosWorld = (float3)(niagara_point(from + normalize(along) * h.distance));",
        "Out_NextFrameQueryID = (int)0;",
        "Out_CollisionMaterialIndex = (int)0;",
    }) {
        testing.expectf(t,strings.contains(body,line),"the trace has %q:\n%s",line,body)
    }
}

// A data interface is the symbol the HLSL of its script calls it by: dotted
// as Niagara writes it now, or without the dots in a save before UE5. One the
// scripts never call (a copy the compilation replaced) reads nothing and is
// no warning; one they call and that reads nothing is.
@(test)
niagara_data_interfaces_are_named_as_their_hlsl_calls_them :: proc(t:^testing.T) {
    old:="SampleCurve_EmitterScaleAlphaFloatCurve(Age, Alpha);\nSampleField_EmitterVectorField32(P, V);"
    testing.expect_value(t,niagara_interface_symbol(old,"Emitter.Scale Alpha.FloatCurve"),"EmitterScaleAlphaFloatCurve")
    testing.expect_value(t,niagara_interface_symbol("SampleCurve_Emitter_ScaleAlpha_FloatCurve(Age, Alpha);","Emitter.Scale Alpha.FloatCurve"),"Emitter_ScaleAlpha_FloatCurve")
    e:Unreal_Emitter
    w:Niagara_Writer
    w.emitter=&e
    w.interfaces.allocator,w.problems.allocator,w.resources.allocator=context.temp_allocator,context.temp_allocator,context.temp_allocator
    names:=[2]string{"Local.CurlNoiseForce.VectorField","Emitter.VectorField32"}
    interfaces:[2]Niagara_Interface
    for name,i in names {interfaces[i]={name=name,class="NiagaraDataInterfaceVectorField",symbol=niagara_interface_symbol(old,name)}}
    niagara_interfaces_add(&w,interfaces[:])
    src:Niagara_Source
    src.update=Niagara_Compiled{hlsl=old}
    e.source=&src
    niagara_interfaces_resolve(&w)
    if !testing.expectf(t,len(w.problems)==1,"%v",w.problems) {return}
    testing.expectf(t,strings.has_prefix(w.problems[0],"Emitter.VectorField32 "),"%s",w.problems[0])
}

// A sprite renderer cuts its sprites by the polygon of its Custom CutoutMode,
// as the cutouts of a cooked one are; one made from a texture is derived data
// an editor package does not keep, and draws whole. It blends its sub-images
// unless it says not to, or was saved before Niagara blended them unless told.
@(test)
niagara_sprite_renderers_give_their_cutout_and_sub_image_blend :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        version:i32,       // of Niagara
        mode:string,       // CutoutMode; "" not saved
        vertices:[][2]f32, // CutoutCustomVertices
        blend:Maybe(bool), // bSubImageBlend; nil not saved
        count:u32,
        blends:bool,
    }
    DIAMOND :: [][2]f32{{0.5,0},{1,0.5},{0.5,1},{0,0.5}}
    cases:=[?]Case{
        {name="custom",version=NIAGARA_SUB_IMAGE_BLEND_BY_DEFAULT,mode="ENiagaraSpriteCutoutMode::Custom",vertices=DIAMOND,count=4,blends=true},
        {name="texture",version=NIAGARA_SUB_IMAGE_BLEND_BY_DEFAULT,mode="ENiagaraSpriteCutoutMode::Texture",vertices=DIAMOND,blends=true},
        {name="none",version=NIAGARA_SUB_IMAGE_BLEND_BY_DEFAULT,vertices=DIAMOND,blend=false},
        {name="whole quad",version=NIAGARA_SUB_IMAGE_BLEND_BY_DEFAULT,mode="ENiagaraSpriteCutoutMode::Custom",vertices={{0,0},{1,0},{1,1},{0,1}},blends=true},
        {name="old",version=NIAGARA_SUB_IMAGE_BLEND_BY_DEFAULT-1},
        {name="old blends",version=NIAGARA_SUB_IMAGE_BLEND_BY_DEFAULT-1,blend=true,blends=true},
    }
    for c in cases {
        w:=fixture.writer_make({package_name="/Game/FX/NS_Cutout",versions={{NIAGARA_VERSION,c.version}}})
        props:=fixture.bytes_make()
        if c.mode!="" {fixture.enum_property(&props,&w,"CutoutMode","ENiagaraSpriteCutoutMode",c.mode)}
        if len(c.vertices)>0 {
            verts:=fixture.bytes_make()
            for v in c.vertices {fixture.put_f32(&verts,v.x);fixture.put_f32(&verts,v.y)}
            inner:=fixture.bytes_make()
            fixture.tag(&inner,&w,"CutoutCustomVertices","StructProperty",len(verts.data),{struct_name="Vector2f"})
            fixture.tag(&props,&w,"CutoutCustomVertices","ArrayProperty",4+len(inner.data)+len(verts.data),{inner="StructProperty"})
            fixture.put_u32(&props,u32(len(c.vertices)))
            fixture.put_bytes(&props,inner.data[:])
            fixture.put_bytes(&props,verts.data[:])
        }
        if blend,saved:=c.blend.?;saved {fixture.bool_property(&props,&w,"bSubImageBlend",blend)}
        fixture.none(&props,&w)
        fixture.put_u32(&props,0)
        renderer:=fixture.export_add(&w,{class=fixture.script_class(&w,"/Script/Niagara","NiagaraSpriteRendererProperties"),name="Sprites",data=props.data[:]})
        p,error:=unreal.package_open(fixture.package_bytes(&w),context.temp_allocator)
        if !testing.expectf(t,error.code==.None,"%s: %v",c.name,error) {continue}
        lib:level.Library
        level.library_init(&lib,nil,context.temp_allocator)
        index,_:=level.library_add(&lib,"/Game/FX/NS_Cutout",&p)
        d:=level.Document{library=&lib,allocator=context.temp_allocator}
        d.properties.allocator,d.templates.allocator,d.by_ref.allocator=context.temp_allocator,context.temp_allocator,context.temp_allocator
        ref:=level.Ref{i32(index),unreal.Object_Ref(renderer)}
        verts,count:=niagara_sprite_cutout(&d,ref)
        testing.expectf(t,count==c.count,"%s: %d vertices",c.name,count)
        if count==4 {testing.expectf(t,verts[0]=={0.5,0} && verts[2]=={0.5,1},"%s: %v",c.name,verts)}
        testing.expectf(t,niagara_sub_image_blend(&d,ref)==c.blends,"%s: blends %v",c.name,!c.blends)
    }
}
