package cooked

import "core:mem"
import "core:strings"
import "core:testing"

@(private="file")
PROGRAM_DESCRIPTION :: `{"Material":"MI_Floor","CodeHash":"00112233aabbccdd","VertexFactory":"LocalVF",
"Pixel":{"Shader":"003_Pixel","Function":"dx_pixel","Source":"pixel.slang",
 "Inputs":[{"Id":0,"Semantic":"TEXCOORD10_centroid","Index":0,"Rows":1,"Integer":false,"Used":true},
           {"Id":1,"Semantic":"TEXCOORD","Index":0,"Rows":2,"Integer":false,"Used":true},
           {"Id":2,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Target","Index":0,"Rows":1,"Integer":false,"Used":true},
            {"Id":1,"Semantic":"SV_Target","Index":1,"Rows":1,"Integer":false,"Used":true},
            {"Id":2,"Semantic":"SV_Target","Index":2,"Rows":1,"Integer":false,"Used":true},
            {"Id":3,"Semantic":"SV_Target","Index":3,"Rows":1,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"VIEW_LAYOUT"},{"Name":"Scene","Layout":"f7e1b302"},{"Name":"Material","Layout":"01020304"}],
 "Bindings":[{"Kind":"Constant_Buffer","Slot":2,"Buffer":"Material","Size":64,"Registers":[3,1]},
             {"Kind":"Constant_Buffer","Slot":0,"Buffer":"View","Size":6796,"Registers":[44,163],"Members":[
               {"Register":44,"Names":["SVPositionToTranslatedWorld[row 0]"]},
               {"Register":163,"Names":["NumSceneColorMSAASamples.x","ProjectionDepthThicknessScale.y","PreExposure.z","OneOverPreExposure.w"]}]},
             {"Kind":"Raw_Buffer","Slot":1,"Buffer":"Scene","Resource":5},
             {"Kind":"Texture","Slot":4,"Buffer":"Material","Resource":2},
             {"Kind":"Sampler","Slot":0,"Buffer":"View","Resource":0,"Name":"MaterialTextureBilinearWrapedSampler"}]},
"Vertex":{"Shader":"001_Vertex","Function":"dx_vertex","Source":"vertex.slang",
 "Inputs":[{"Id":0,"Semantic":"ATTRIBUTE","Index":0,"Rows":1,"Integer":false,"Used":true},
           {"Id":1,"Semantic":"SV_VertexID","Index":0,"Rows":1,"Integer":true,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":false},
            {"Id":1,"Semantic":"TEXCOORD","Index":0,"Rows":2,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"VIEW_LAYOUT"},{"Name":"Scene","Layout":"f7e1b302"},{"Name":"LocalVF","Layout":"3aef5598"}],
 "Bindings":[{"Kind":"Constant_Buffer","Slot":2,"Buffer":"LocalVF","Size":148,"Registers":[0],"Members":[{"Register":0,"Names":["VertexFetch_Parameters"]}]},
             {"Kind":"Buffer","Slot":7,"Buffer":"LocalVF","Resource":0,"Name":"VertexFetch_TexCoordBuffer"}]},
"Parameters":{"Name":"MI_Floor","Evaluated":{"UniformBuffer":[[0,0,0,0],[1,2,3,4],[0,0,0,0],[0.5,0.25,0,1]],
 "TextureBindings":[{"Slot":0,"Texture":"/Game/T_Unused.T_Unused"},{"Slot":1,"Texture":"/Game/T_Floor_D.T_Floor_D"}]}}}`

@(private="file")
PROGRAM_VERTEX :: `void dx_vertex(inout Dx_Env e) {
int v1=0;
D v2=d_c(0.0);
int4 v3=int4(0);
D4 v4=(D4)0;
v1=dx_input_i(e,1,0,0);
v2=dx_input(e,0,0,2);
v3=dx_cb_i(e,2,0);
v4=dx_buffer(e,7,v1);
dx_output(e,1,0,0,v4.x);
dx_output(e,1,1,3,v2);
}
`

@(private="file")
PROGRAM_PIXEL :: `void dx_pixel(inout Dx_Env e) {
D v1=d_c(0.0);
float4 v2=float4(0.0);
v1=dx_input(e,1,1,3);
v2=dx_cb(e,2,3);
v2=dx_cb(e,0,44);
v2=dx_raw(e,1,(18),0);
v2=dx_sample(e,4,0,v1,v1,0.0);
if (v1.v<0.0) dx_discard(e);
dx_output(e,3,0,2,d_c(v2[0]));
}
`

@(test)
cooked_shader_program_answers_what_its_functions_read :: proc(t:^testing.T) {
    tracking:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracking,context.allocator)
    defer mem.tracking_allocator_destroy(&tracking)
    alloc:=mem.tracking_allocator(&tracking)

    description,_:=strings.replace_all(PROGRAM_DESCRIPTION,"VIEW_LAYOUT","cfe9c681",context.temp_allocator)
    p,err:=cooked_shader_program(description,PROGRAM_PIXEL,PROGRAM_VERTEX,alloc)
    _,bad:=err.?
    if !testing.expect(t,!bad,"a program of known layouts builds") {return}
    testing.expect_value(t,p.name,"Unreal_00112233aabbccdd_LocalVF")
    testing.expect_value(t,len(p.notes),0)
    // Parameters: the texture the shaders sample, then the registers they read, in order.
    if testing.expect_value(t,len(p.parameters),3) {
        testing.expect_value(t,p.parameters[0].name,"t1")
        testing.expect_value(t,p.parameters[0].texture,"/Game/T_Floor_D.T_Floor_D")
        testing.expect_value(t,p.parameters[1].name,"m1")
        testing.expect_value(t,p.parameters[1].value,[4]f32{1,2,3,4})
        testing.expect_value(t,p.parameters[2].name,"m3")
        testing.expect_value(t,p.parameters[2].value,[4]f32{0.5,0.25,0,1})
    }
    wants:=[]string{
        "//! mirai surface Unreal_00112233aabbccdd_LocalVF",
        "//! parameter t1 {\"kind\":\"texture\"}",
        "    uint t1;\n    float4 m1;\n    float4 m3;\n",
        "v1=int(e.vin[4].v);",          // SV_VertexID, the second vertex input
        "v2=e.vin[2];",
        "v3=asint(dx_localvf(e,0));",
        "    case 0: return asfloat(int4(0, 2, 0, 0));",
        "v4=dx_fetch_uv(e,v1);",
        "e.pin[4]=v4.x;",               // the vertex function writes the pixel function's TEXCOORD
        "e.pin[11]=v2;",
        "v1=e.pin[11];",
        "v2=e.p.m3;",
        "v2=dx_view(e,44);",
        "    case 44: return float4(e.position_dx, 0.0);",
        "    case 163: { float4 r = float4(0.0); r.x = asfloat(1); r.y = 1.0; r.z = 1.0; r.w = 1.0; return r; }",
        "v2=dx_primitive(e,(18));",
        "    case 35: return e.cpd[0];",
        "    case 36: return e.cpd[1];",
        "    e.cpd[0] = p.cpd0;",
        "    e.cpd[1] = p.cpd1;",
        "v2=dx_tex_sample(e.p.t1,v1,v1,0.0);",
        "if (v1.v<0.0) e.discarded=true;",
        "e.pout[14]=d_c(v2[0]);",
        "e.vin[0] = e.local[0];",
        "e.pin[0] = d_c(e.tangent[0]);",
        "e.pin[12] = d_make(e.pixel.x, 1.0, 0.0);",
        "s.base_color = saturate(float3(e.pout[12].v, e.pout[13].v, e.pout[14].v));",
    }
    for want in wants {
        testing.expectf(t,strings.contains(p.source,want),"the program has %q",want)
    }
    testing.expect(t,!strings.contains(p.source,"dx_input")&&!strings.contains(p.source,"dx_output")&&!strings.contains(p.source,"dx_cb"),"no call is left unanswered")
    cooked_shader_program_destroy(&p,alloc)
    testing.expect_value(t,len(tracking.allocation_map),0)

    // More registers than the parameters of a program hold: they are written into it as the
    // values of the material, and its name tells that material from another of the same shaders.
    many,_:=strings.replace_all(description,`"Registers":[3,1]`,`"Registers":[3,1,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19]`,context.temp_allocator)
    w,werr:=cooked_shader_program(many,PROGRAM_PIXEL,PROGRAM_VERTEX,alloc)
    _,wbad:=werr.?
    if testing.expect(t,!wbad,"a program of many registers builds") {
        testing.expect(t,strings.has_prefix(w.name,"Unreal_00112233aabbccdd_LocalVF_")&&len(w.name)==len("Unreal_00112233aabbccdd_LocalVF_")+8,"its name carries its values")
        testing.expect_value(t,len(w.parameters),1) // the texture alone
        testing.expect(t,strings.contains(w.source,"static const float4 DX_M3 = float4(0.5, 0.25, 0.0, 1.0);"))
        testing.expect(t,strings.contains(w.source,"v2=DX_M3;")&&!strings.contains(w.source,"float4 m3;"))
        cooked_shader_program_destroy(&w,alloc)
    }
    testing.expect_value(t,len(tracking.allocation_map),0)

    // A volume the shaders sample is answered by its binding as an image is: one of the
    // material is a note, not a program that fails to build.
    volume,_:=strings.replace_all(PROGRAM_PIXEL,"dx_sample(e,4,0,v1,v1,0.0)","dx_sample_level3(e,4,0,v1,v1,v1,0.0)",context.temp_allocator)
    vp,verr:=cooked_shader_program(description,volume,PROGRAM_VERTEX,alloc)
    _,vbad:=verr.?
    if testing.expect(t,!vbad,"a program that samples a volume builds") {
        testing.expect(t,len(vp.notes)==1&&strings.contains(vp.notes[0],"volume texture 2 of the material"))
        cooked_shader_program_destroy(&vp,alloc)
    }
    testing.expect_value(t,len(tracking.allocation_map),0)

    // An unnamed engine buffer of another layout is refused, not read wrong; so is a named one
    // that comes without its names.
    other,_:=strings.replace_all(description,`"f7e1b302"`,`"deadbeef"`,context.temp_allocator)
    _,err=cooked_shader_program(other,PROGRAM_PIXEL,PROGRAM_VERTEX,alloc)
    e,refused:=err.?
    testing.expect(t,refused&&strings.contains(e.detail,"Scene"),"another layout of the scene is refused")
    unnamed,_:=strings.replace_all(description,`"Name":"VertexFetch_TexCoordBuffer"`,`"Id":0`,context.temp_allocator)
    _,err=cooked_shader_program(unnamed,PROGRAM_PIXEL,PROGRAM_VERTEX,alloc)
    e,refused=err.?
    testing.expect(t,refused&&strings.contains(e.detail,"LocalVF")&&strings.contains(e.detail,"names"),"a vertex stream without its name is refused")
    testing.expect_value(t,len(tracking.allocation_map),0)

    // Hostile input ends in an error or a program, never a crash or a leak.
    hostile:=[][3]string{
        {"","",""},
        {"{","",""},
        {"[]","",""},
        {`{"CodeHash":"../x"}`,"",""},
        {`{"CodeHash":"00"}`,"",""},
        {`{"CodeHash":"00","VertexFactory":"a b"}`,"",""},
        {`{"CodeHash":"00","VertexFactory":"NiagaraSpriteVF","Collections":7,"Pixel":{"Inputs":[{"Semantic":"TEXCOORD","Index":1,"Rows":3,"Used":true}],"Outputs":[{"Semantic":"SV_Target","Used":true}]}}`,"dx_cb(e,0,1);dx_sample(e,1,2,a,b,c);",""},
        {`{"CodeHash":"00","VertexFactory":"LocalVF","Pixel":{"Inputs":[{"Rows":999999999}],"Outputs":[{}]},"Vertex":7}`,"dx_input(e,0,99,0)",""},
        {description,"v1=dx_input(e,1,1","v=dx_output(e"},
        {description,"v1=dx_input(e,v9,0,0);",""},
        {description,"dx_output(e,3,0);",""},
        {description,"v=dx_sample(e,99,0,a,b,c);v=dx_raw(e,9,1,0);v=dx_buffer(e,(-3),1);v=dx_unknown(e);",""},
        {description,PROGRAM_PIXEL,"dx_output(e,0,0,0,v);"},
    }
    for h in hostile {
        got,_:=cooked_shader_program(h[0],h[1],h[2],alloc)
        cooked_shader_program_destroy(&got,alloc)
    }
    testing.expect_value(t,len(tracking.allocation_map),0)
}

// A surface that blends and takes light: its shaders light it by the sky they read, which a
// program answers even and white, and once more by none; the light it adds is the colour it
// reflects, which Mirai lights with the lights at the point, and what it shows unlit its glow.
// One that reads no sky shows its colour as it is.
@(test)
cooked_translucent_program_takes_light_from_mirai :: proc(t:^testing.T) {
    description:=`{"Material":"MI_Smoke","CodeHash":"00112233aabbccdd","VertexFactory":"LocalVF",
"Pixel":{"Shader":"003_Pixel","Function":"dx_pixel","Source":"pixel.slang",
 "Inputs":[{"Id":0,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Target","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"cfe9c681"}],
 "Bindings":[{"Kind":"Raw_Buffer","Slot":3,"Buffer":"View","Resource":48,"Name":"SkyIrradianceEnvironmentMap"}]},
"Parameters":{"Name":"MI_Smoke","BlendMode":"BLEND_Translucent","Evaluated":{"UniformBuffer":[],"TextureBindings":[]}}}`
    lit_pixel:=`void dx_pixel(inout Dx_Env e) {
float4 v1=float4(0.0);
v1=dx_raw(e,3,(0),0);
dx_output(e,0,0,0,d_c(0.5*v1[3]+0.1));
dx_output(e,0,0,3,d_c(0.5));
}
`
    p,err:=cooked_shader_program(description,lit_pixel,"",context.temp_allocator)
    e0,bad:=err.?
    if !testing.expectf(t,!bad,"a program that reads the sky builds: %v",e0) {return}
    for want in ([]string{"v1=dx_sky(e,(0));","e.sky = 0.0;","s.unlit = false;","s.base_color = max(scene - unlit, float3(0.0));","s.emission = max(unlit, float3(0.0));"}) {
        testing.expectf(t,strings.contains(p.source,want),"the program has %q",want)
    }
    unlit_pixel,_:=strings.replace_all(lit_pixel,"v1=dx_raw(e,3,(0),0);","",context.temp_allocator)
    u,uerr:=cooked_shader_program(description,unlit_pixel,"",context.temp_allocator)
    _,ubad:=uerr.?
    if !testing.expect(t,!ubad,"a program that reads no sky builds") {return}
    testing.expect(t,strings.contains(u.source,"s.unlit = true;")&&!strings.contains(u.source,"e.sky = 0.0;"),"it shows its colour as it is")

    // One whose pass says whether the sky lights it (Shared.UseBasePassSkylight of its uniform
    // buffer) is told that it does: otherwise the sky adds nothing and the surface reflects no
    // colour.
    gated:=`{"Material":"MI_Spike","CodeHash":"00112233aabbccdd","VertexFactory":"LocalVF",
"Pixel":{"Shader":"003_Pixel","Function":"dx_pixel","Source":"pixel.slang",
 "Inputs":[{"Id":0,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Target","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"cfe9c681"},{"Name":"TranslucentBasePass","Layout":"642995f2"}],
 "Bindings":[{"Kind":"Raw_Buffer","Slot":3,"Buffer":"View","Resource":48,"Name":"SkyIrradianceEnvironmentMap"},
             {"Kind":"Constant_Buffer","Slot":1,"Buffer":"TranslucentBasePass","Size":4096,"Registers":[117,199],"Members":[
               {"Register":117,"Names":["Shared.UseBasePassSkylight.x"]},
               {"Register":199,"Names":["LumenTranslucencyLighting.TranslucencyGIGridSize.xyz"]}]}]},
"Parameters":{"Name":"MI_Spike","BlendMode":"BLEND_Translucent","Evaluated":{"UniformBuffer":[],"TextureBindings":[]}}}`
    gated_pixel:=`void dx_pixel(inout Dx_Env e) {
float4 v1=float4(0.0);
int4 v2=int4(0);
int4 v3=int4(0);
v2=dx_cb_i(e,1,117);
v3=dx_cb_i(e,1,199);
if (v2[0]!=0&&v3[2]==0) v1=dx_raw(e,3,(0),0);
dx_output(e,0,0,0,d_c(0.5*v1[3]));
dx_output(e,0,0,3,d_c(0.5));
}
`
    g,gerr:=cooked_shader_program(gated,gated_pixel,"",context.temp_allocator)
    g0,gbad:=gerr.?
    if !testing.expectf(t,!gbad,"a program whose pass gates the sky builds: %v",g0) {return}
    testing.expect(t,strings.contains(g.source,"v2=asint(dx_translucent_pass(e,117));"),"the pass is read by its members")
    testing.expect(t,strings.contains(g.source,"    case 117: { float4 r = float4(0.0); r.x = asfloat(1); return r; }"),"the sky lights it")
    testing.expect(t,!strings.contains(g.source,"case 199:")&&len(g.notes)==0,"the rest of the pass's constants stay off")
}

// The engine's buffers are read by the names of their members and resources, wherever a build
// of the engine lays them out: registers and resources shifted from where another version has them
// translate to the same answers, and the members of one register to their own components.
@(test)
cooked_program_reads_engine_buffers_by_name :: proc(t:^testing.T) {
    description:=`{"Material":"MI_Shifted","CodeHash":"00112233aabbccdd","VertexFactory":"NiagaraSpriteVF",
"Pixel":{"Shader":"003_Pixel","Function":"dx_pixel","Source":"pixel.slang",
 "Inputs":[{"Id":0,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Target","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"0badf00d"},{"Name":"TranslucentBasePass","Layout":"12345678"},{"Name":"NiagaraSpriteVF","Layout":"87654321"},{"Name":"Primitive","Layout":"11111111"}],
 "Bindings":[{"Kind":"Constant_Buffer","Slot":0,"Buffer":"View","Size":8192,"Registers":[7,300,301,302],"Members":[
               {"Register":7,"Names":["SVPositionToTranslatedWorld[row 3]"]},
               {"Register":300,"Names":["Random.x","GameTime.y","RealTime.z"]},
               {"Register":301,"Names":["SomeUnansweredViewMember"]},
               {"Register":302,"Names":["SkyLightColor"]}]},
             {"Kind":"Constant_Buffer","Slot":1,"Buffer":"TranslucentBasePass","Size":8192,"Registers":[3],"Members":[
               {"Register":3,"Names":["Shared.Fog.EndDistance.x","Shared.UseBasePassSkylight.y"]}]},
             {"Kind":"Constant_Buffer","Slot":2,"Buffer":"NiagaraSpriteVF","Size":512,"Registers":[2],"Members":[
               {"Register":2,"Names":["MaterialParamValidMask.w"]}]},
             {"Kind":"Constant_Buffer","Slot":3,"Buffer":"Primitive","Size":1024,"Registers":[5],"Members":[
               {"Register":5,"Names":["Flags.x","InstanceSceneDataOffset.y"]}]},
             {"Kind":"Texture","Slot":4,"Buffer":"TranslucentBasePass","Resource":7,"Name":"SceneTextures.SceneDepthTexture"},
             {"Kind":"Texture","Slot":5,"Buffer":"TranslucentBasePass","Resource":35,"Name":"BlueNoise.ScalarTexture"},
             {"Kind":"Raw_Buffer","Slot":6,"Buffer":"TranslucentBasePass","Resource":2,"Name":"EyeAdaptationBuffer"},
             {"Kind":"Raw_Buffer","Slot":7,"Buffer":"View","Resource":9,"Name":"SkyIrradianceEnvironmentMap"}]},
"Parameters":{"Name":"MI_Shifted","BlendMode":"BLEND_Translucent","Evaluated":{"UniformBuffer":[],"TextureBindings":[]}}}`
    pixel:=`void dx_pixel(inout Dx_Env e) {
float4 v1=float4(0.0);
int4 v2=int4(0);
v1=dx_cb(e,0,7);
v1=dx_cb(e,0,300);
v1=dx_cb(e,0,301);
v1=dx_cb(e,0,302);
v2=dx_cb_i(e,1,3);
v2=dx_cb_i(e,2,2);
v1=dx_cb(e,3,5);
v1=dx_sample_level(e,4,0,v1,v1,0.0);
v1=dx_sample_level(e,5,0,v1,v1,0.0);
v1=dx_raw(e,6,0,0);
v1=dx_raw(e,7,(1),0);
dx_output(e,0,0,0,d_c(v1[0]));
dx_output(e,0,0,3,d_c(0.5));
}
`
    p,err:=cooked_shader_program(description,pixel,"",context.temp_allocator)
    e0,bad:=err.?
    if !testing.expectf(t,!bad,"a program of shifted named buffers builds: %v",e0) {return}
    wants:=[]string{
        "v1=dx_view(e,7);",
        "    case 7: return float4((e.position - e.camera) - e.position_dx * e.pixel.x - e.position_dy * e.pixel.y, 1.0);",
        "    case 300: { float4 r = float4(0.0); r.y = e.time; r.z = e.time; return r; }",
        "    case 302: return float4(1.0, 1.0, 1.0, 0.0);",
        "v2=asint(dx_translucent_pass(e,3));",
        "    case 3: { float4 r = float4(0.0); r.y = asfloat(1); return r; }",
        "v2=asint(dx_factory(e,2));",
        "    case 2: { float4 r = float4(0.0); r.w = asfloat(dx_particle_mask(e)); return r; }",
        "v1=dx_primitive_cb(e,5);",
        "v1=float4(e.scene_depth);",
        "v1=float4(0.0);",
        "v1=float4(1.0);",
        "v1=dx_sky(e,(1));",
    }
    for want in wants {
        testing.expectf(t,strings.contains(p.source,want),"the program has %q",want)
    }
    // No register is answered by the number another layout gives it.
    testing.expect(t,!strings.contains(p.source,"case 44:")&&!strings.contains(p.source,"case 117:")&&!strings.contains(p.source,"case 301:"),"no register is answered by its number")
    testing.expect(t,len(p.notes)==1&&strings.contains(p.notes[0],"SomeUnansweredViewMember of View"),"the member left unanswered is a note")
    sky:=false
    for l in p.limits {sky||=strings.contains(l,"the light of a surface that blends")}
    testing.expect(t,sky,"reading the sky's colour by name is a limit")
}

@(test)
cooked_program_answers_global_sdf_and_material_collections :: proc(t:^testing.T) {
    description:=`{"Material":"MI_Stair","CodeHash":"aabbccdd00112233","VertexFactory":"LocalVF",
"Pixel":{"Shader":"003_Pixel","Function":"dx_pixel","Source":"pixel.slang",
 "Inputs":[{"Id":0,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Target","Index":0,"Rows":1,"Integer":false,"Used":true},
            {"Id":1,"Semantic":"SV_Target","Index":1,"Rows":1,"Integer":false,"Used":true},
            {"Id":2,"Semantic":"SV_Target","Index":2,"Rows":1,"Integer":false,"Used":true},
            {"Id":3,"Semantic":"SV_Target","Index":3,"Rows":1,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"cfe9c681"},{"Name":"MaterialCollection0","Layout":"12345678"},{"Name":"Scene","Layout":"f7e1b302"}],
 "Bindings":[{"Kind":"Constant_Buffer","Slot":0,"Buffer":"View","Size":6796,"Registers":[0,253,254,256],"Members":[
               {"Register":0,"Names":["TranslatedWorldToClip[row 0]"]},
               {"Register":253,"Names":["GlobalDistanceFieldMipFactor.x","GlobalDistanceFieldMipTransition.y","GlobalDistanceFieldClipmapSizeInPages.z"]},
               {"Register":254,"Names":["GlobalDistanceFieldInvPageAtlasSize.xyz"]},
               {"Register":256,"Names":["GlobalVolumeTexelSize.x","MaxGlobalDFAOConeDistance.y","NumGlobalSDFClipmaps.z","CoveredExpandSurfaceScale.w"]}]},
             {"Kind":"Constant_Buffer","Slot":1,"Buffer":"MaterialCollection0","Size":1824,"Registers":[1]},
             {"Kind":"Raw_Buffer","Slot":2,"Buffer":"Scene","Resource":4},
             {"Kind":"Texture","Slot":0,"Buffer":"View","Resource":21,"Name":"GlobalDistanceFieldPageAtlasTexture"},
             {"Kind":"Texture","Slot":1,"Buffer":"View","Resource":23,"Name":"GlobalDistanceFieldPageTableTexture"}]},
"Parameters":{"Name":"MI_Stair","Evaluated":{"UniformBuffer":[],"TextureBindings":[]}},
"Collections":[{"Path":"/Game/Global.Global","UniformBuffer":[[0,0,0,0],[0.25,0.5,0.75,1.0]]}]}`
    pixel:=`void dx_pixel(inout Dx_Env e) {
float4 v1=float4(0.0);
float4 v2=float4(0.0);
v1=dx_cb(e,0,0);
v1=dx_cb(e,0,253);
v1=dx_cb(e,0,254);
v1=dx_cb(e,0,256);
v2=dx_cb(e,1,1);
v1=dx_raw(e,2,(0),0);
v1=dx_sample_level3(e,0,0,v1,v1,v1,0.0);
v1=dx_sample_level3(e,1,0,v1,v1,v1,0.0);
dx_output(e,3,0,0,d_c(v2[0]));
}
`
    p,err:=cooked_shader_program(description,pixel,"",context.temp_allocator)
    e0,bad:=err.?
    if !testing.expectf(t,!bad,"global SDF and MaterialCollection0 program builds: %v",e0) {return}
    testing.expect_value(t,len(p.notes),0)
    testing.expect(t,strings.contains(p.source,"v2=float4(0.25, 0.5, 0.75, 1.0);"),"MaterialCollection0 register 1 inlined")
    testing.expect(t,strings.contains(p.source,"v1=float4(0.0);"),"GlobalDistanceField textures answered with zero")
}

@(test)
cooked_program_translated_world_centers_on_camera :: proc(t:^testing.T) {
    description:=`{"Material":"MI_Fresnel","CodeHash":"1122334455667788","VertexFactory":"LocalVF",
"Pixel":{"Shader":"003_Pixel","Function":"dx_pixel","Source":"pixel.slang",
 "Inputs":[{"Id":0,"Semantic":"TEXCOORD","Index":9,"Rows":1,"Integer":false,"Used":true},
           {"Id":1,"Semantic":"SV_Position","Index":0,"Rows":1,"Integer":false,"Used":true}],
 "Outputs":[{"Id":0,"Semantic":"SV_Target","Index":0,"Rows":1,"Integer":false,"Used":true},
            {"Id":1,"Semantic":"SV_Target","Index":1,"Rows":1,"Integer":false,"Used":true},
            {"Id":2,"Semantic":"SV_Target","Index":2,"Rows":1,"Integer":false,"Used":true},
            {"Id":3,"Semantic":"SV_Target","Index":3,"Rows":1,"Integer":false,"Used":true}],
 "UniformBuffers":[{"Name":"View","Layout":"cfe9c681"}],
 "Bindings":[{"Kind":"Constant_Buffer","Slot":0,"Buffer":"View","Size":6796,"Registers":[47,128],"Members":[
               {"Register":47,"Names":["SVPositionToTranslatedWorld[row 3]"]},
               {"Register":128,"Names":["RelativePreViewTranslationTO.xyz"]}]}]},
"Parameters":{"Name":"MI_Fresnel","Evaluated":{"UniformBuffer":[],"TextureBindings":[]}}}`
    pixel:=`void dx_pixel(inout Dx_Env e) {
float4 v1=float4(0.0);
float4 v2=float4(0.0);
v1=dx_cb(e,0,47);
v2=dx_cb(e,0,128);
dx_output(e,3,0,0,d_c(v1[0] - v2[0]));
}
`
    p,err:=cooked_shader_program(description,pixel,"",context.temp_allocator)
    e0,bad:=err.?
    if !testing.expectf(t,!bad,"translated world program builds: %v",e0) {return}
    testing.expect_value(t,len(p.notes),0)
    testing.expect(t,strings.contains(p.source,"e.camera = e.position + e.eye * (ctx.eye_distance * 100.0);"),"camera position uses eye_distance")
    testing.expect(t,strings.contains(p.source,"case 47: return float4((e.position - e.camera) - e.position_dx * e.pixel.x - e.position_dy * e.pixel.y, 1.0);"),"SVPositionToTranslatedWorld centers on camera")
    testing.expect(t,strings.contains(p.source,"case 128: { float4 r = float4(0.0); r.xyz = -e.camera; return r; }"),"RelativePreViewTranslationTO negates camera")
    testing.expect(t,strings.contains(p.source,"e.pin[0] = d_make(e.position[0] - e.camera[0], e.position_dx[0], e.position_dy[0]);"),"TEXCOORD9 carries translated world position")
}
