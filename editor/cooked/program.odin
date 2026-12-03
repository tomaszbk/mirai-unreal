package cooked

import "core:encoding/json"
import "core:fmt"
import core_hash "core:hash"
import "core:slice"
import "core:strconv"
import "core:strings"

// A material as the program its own compiled shaders are: `ue5parse shader --program` gives
// the pixel shader that fills the surface targets and the vertex shader that feeds it, each
// as one function over dx_* calls, with what they read. Here those calls become Mirai's: the
// vertex function runs at the pixel on what the mesh gives there (position, frame, texture
// coordinates, colour, with their derivatives), its interpolants feed the pixel function, and
// the targets it writes are the surface. The engine's own uniform buffers (the view, the
// primitive, the vertex streams) are answered from the surface context, in Unreal's units and
// axes; the material's uniform buffer and textures are the parameters of the program, so the
// instances of one shader map share one program.

// One parameter of the program, in the order of its struct Parameters, with what the
// material gives it.
Cooked_Program_Parameter :: struct {
    name:string,
    is_texture:bool,
    texture:string, // object path of the texture, "" where the material binds none
    value:[4]f32,   // a register of the material's uniform buffer
}

Cooked_Shader_Program :: struct {
    name:string,   // Unreal_<shader map hash>_<vertex factory>: the same for every material of the map
    source:string, // the Slang surface program
    parameters:[]Cooked_Program_Parameter,
    notes:[]string,  // what the program reads that is answered with zeros
    limits:[]string, // what a particle gives its material in Unreal and not in a surface context
}

cooked_shader_program_destroy :: proc(p:^Cooked_Shader_Program,allocator:=context.allocator) {
    delete(p.name,allocator)
    delete(p.source,allocator)
    for prm in p.parameters {
        delete(prm.name,allocator)
        delete(prm.texture,allocator)
    }
    delete(p.parameters,allocator)
    for n in p.notes {delete(n,allocator)}
    delete(p.notes,allocator)
    for n in p.limits {delete(n,allocator)}
    delete(p.limits,allocator)
    p^={}
}

// The engine's uniform buffers are read by the names program.json gives their members (Members
// by register of a constant buffer, Name of a resource): ue5parse names a buffer only where its
// layout table has the hash the shader carries, so a register is never read by a number another
// build of the engine lays out elsewhere. These buffers are answered only by name: a program
// that reads one without names is refused.
@(private="file")
NAMED_BUFFERS :: [?]string{"View","LocalVF","Primitive",TRANSLUCENT_PASS,OPAQUE_PASS,TRANSLUCENT_SELF_SHADOW,
    "NiagaraSpriteVF","NiagaraRibbonVF","NiagaraMeshVF","SpriteVF","MeshParticleVF"}

// The buffers no layout of ue5parse names, answered by register or resource index: by the hash
// of the layout those numbers are of, so another layout is refused instead of read wrong.
@(private="file")
KNOWN_LAYOUTS :: [2][2]string{{"Scene","f7e1b302"},{SKIN_PASS_THROUGH,"fc97ef48"}}

// One member of a named buffer and its value: a Slang expression as wide as the components of
// the row the member takes (all four without a swizzle in its name), with ints as asfloat. ""
// is zero on purpose, which is no note.
@(private="file")
Member_Answer :: struct {name,value:string}

// The view's uniform buffer. Translated world puts the eye at the origin (PreViewTranslation =
// -e.camera), so normalize(-TranslatedWorldPosition) equals e.eye (CameraVector) and
// TranslatedWorldPosition - PreViewTranslation recovers e.position (WorldPosition). The point's
// place in the image and its translated world place are tied by SVPositionToTranslatedWorld with
// the surface derivatives. What places the volumes of fog and of the lights near the view is zero,
// as are the clip transform, the overrides a debug view adds, and the subsurface scattering pass.
@(private="file",rodata)
view_members:=[?]Member_Answer{
    {"SVPositionToTranslatedWorld[row 0]","float4(e.position_dx, 0.0)"},
    {"SVPositionToTranslatedWorld[row 1]","float4(e.position_dy, 0.0)"},
    {"SVPositionToTranslatedWorld[row 2]",""},
    {"SVPositionToTranslatedWorld[row 3]","float4((e.position - e.camera) - e.position_dx * e.pixel.x - e.position_dy * e.pixel.y, 1.0)"},
    // The right, the up and the front of the camera, and its translated-world origin.
    {"CameraViewToTranslatedWorld[row 0]","float4(normalize(e.position_dx), 0.0)"},
    {"CameraViewToTranslatedWorld[row 1]","float4(-normalize(e.position_dy), 0.0)"},
    {"CameraViewToTranslatedWorld[row 2]","float4(-e.eye, 0.0)"},
    {"CameraViewToTranslatedWorld[row 3]","float4(0.0, 0.0, 0.0, 1.0)"},
    {"ViewToClip[row 3]","float4(0.0, 0.0, 10.0, 0.0)"}, // a perspective
    {"ViewForward","-e.eye"},
    {"InvDeviceZToWorldZTransform","float4(1.0, 0.0, 0.0, 1e30)"}, // a device depth is the depth
    {"ScreenPositionScaleBias","float4(0.5, -0.5, 0.5, 0.5)"},
    {"RelativeWorldCameraOriginTO","e.camera"},
    {"ViewOriginLow","e.camera"},
    {"TranslatedWorldCameraOrigin","float3(0.0)"},
    {"WorldViewOriginLow","e.camera"},
    {"ViewSizeAndInvSize","float4(e.image, 1.0 / max(e.image, float2(1.0)))"},
    {"BufferSizeAndInvSize","float4(e.image, 1.0 / max(e.image, float2(1.0)))"},
    {"NumSceneColorMSAASamples","asfloat(1)"},
    {"ProjectionDepthThicknessScale","1.0"},
    {"PreExposure","1.0"},
    {"OneOverPreExposure","1.0"},
    {"TemporalAAParams","float4(0.0, 1.0, 0.0, 0.0)"}, // the first of one sample, no jitter
    {VIEW_SKY_COLOR,"float4(1.0, 1.0, 1.0, 0.0)"},
    {"DiffuseOverrideParameter","float4(0.0, 0.0, 0.0, 1.0)"}, // add, times
    {"SpecularOverrideParameter","float4(0.0, 0.0, 0.0, 1.0)"},
    {"NormalOverrideParameter","float4(0.0, 0.0, 0.0, 1.0)"},
    {"RoughnessOverrideParameter","float2(0.0, 1.0)"},
    {"AmbientOcclusionOverrideParameter","float2(0.0, 1.0)"},
    {"PrevFrameGameTime","e.time"},
    {"PrevFrameRealTime","e.time"},
    {"OutOfBoundsMask",""},
    {"WorldCameraMovementSinceLastFrame",""},
    {"CullingSign","1.0"},
    {"NearPlane","10.0"},
    {"OrthoFarPlane",""},
    {"GameTime","e.time"},
    {"RealTime","e.time"},
    {"DeltaTime","1.0 / 60.0"},
    {"MaterialTextureMipBias",""},
    {"MaterialTextureDerivativeMultiply","1.0"},
    {"Random",""},
    {"MaterialMaxEmissiveValue","1e30"},
    {"FirstPersonScale",""},
    {"PrevFirstPersonScale",""},
    {"PostVolumeUserFlags",""},
    {"RelativeWorldToClip[row 0]",""},
    {"RelativeWorldToClip[row 1]",""},
    {"RelativeWorldToClip[row 2]",""},
    {"RelativeWorldToClip[row 3]",""},
    {"TranslatedWorldToClip[row 0]",""},
    {"TranslatedWorldToClip[row 1]",""},
    {"TranslatedWorldToClip[row 2]",""},
    {"TranslatedWorldToClip[row 3]",""},
    {"GlobalDistanceFieldMipFactor",""},
    {"GlobalDistanceFieldMipTransition",""},
    {"GlobalDistanceFieldClipmapSizeInPages",""},
    {"GlobalDistanceFieldInvPageAtlasSize",""},
    {"GlobalVolumeTexelSize",""},
    {"MaxGlobalDFAOConeDistance",""},
    {"NumGlobalSDFClipmaps",""},
    {"CoveredExpandSurfaceScale",""},
    {"GlobalVolumeCenterAndExtent[0]",""},
    {"GlobalVolumeCenterAndExtent[1]",""},
    {"GlobalVolumeCenterAndExtent[2]",""},
    {"GlobalVolumeCenterAndExtent[3]",""},
    {"GlobalVolumeCenterAndExtent[4]",""},
    {"GlobalVolumeCenterAndExtent[5]",""},
    {"GlobalVolumeWorldToUVAddAndMul[0]",""},
    {"GlobalVolumeWorldToUVAddAndMul[1]",""},
    {"GlobalVolumeWorldToUVAddAndMul[2]",""},
    {"GlobalVolumeWorldToUVAddAndMul[3]",""},
    {"GlobalVolumeWorldToUVAddAndMul[4]",""},
    {"GlobalVolumeWorldToUVAddAndMul[5]",""},
    {"ViewOriginHigh",""},
    {"ViewTilePosition",""},
    {"RelativePreViewTranslationTO","-e.camera"},
    {"TemporalAAJitter",""},
    {"ViewRectMin",""},
    {"FrameNumber",""},
    {"FrameCounter",""},
    {"StateFrameIndexMod8",""},
    {"StateFrameIndex",""},
    {"StateOutputFrameIndex",""},
    {"DebugViewModeMask",""},
    {"WorldIsPaused",""},
    {"CameraCut",""},
    {"UnlitViewmodeMask",""},
    {"TranslucencyLightingVolumeMin[0]",""},
    {"TranslucencyLightingVolumeMin[1]",""},
    {"TranslucencyLightingVolumeInvSize[0]",""},
    {"TranslucencyLightingVolumeInvSize[1]",""},
    {VIEW_SUN_DIRECTION,""},
    {"NormalCurvatureToRoughnessScaleBias",""},
    {"RenderingReflectionCaptureMask",""},
    {"bCheckerboardSubsurfaceProfileRendering",""},
    {"VolumetricFogInvGridSize",""},
    {"VolumetricFogGridZParams",""},
    {"VolumetricFogScreenToResourceUV",""},
    {"VolumetricFogUVMax",""},
    {"EnableSkyLight",""},
    {"HairRenderInfoBits",""},
    {"HairComponents",""},
    {"bSubsurfacePostprocessEnabled",""},
    {"EnvironmentComponentsFlags",""},
}
// The light of the sky in the view's buffer. A program is not told the lights of the scene: the
// sky its shaders read is even and white, and what it adds is the colour Mirai lights.
@(private="file") VIEW_SKY_COLOR :: "SkyLightColor"
@(private="file") LIMIT_EVEN_SKY :: "the light of a surface that blends comes from all around it, as Mirai lights it at the point: not by the direction of each light"
// The direction of the sun. A program does not know where the sun is.
@(private="file") VIEW_SUN_DIRECTION :: "AtmosphereLightDirection[0]"

// The uniform buffer of the pass that draws what blends. Its constants are those of the fog of
// the scene, off here (Mirai fogs what it draws itself), of the lights, zero, and whether the
// sky lights a surface in its own pass: it does, since that even white sky is how a program
// learns the colour it reflects. Every other member is zero without a note.
@(private="file") TRANSLUCENT_PASS :: "TranslucentBasePass"
@(private="file",rodata)
translucent_members:=[1]Member_Answer{{"Shared.UseBasePassSkylight","asfloat(1)"}}
@(private="file") TRANSLUCENT_SELF_SHADOW :: "TranslucentSelfShadow"

// The uniform buffer of the pass that draws what is opaque.
@(private="file") OPAQUE_PASS :: "OpaqueBasePass"

// The local vertex factory's parameters: no colour mask, two texture coordinates, vertex zero,
// no skin before it, no lightmap and no flags.
@(private="file",rodata)
localvf_members:=[4]Member_Answer{
    {"VertexFetch_Parameters","asfloat(int4(0, 2, 0, 0))"},
    {"PreSkinBaseVertexIndex",""},{"LODLightmapDataIndex",""},{"Flags",""},
}

// The resources of the named buffers a program reads, by name: what answers a texture, a raw
// buffer or a vertex stream, with %s the coordinate where it takes one.
@(private="file",rodata)
resource_answers:=[?]Member_Answer{
    // The depth of the scene behind the surface, as the view's depth transform reads it.
    {"SceneTextures.SceneDepthTexture","float4(e.scene_depth)"},
    // The custom depth: nothing draws into it here, so it is as far as can be.
    {"SceneTextures.CustomDepthTexture","float4(1e9)"},
    // The fog the volume of the scene integrates, the volume of the lights near the view (two
    // cascades), that of the bounced light and the noise that dithers them: empty.
    {"Shared.Fog.IntegratedLightScattering","float4(0.0)"},
    {"TranslucencyLightingVolume.TranslucencyLightingVolumeAmbientInner","float4(0.0)"},
    {"TranslucencyLightingVolume.TranslucencyLightingVolumeAmbientOuter","float4(0.0)"},
    {"TranslucencyLightingVolume.TranslucencyLightingVolumeDirectionalInner","float4(0.0)"},
    {"TranslucencyLightingVolume.TranslucencyLightingVolumeDirectionalOuter","float4(0.0)"},
    {"LumenTranslucencyLighting.TranslucencyGIVolumeHistory0","float4(0.0)"},
    {"BlueNoise.ScalarTexture","float4(0.0)"},
    {"BlueNoise.Vec2Texture","float4(0.0)"},
    // Global distance field textures: empty (no global SDF volume in Mirai surface context).
    {"GlobalDistanceFieldPageTableTexture","float4(0.0)"},
    {"GlobalDistanceFieldPageAtlasTexture","float4(0.0)"},
    {"GlobalDistanceFieldCoverageAtlasTexture","float4(0.0)"},
    {"GlobalDistanceFieldMipTexture","float4(0.0)"},
    // How much the eye has adapted: the exposure is Mirai's, so one.
    {"EyeAdaptationBuffer","float4(1.0)"},
    // The light of the sky as spherical harmonics, by row.
    {"SkyIrradianceEnvironmentMap","dx_sky(e,%s)"},
    {"VertexFetch_TexCoordBuffer","dx_fetch_uv(e,%s)"},
    {"VertexFetch_PositionBuffer","dx_fetch_position(e,%s)"},
    {"VertexFetch_PreSkinPositionBuffer","dx_fetch_position(e,%s)"},
    {"VertexFetch_PackedTangentsBuffer","dx_fetch_tangent(e,%s)"},
    {"VertexFetch_ColorComponentsBuffer","dx_fetch_color(e,%s)"},
}

// What a pixel shader reads of the primitive only to mark what is out of its bounds, which the
// view never asks for here: zero.
@(private="file",rodata)
primitive_members:=[?]Member_Answer{
    {"Flags",""},{"InstanceSceneDataOffset",""},{"NumInstanceSceneDataEntries",""},{"SingleCaptureIndex",""},
    {"InvNonUniformScale",""},{"ObjectBoundsX",""},{"ObjectBoundsY",""},{"ObjectBoundsZ",""},
    {"ObjectWorldPositionHighAndRadius",""},{"ObjectWorldPositionLow",""},{"MinMaterialDisplacement",""},
    {"LocalObjectBoundsMin",""},{"LocalObjectBoundsMax",""},
    {"MaterialCacheDescriptor",""},{"NaniteRayTracingDataOffset",""},{"MaxWPOExtent",""},{"CustomStencilValueAndMask",""},
}

// Of the buffer of a vertex factory of particles a pixel shader reads which dynamic parameters
// the emitter gives.
@(private="file",rodata)
particle_members:=[1]Member_Answer{{"MaterialParamValidMask","asfloat(dx_particle_mask(e))"}}

// A vertex factory of particles: its vertex shader builds each particle from the buffers of
// the simulation, which a surface program does not have; the pixel shader takes what the
// particle gives straight from the surface context. Which interpolant carries the colour of
// the particle, its texture coordinates and its first dynamic parameter, by semantic and index.
@(private="file")
Particle_Factory :: struct {
    name:string,
    color:Interpolant,
    texcoords:Interpolant,
    parameter:Interpolant, // its first dynamic parameter of four, each the next index
    vertex_color:Interpolant, // of the mesh a mesh particle draws; "" for sprites
}
@(private="file")
Interpolant :: struct {semantic:string,index:int}
@(private="file")
PARTICLE_FACTORIES :: [5]Particle_Factory{
    {"NiagaraSpriteVF",{"TEXCOORD",0},{"TEXCOORD",1},{"PARTICLE_DYNAMIC_PARAM",0},{}},
    {"NiagaraRibbonVF",{"TEXCOORD",0},{"TEXCOORD",1},{"PARTICLE_DYNAMIC_PARAM",0},{}},
    {"NiagaraMeshVF",{"COLOR",1},{"TEXCOORD",0},{"COLOR",2},{"COLOR",0}},
    {"SpriteVF",{"TEXCOORD",2},{"TEXCOORD",3},{"PARTICLE_DYNAMIC_PARAM",0},{}},
    {"MeshParticleVF",{"COLOR",1},{"TEXCOORD",0},{"COLOR",2},{"COLOR",0}},
}

// The streams of a local vertex factory whose vertices a skin wrote: positions now and
// before, then tangents at rest and now. A mesh that is not skinned has its own in them.
@(private="file") SKIN_PASS_THROUGH :: "GPUSkinPassThroughVFLooseParameters"

// Resources of the scene's buffer, by their index in its layout.
@(private="file") SCENE_INSTANCE_DATA :: 3
@(private="file") SCENE_INSTANCE_PAYLOAD :: 4
@(private="file") SCENE_PRIMITIVE_DATA :: 5

@(private="file") PROGRAM_MAX_FIELDS :: 32
@(private="file") PROGRAM_MAX_BYTES :: 256

@(private="file")
Element :: struct {semantic:string,index,rows,base:int,integer,used:bool}

@(private="file")
Bind :: struct {kind,buffer,name:string,slot,resource:int} // name: of the resource in its buffer's layout

@(private="file")
Stage :: struct {
    inputs,outputs:[]Element,
    buffers:[]string, // by constant buffer slot
    binds:[]Bind,
    registers:map[string][]int, // by buffer name: those read
    members:map[string]map[int][]string, // by buffer name: the members of each register read
    in_size,out_size:int,
}

@(private="file")
json_int :: proc(v:json.Value,fallback:=-1) -> int {
    #partial switch x in v {
    case json.Integer:return int(x)
    case json.Float:return int(x)
    }
    return fallback
}

@(private="file")
stage_parse :: proc(v:json.Value) -> (s:Stage,problem:string) {
    elements :: proc(v:json.Value) -> (out:[]Element,size:int) {
        arr,_:=json_arr(v)
        out=make([]Element,len(arr),context.temp_allocator)
        for item,i in arr {
            sem,_:=json_get(item,"Semantic")
            index,_:=json_get(item,"Index")
            rows,_:=json_get(item,"Rows")
            integer,_:=json_get(item,"Integer")
            used,_:=json_get(item,"Used")
            out[i]={semantic=json_str(sem),index=json_int(index,0),rows=clamp(json_int(rows,1),1,16),base=size,integer=json_bool(integer),used=json_bool(used)}
            size+=out[i].rows*4
        }
        return
    }
    inputs,_:=json_get(v,"Inputs")
    outputs,_:=json_get(v,"Outputs")
    s.inputs,s.in_size=elements(inputs)
    s.outputs,s.out_size=elements(outputs)
    ubs,_:=json_get(v,"UniformBuffers")
    ub_arr,_:=json_arr(ubs)
    s.buffers=make([]string,len(ub_arr),context.temp_allocator)
    layouts:=make([]string,len(ub_arr),context.temp_allocator)
    for item,i in ub_arr {
        name,_:=json_get(item,"Name")
        layout,_:=json_get(item,"Layout")
        s.buffers[i],layouts[i]=json_str(name),json_str(layout)
    }
    s.registers=make(map[string][]int,allocator=context.temp_allocator)
    s.members=make(map[string]map[int][]string,allocator=context.temp_allocator)
    bindings,_:=json_get(v,"Bindings")
    b_arr,_:=json_arr(bindings)
    binds:=make([dynamic]Bind,context.temp_allocator)
    for item in b_arr {
        kind,_:=json_get(item,"Kind")
        buffer,_:=json_get(item,"Buffer")
        slot,_:=json_get(item,"Slot")
        resource,_:=json_get(item,"Resource")
        name,has_name:=json_get(item,"Name")
        b:=Bind{kind=json_str(kind),buffer=json_str(buffer),name=json_str(name),slot=json_int(slot),resource=json_int(resource)}
        append(&binds,b)
        named:=has_name
        if b.kind=="Constant_Buffer" {
            regs,_:=json_get(item,"Registers")
            r_arr,_:=json_arr(regs)
            list:=make([]int,len(r_arr),context.temp_allocator)
            for r,i in r_arr {list[i]=json_int(r)}
            slice.sort(list)
            s.registers[b.buffer]=list
            members_v,has_members:=json_get(item,"Members")
            named=has_members
            m_arr,_:=json_arr(members_v)
            by_register:=make(map[int][]string,allocator=context.temp_allocator)
            for m in m_arr {
                reg_v,_:=json_get(m,"Register")
                names_v,_:=json_get(m,"Names")
                n_arr,_:=json_arr(names_v)
                names:=make([]string,len(n_arr),context.temp_allocator)
                for n,i in n_arr {names[i]=json_str(n)}
                by_register[json_int(reg_v)]=names
            }
            s.members[b.buffer]=by_register
        }
        if !named&&b.kind!="Sampler" {
            for nb in NAMED_BUFFERS {
                if nb!=b.buffer {continue}
                layout:=""
                for name,i in s.buffers {
                    if name==b.buffer {layout=layouts[i]}
                }
                return s,fmt.tprintf("its shaders read the uniform buffer %s (layout %s) without the names of its members: ue5parse's layout table has no layout of that hash",b.buffer,layout)
            }
        }
        // What the shader reads of an unnamed engine buffer must be of the layout answered here.
        for layout in KNOWN_LAYOUTS {
            if layout[0]!=b.buffer {continue}
            for name,i in s.buffers {
                if name==b.buffer&&layouts[i]!=layout[1] {
                    return s,fmt.tprintf("its shaders read the uniform buffer %s with the layout %s; this importer answers %s",name,layouts[i],layout[1])
                }
            }
        }
    }
    s.binds=binds[:]
    return
}

@(private="file")
bind_find :: proc(s:^Stage,kinds:[]string,slot:int) -> (Bind,bool) {
    for b in s.binds {
        if b.slot!=slot {continue}
        for k in kinds {
            if b.kind==k {return b,true}
        }
    }
    return {},false
}

@(private="file")
note_add :: proc(notes:^[dynamic]string,text:string) {
    for n in notes {
        if n==text {return}
    }
    append(notes,strings.clone(text,context.temp_allocator))
}

// The arguments of the call that opens at text[open], and where it closes.
@(private="file")
call_args :: proc(text:string,open:int) -> (args:[]string,close:int) {
    out:=make([dynamic]string,context.temp_allocator)
    depth,start:=0,open+1
    for i:=open;i<len(text);i+=1 {
        switch text[i] {
        case '(':depth+=1
        case ')':
            depth-=1
            if depth==0 {
                append(&out,strings.trim_space(text[start:i]))
                return out[:],i
            }
        case ',':
            if depth==1 {
                append(&out,strings.trim_space(text[start:i]))
                start=i+1
            }
        }
    }
    return nil,-1
}

@(private="file")
literal :: proc(text:string) -> (int,bool) {
    return strconv.parse_int(strings.trim(text,"()"))
}

// A member's name as program.json gives it, without the components of the row it takes.
@(private="file")
member_split :: proc(name:string) -> (base,swizzle:string) {
    dot:=strings.last_index_byte(name,'.')
    if dot<0||dot<strings.last_index_byte(name,']')||dot==len(name)-1||len(name)-dot-1>4 {return name,""}
    for c in name[dot+1:] {
        if c!='x'&&c!='y'&&c!='z'&&c!='w' {return name,""}
    }
    return name[:dot],name[dot+1:]
}

// What answers a resource of a named buffer, by its name.
@(private="file")
resource_answer :: proc(b:Bind) -> (string,bool) {
    if b.name=="" {return "",false}
    for a in resource_answers {
        if a.name==b.name {return a.value,true}
    }
    return "",false
}

// The function of a program that answers the registers of a named buffer by their members:
// name(e, reg). quiet: a register none of whose members is answered is zero without a note.
@(private="file")
Members_Function :: struct {name:string,answers:[]Member_Answer,quiet:bool}

@(private="file")
members_function :: proc(buffer:string,factory:^Particle_Factory) -> Members_Function {
    switch buffer {
    case "View":return {"dx_view",view_members[:],false}
    case "LocalVF":return {"dx_localvf",localvf_members[:],false}
    case "Primitive":return {"dx_primitive_cb",primitive_members[:],false}
    case TRANSLUCENT_PASS:return {"dx_translucent_pass",translucent_members[:],true}
    }
    if factory!=nil&&buffer==factory.name {return {"dx_factory",particle_members[:],false}}
    return {}
}

// Writes the function that answers the registers of buffer the stages read, each the row its
// members make, and notes the registers none of whose members is answered; nothing where no
// stage reads the buffer.
@(private="file")
members_function_write :: proc(w:^strings.Builder,buffer:string,stages:[]^Stage,factory:^Particle_Factory,notes:^[dynamic]string) {
    f:=members_function(buffer,factory)
    read:=false
    rows:=make(map[int][]string,allocator=context.temp_allocator)
    for stage in stages {
        read||=buffer in stage.registers
        for r,names in stage.members[buffer] {rows[r]=names}
    }
    if !read {return}
    registers:=make([dynamic]int,context.temp_allocator)
    for r in rows {append(&registers,r)}
    slice.sort(registers[:])
    fmt.sbprintfln(w,"float4 %s(inout Dx_Env e, int reg) {{",f.name)
    cases:=strings.builder_make(context.temp_allocator)
    for r in registers {
        whole:=""
        parts:=strings.builder_make(context.temp_allocator)
        answered:=false
        for n in rows[r] {
            base,swizzle:=member_split(n)
            for a in f.answers {
                if a.name!=base {continue}
                answered=true
                if a.value=="" {break}
                if swizzle=="" {whole=a.value} else {fmt.sbprintf(&parts," r.%s = %s;",swizzle,a.value)}
                break
            }
        }
        if !answered&&!f.quiet {
            what:=len(rows[r])>0 ? strings.join(rows[r],", ",context.temp_allocator) : fmt.tprintf("the register %d",r)
            note_add(notes,fmt.tprintf("%s of %s",what,buffer))
        }
        switch {
        case strings.builder_len(parts)>0:
            fmt.sbprintfln(&cases,"    case %d: {{ float4 r = float4(0.0);%s return r; }}",r,strings.to_string(parts))
        case whole!="":
            fmt.sbprintfln(&cases,"    case %d: return %s;",r,whole)
        }
    }
    if strings.builder_len(cases)==0 {
        strings.write_string(w,"    return float4(0.0);\n}\n")
        return
    }
    fmt.sbprintf(w,"    switch (reg) {{\n%s    default: return float4(0.0);\n    }}\n}}\n",strings.to_string(cases))
}

// One function with its dx_* calls as what answers them. feeds is the stage the outputs of
// this one go to (the pixel stage for the vertex function), nil for the last.
@(private="file")
Rewrite :: struct {
    textures:map[int]int,     // of the material: resource -> binding
    notes:^[dynamic]string,
    collections:[]json.Array, // the uniform buffer of each parameter collection, by its number
    factory:^Particle_Factory, // nil for a mesh
    written:bool,              // the registers of the material are constants of the program, not its parameters
}

@(private="file")
stage_rewrite :: proc(w:^strings.Builder,source:string,s:^Stage,feeds:^Stage,is_vertex:bool,rw:^Rewrite) -> (problem:string) {
    textures,notes:=rw.textures,rw.notes
    in_array:=is_vertex ? "vin" : "pin"
    rest:=source
    for {
        at:=strings.index(rest,"dx_")
        if at<0 {strings.write_string(w,rest);break}
        // A name that only ends in dx_ (none today) is not a call.
        if at>0&&(rest[at-1]=='_'||rest[at-1]>='a'&&rest[at-1]<='z'||rest[at-1]>='0'&&rest[at-1]<='9') {
            strings.write_string(w,rest[:at+3])
            rest=rest[at+3:]
            continue
        }
        open:=strings.index_byte(rest[at:],'(')
        if open<0 {strings.write_string(w,rest);break}
        name:=rest[at:at+open]
        strings.write_string(w,rest[:at])
        if name=="dx_pixel"||name=="dx_vertex"||name=="dx_bfe"||name=="dx_sdiv"||name=="dx_srem" {
            strings.write_string(w,name)
            rest=rest[at+open:]
            continue
        }
        args,close:=call_args(rest,at+open)
        if close<0 {return fmt.tprintf("a call of %s that does not close",name)}
        rest=rest[close+1:]
        needs:=1
        switch name {
        case "dx_input","dx_input_i":needs=4
        case "dx_output","dx_output_i":needs=5
        case "dx_cb","dx_cb_i","dx_buffer","dx_buffer_i","dx_raw","dx_raw_i":needs=3
        case "dx_sample","dx_sample_level":needs=6
        case "dx_sample_level3":needs=7
        case "dx_sample_grad":needs=7
        case "dx_load":needs=4
        }
        if len(args)<needs {return fmt.tprintf("a call of %s with %d arguments",name,len(args))}
        switch name {
        case "dx_input","dx_input_i":
            sig,a:=literal(args[1])
            row,b:=literal(args[2])
            col,c:=literal(args[3])
            if !a||!b||!c||sig<0||sig>=len(s.inputs)||row<0||row>=s.inputs[sig].rows||col<0||col>3 {return fmt.tprintf("an input read by a computed index: %s of %s",name,args[1])}
            k:=s.inputs[sig].base+row*4+col
            if name=="dx_input" {fmt.sbprintf(w,"e.%s[%d]",in_array,k)} else {fmt.sbprintf(w,"int(e.%s[%d].v)",in_array,k)}
        case "dx_output","dx_output_i":
            sig,a:=literal(args[1])
            row,b:=literal(args[2])
            col,c:=literal(args[3])
            if !a||!b||!c||sig<0||sig>=len(s.outputs)||row<0||row>=s.outputs[sig].rows||col<0||col>3 {return fmt.tprintf("an output written by a computed index: %s of %s",name,args[1])}
            value:=name=="dx_output" ? args[4] : fmt.tprintf("d_c(float(%s))",args[4])
            if feeds==nil {
                fmt.sbprintf(w,"e.pout[%d]=%s",s.outputs[sig].base+row*4+col,value)
            } else {
                to:=-1
                for e,i in feeds.inputs {
                    if e.semantic==s.outputs[sig].semantic&&e.index==s.outputs[sig].index {to=i}
                }
                if to<0||row>=feeds.inputs[to].rows {return fmt.tprintf("the vertex shader writes %s%d, which the pixel shader does not read",s.outputs[sig].semantic,s.outputs[sig].index)}
                fmt.sbprintf(w,"e.pin[%d]=%s",feeds.inputs[to].base+row*4+col,value)
            }
        case "dx_cb","dx_cb_i":
            slot,_:=literal(args[1])
            buffer:=slot>=0&&slot<len(s.buffers) ? s.buffers[slot] : ""
            integer:=name=="dx_cb_i"
            switch buffer {
            case "Material":
                reg,is_literal:=literal(args[2])
                if !is_literal {return "a register of the material's uniform buffer read by a computed index"}
                fmt.sbprintf(w,rw.written ? (integer ? "asint(DX_M%d)" : "DX_M%d") : (integer ? "asint(e.p.m%d)" : "e.p.m%d"),reg)
            case "View","LocalVF","Primitive",TRANSLUCENT_PASS:
                fmt.sbprintf(w,integer ? "asint(%s(e,%s))" : "%s(e,%s)",members_function(buffer,rw.factory).name,args[2])
            case "Scene":
                // Of the scene only how instances index their data is read: one primitive, at zero.
                strings.write_string(w,integer ? "int4(0)" : "float4(0.0)")
            case TRANSLUCENT_SELF_SHADOW:
                strings.write_string(w,integer ? "int4(0)" : "float4(0.0)")
            case:
                switch {
                case strings.has_prefix(buffer,"MaterialCollection"):
                    // A parameter collection: its values are the same for every material.
                    number,_:=strconv.parse_int(buffer[len("MaterialCollection"):])
                    reg,is_literal:=literal(args[2])
                    if !is_literal||number<0||number>=len(rw.collections)||reg<0||reg>=len(rw.collections[number]) {
                        note_add(notes,fmt.tprintf("the register %s of the parameter collection %s",args[2],buffer))
                        strings.write_string(w,integer ? "int4(0)" : "float4(0.0)")
                    } else {
                        row,_:=json_arr(rw.collections[number][reg])
                        value:[4]f32
                        for c in 0..<min(len(row),4) {value[c],_=json_f32(row[c])}
                        text:=fmt.tprintf("float4(%s, %s, %s, %s)",slang_float(value[0]),slang_float(value[1]),slang_float(value[2]),slang_float(value[3]))
                        fmt.sbprintf(w,integer ? "asint(%s)" : "%s",text)
                    }
                case rw.factory!=nil&&buffer==rw.factory.name:
                    fmt.sbprintf(w,integer ? "asint(%s(e,%s))" : "%s(e,%s)",members_function(buffer,rw.factory).name,args[2])
                case:
                    note_add(notes,fmt.tprintf("the uniform buffer %s",buffer))
                    strings.write_string(w,integer ? "int4(0)" : "float4(0.0)")
                }
            }
        case "dx_sample","dx_sample_level","dx_sample_level3","dx_sample_grad","dx_load":
            slot,_:=literal(args[1])
            b,_:=bind_find(s,{"Texture"},slot)
            k,bound:=textures[b.resource]
            if answer,named:=resource_answer(b);named&&!strings.contains(answer,"%s") {
                strings.write_string(w,answer)
                continue
            }
            if b.buffer==TRANSLUCENT_SELF_SHADOW {
                strings.write_string(w,"float4(0.0)")
                continue
            }
            if b.buffer!="Material"||!bound {
                note_add(notes,fmt.tprintf("the texture %s of %s",b.name!="" ? b.name : fmt.tprintf("%d",b.resource),b.buffer!="" ? b.buffer : "no uniform buffer"))
                strings.write_string(w,"float4(0.0)")
                continue
            }
            switch name {
            case "dx_sample_level3":
                // A volume texture of the material: its textures are images.
                note_add(notes,fmt.tprintf("the volume texture %d of the material",b.resource))
                strings.write_string(w,"float4(0.0)")
            case "dx_sample":fmt.sbprintf(w,"dx_tex_sample(e.p.t%d,%s,%s,%s)",k,args[3],args[4],args[5])
            case "dx_sample_level":fmt.sbprintf(w,"dx_tex_level(e.p.t%d,%s,%s,%s)",k,args[3],args[4],args[5])
            case "dx_sample_grad":fmt.sbprintf(w,"dx_tex_grad(e.p.t%d,%s,%s,%s,%s)",k,args[3],args[4],args[5],args[6])
            case "dx_load":fmt.sbprintf(w,"dx_tex_load(e.p.t%d,%s,%s)",k,args[2],args[3])
            }
        case "dx_raw","dx_raw_i":
            slot,_:=literal(args[1])
            b,_:=bind_find(s,{"Raw_Buffer"},slot)
            integer:=name=="dx_raw_i"
            answer,named:=resource_answer(b)
            switch {
            case named:
                fmt.sbprintf(w,integer ? "asint(%s)" : "%s",fmt.tprintf(answer,args[2]) if strings.contains(answer,"%s") else answer)
            case b.buffer=="Scene"&&b.resource==SCENE_PRIMITIVE_DATA:
                fmt.sbprintf(w,integer ? "asint(dx_primitive(e,%s))" : "dx_primitive(e,%s)",args[2])
            case b.buffer=="Scene"&&(b.resource==SCENE_INSTANCE_DATA||b.resource==SCENE_INSTANCE_PAYLOAD):
                strings.write_string(w,integer ? "int4(0)" : "float4(0.0)")
            case:
                note_add(notes,fmt.tprintf("the buffer %s of %s",b.name!="" ? b.name : fmt.tprintf("%d",b.resource),b.buffer))
                strings.write_string(w,integer ? "int4(0)" : "float4(0.0)")
            }
        case "dx_buffer","dx_buffer_i":
            slot,_:=literal(args[1])
            b,_:=bind_find(s,{"Buffer"},slot)
            if name=="dx_buffer_i" {
                note_add(notes,fmt.tprintf("the integer buffer %d of %s",b.resource,b.buffer))
                strings.write_string(w,"int4(0)")
                continue
            }
            fetch:=""
            if answer,named:=resource_answer(b);named&&strings.has_prefix(answer,"dx_fetch_") {
                fetch=fmt.tprintf(answer,args[2])
            } else if b.buffer==SKIN_PASS_THROUGH {
                // Positions now and before, then tangents at rest and now.
                switch b.resource {
                case 0,1:fetch=fmt.tprintf("dx_fetch_position(e,%s)",args[2])
                case 2,3:fetch=fmt.tprintf("dx_fetch_tangent(e,%s)",args[2])
                }
            }
            if fetch=="" {
                note_add(notes,fmt.tprintf("the vertex stream %s of %s",b.name!="" ? b.name : fmt.tprintf("%d",b.resource),b.buffer))
                strings.write_string(w,"(D4)0")
            } else {
                strings.write_string(w,fetch)
            }
        case "dx_discard":
            strings.write_string(w,"e.discarded=true")
        case:
            return fmt.tprintf("the call %s has no answer here",name)
        }
    }
    return ""
}

@(private="file")
slang_float :: proc(v:f32) -> string {
    text:=fmt.tprintf("%.9g",v)
    if strings.contains_any(text,"nNiI") {return "0.0"}
    if !strings.contains_any(text,".e") {text=fmt.tprintf("%s.0",text)}
    return text
}

// The values with derivatives and the integer operations every translated shader reads
// (dxil.translate): a program that runs one defines its dx_* functions after them.
DX_DUAL_PRELUDE :: `
// A value and how it changes to the next pixel along x and along y.
struct D { float v; float2 d; };
struct D4 { D x; D y; D z; D w; };
D d_c(float v) { D r; r.v = v; r.d = float2(0.0); return r; }
D d_make(float v, float dx, float dy) { D r; r.v = v; r.d = float2(dx, dy); return r; }
D d_add(D a, D b) { D r; r.v = a.v + b.v; r.d = a.d + b.d; return r; }
D d_sub(D a, D b) { D r; r.v = a.v - b.v; r.d = a.d - b.d; return r; }
D d_mul(D a, D b) { D r; r.v = a.v * b.v; r.d = a.d * b.v + b.d * a.v; return r; }
D d_div(D a, D b) { D r; r.v = a.v / b.v; r.d = (a.d * b.v - b.d * a.v) / (b.v * b.v); return r; }
D d_rem(D a, D b) { D r; r.v = fmod(a.v, b.v); r.d = a.d - b.d * trunc(a.v / b.v); return r; }
D d_sel(bool c, D a, D b) { if (c) return a; return b; }
D d_abs(D a) { D r; r.v = abs(a.v); r.d = a.v < 0.0 ? -a.d : a.d; return r; }
D d_saturate(D a) { D r; r.v = saturate(a.v); r.d = (a.v > 0.0 && a.v < 1.0) ? a.d : float2(0.0); return r; }
D d_cos(D a) { D r; r.v = cos(a.v); r.d = -sin(a.v) * a.d; return r; }
D d_sin(D a) { D r; r.v = sin(a.v); r.d = cos(a.v) * a.d; return r; }
D d_tan(D a) { D r; r.v = tan(a.v); float c = cos(a.v); r.d = a.d / (c * c); return r; }
D d_acos(D a) { D r; r.v = acos(a.v); r.d = -a.d / sqrt(max(1.0 - a.v * a.v, 1e-12)); return r; }
D d_asin(D a) { D r; r.v = asin(a.v); r.d = a.d / sqrt(max(1.0 - a.v * a.v, 1e-12)); return r; }
D d_atan(D a) { D r; r.v = atan(a.v); r.d = a.d / (1.0 + a.v * a.v); return r; }
D d_cosh(D a) { D r; r.v = cosh(a.v); r.d = sinh(a.v) * a.d; return r; }
D d_sinh(D a) { D r; r.v = sinh(a.v); r.d = cosh(a.v) * a.d; return r; }
D d_tanh(D a) { D r; r.v = tanh(a.v); r.d = (1.0 - r.v * r.v) * a.d; return r; }
// DXIL's Exp and Log are of base two.
D d_exp(D a) { D r; r.v = exp2(a.v); r.d = 0.69314718 * r.v * a.d; return r; }
D d_log(D a) { D r; r.v = log2(a.v); r.d = a.d / (a.v * 0.69314718); return r; }
D d_frac(D a) { D r; r.v = frac(a.v); r.d = a.d; return r; }
D d_sqrt(D a) { D r; r.v = sqrt(a.v); r.d = a.d * (0.5 / max(r.v, 1e-12)); return r; }
D d_rsqrt(D a) { D r; r.v = rsqrt(a.v); r.d = a.d * (-0.5 * r.v / max(a.v, 1e-12)); return r; }
D d_round(D a) { return d_c(round(a.v)); }
D d_floor(D a) { return d_c(floor(a.v)); }
D d_ceil(D a) { return d_c(ceil(a.v)); }
D d_trunc(D a) { return d_c(trunc(a.v)); }
D d_max(D a, D b) { if (a.v >= b.v) return a; return b; }
D d_min(D a, D b) { if (a.v <= b.v) return a; return b; }
D4 d4_c(float4 v) { D4 r; r.x = d_c(v.x); r.y = d_c(v.y); r.z = d_c(v.z); r.w = d_c(v.w); return r; }
int dx_bfe(bool is_signed, int width, int offset, int value) {
    int w = width & 31;
    int o = offset & 31;
    if (w == 0) return 0;
    if (w + o < 32) {
        int up = value << (32 - w - o);
        if (is_signed) return up >> (32 - w);
        return int(uint(up) >> uint(32 - w));
    }
    if (is_signed) return value >> o;
    return int(uint(value) >> uint(o));
}
int dx_sdiv(int a, int b) { return b == 0 ? 0 : a / b; }
int dx_srem(int a, int b) { return b == 0 ? 0 : a % b; }

`

// What every program starts with, inside its namespace after struct Parameters and the sizes
// of the arrays of Dx_Env. Lengths are Unreal's (cm) and axes Unreal's (x forward, y right, z
// up), so the functions read what they were compiled against; dx_to_unreal and dx_to_mirai
// turn directions, and a length takes 100.
@(private="file")
PROGRAM_PRELUDE :: DX_DUAL_PRELUDE + `
float3 dx_to_unreal(float3 v) { return float3(-v.z, v.x, v.y); }
float3 dx_to_mirai(float3 v) { return float3(v.y, v.z, -v.x); }

// What the functions read and write, with the surface as Unreal has it.
struct Dx_Env {
    Parameters p;
    float time;
    float2 pixel;        // the point in the image, pixels
    float2 image;        // the image, pixels
    float depth;         // of the point along the view
    float3 position;     // of the point in the world, from the origin of the render
    float3 position_dx;
    float3 position_dy;
    float3 normal;       // of the mesh at the point, in the world
    float3 tangent;
    float side;          // of the bitangent: cross(normal, tangent) times it
    float3 axis_x;       // the object's axes in the world, as long as its scale
    float3 axis_y;
    float3 axis_z;
    float3 origin;       // the object's pivot
    float3 center;       // of its bounds, and their radius
    float radius;
    float3 low;          // the corners of the bounds of its mesh in its own space
    float3 high;
    D local[3];          // the point in the object's own space
    float3 local_normal;
    float3 local_tangent;
    D uv[4];             // the first two texture coordinates of the mesh
    float4 color;        // of the mesh at the point, or of the particle that draws it
    float scene_depth;   // of what is drawn behind the point, along the view
    float4 particle_color; // of the particle that draws the point, at its age
    float particle_life;   // the share of its life that particle lived
    float3 eye;            // unit, from the point toward the eye
    float3 camera;         // eye position in Unreal cm: position + eye * eye_distance
    float4 particle_data[4]; // what the particle gives its material, and which of them (bit i)
    uint particle_given;
    float particle_random;
    float particle_radius;
    float sky;             // the even light of the sky, a share of white: 1, or 0 to see what the surface shows unlit
    float4 cpd[2];         // Unreal CustomPrimitiveData[0..1] (primitive rows 35..36)
    bool discarded;
    D vin[DX_VERTEX_INPUTS];
    D pin[DX_PIXEL_INPUTS];
    D pout[DX_PIXEL_OUTPUTS];
};

void dx_env_fill(inout Dx_Env e, Mirai_Surface_Context ctx) {
    e.time = ctx.time;
    e.image = ctx.screen_size;
    e.pixel = ctx.screen * ctx.screen_size;
    e.depth = ctx.depth * 100.0;
    e.position = dx_to_unreal(ctx.world_position) * 100.0;
    e.position_dx = dx_to_unreal(ctx.position_dx) * 100.0;
    e.position_dy = dx_to_unreal(ctx.position_dy) * 100.0;
    e.normal = dx_to_unreal(ctx.vertex_normal);
    e.tangent = dx_to_unreal(ctx.tangent.xyz);
    e.side = ctx.tangent.w < 0.0 ? -1.0 : 1.0;
    // Unreal's own x is Mirai's -z, its y Mirai's x, its z Mirai's y.
    e.axis_x = -dx_to_unreal(ctx.object_z);
    e.axis_y = dx_to_unreal(ctx.object_x);
    e.axis_z = dx_to_unreal(ctx.object_y);
    e.origin = dx_to_unreal(ctx.object_position) * 100.0;
    e.center = dx_to_unreal(ctx.object_center) * 100.0;
    e.radius = ctx.object_radius * 100.0;
    e.low = float3(-ctx.object_high.z, ctx.object_low.x, ctx.object_low.y) * 100.0;
    e.high = float3(-ctx.object_low.z, ctx.object_high.x, ctx.object_high.y) * 100.0;
    float3 scale2 = max(float3(dot(e.axis_x, e.axis_x), dot(e.axis_y, e.axis_y), dot(e.axis_z, e.axis_z)), float3(1e-30));
    float3 from = e.position - e.origin;
    float3 at = float3(dot(from, e.axis_x), dot(from, e.axis_y), dot(from, e.axis_z)) / scale2;
    float3 at_dx = float3(dot(e.position_dx, e.axis_x), dot(e.position_dx, e.axis_y), dot(e.position_dx, e.axis_z)) / scale2;
    float3 at_dy = float3(dot(e.position_dy, e.axis_x), dot(e.position_dy, e.axis_y), dot(e.position_dy, e.axis_z)) / scale2;
    e.local[0] = d_make(at.x, at_dx.x, at_dy.x);
    e.local[1] = d_make(at.y, at_dx.y, at_dy.y);
    e.local[2] = d_make(at.z, at_dx.z, at_dy.z);
    float3 n = float3(dot(e.normal, e.axis_x), dot(e.normal, e.axis_y), dot(e.normal, e.axis_z));
    e.local_normal = n / max(length(n), 1e-30);
    float3 t = float3(dot(e.tangent, e.axis_x), dot(e.tangent, e.axis_y), dot(e.tangent, e.axis_z)) / scale2;
    e.local_tangent = t / max(length(t), 1e-30);
    Mirai_Dual2 uv0 = mirai_uv0(ctx);
    Mirai_Dual2 uv1 = mirai_uv1(ctx);
    e.uv[0] = d_make(uv0.value.x, uv0.dx.x, uv0.dy.x);
    e.uv[1] = d_make(uv0.value.y, uv0.dx.y, uv0.dy.y);
    e.uv[2] = d_make(uv1.value.x, uv1.dx.x, uv1.dy.x);
    e.uv[3] = d_make(uv1.value.y, uv1.dx.y, uv1.dy.y);
    e.color = ctx.vertex_color;
    e.particle_color = ctx.particle_color;
    e.particle_life = ctx.particle_life;
    e.eye = dx_to_unreal(ctx.view_direction);
    e.camera = e.position + e.eye * (ctx.eye_distance * 100.0);
    e.scene_depth = ctx.scene_depth * 100.0;
    for (int i = 0; i < 4; i++) e.particle_data[i] = ctx.particle_data[i];
    e.particle_given = ctx.particle_given;
    e.particle_random = ctx.particle_random;
    e.particle_radius = ctx.particle_radius * 100.0;
    e.sky = 1.0;
    e.cpd[0] = float4(0.0);
    e.cpd[1] = float4(0.0);
    e.discarded = false;
    for (int i = 0; i < DX_VERTEX_INPUTS; i++) e.vin[i] = d_c(0.0);
    for (int i = 0; i < DX_PIXEL_INPUTS; i++) e.pin[i] = d_c(0.0);
    for (int i = 0; i < DX_PIXEL_OUTPUTS; i++) e.pout[i] = d_c(0.0);
}

// The light of the sky as spherical harmonics, by row: even, white times e.sky.
float4 dx_sky(inout Dx_Env e, int row) { return row >= 0 && row < 3 ? float4(0.0, 0.0, 0.0, e.sky) : float4(0.0); }

// The rows of the primitive the point is of, as the scene's primitive buffer has them.
float4 dx_primitive(inout Dx_Env e, int row) {
    float3 scale = float3(length(e.axis_x), length(e.axis_y), length(e.axis_z));
    float3 inverse = 1.0 / max(scale, float3(1e-30));
    float3 extent = 0.5 * (e.high - e.low) * scale;
    switch (row) {
    case 2: case 8: return float4(e.axis_x.x, e.axis_y.x, e.axis_z.x, e.origin.x);       // LocalToWorld, by column
    case 3: case 9: return float4(e.axis_x.y, e.axis_y.y, e.axis_z.y, e.origin.y);
    case 4: case 10: return float4(e.axis_x.z, e.axis_y.z, e.axis_z.z, e.origin.z);
    case 5: case 11: return float4(e.axis_x * inverse.x * inverse.x, -dot(e.origin, e.axis_x) * inverse.x * inverse.x); // WorldToLocal
    case 6: case 12: return float4(e.axis_y * inverse.y * inverse.y, -dot(e.origin, e.axis_y) * inverse.y * inverse.y);
    case 7: case 13: return float4(e.axis_z * inverse.z * inverse.z, -dot(e.origin, e.axis_z) * inverse.z * inverse.z);
    case 14: return float4(1.0, 0.0, 0.0, 0.0);                                         // WorldToPreviousWorld
    case 15: return float4(0.0, 1.0, 0.0, 0.0);
    case 16: return float4(0.0, 0.0, 1.0, 0.0);
    case 17: return float4(inverse, extent.x);                                          // InvNonUniformScale, ObjectBoundsX
    case 18: return float4(0.0, 0.0, 0.0, e.radius);                                    // ObjectWorldPosition high, ObjectRadius
    case 19: return float4(e.center, 0.0);                                              // ObjectWorldPosition low
    case 21: return float4(e.origin, 0.0);                                              // ActorWorldPosition low
    case 22: return float4(e.axis_z * inverse.z, 0.0);                                  // ObjectOrientation
    case 23: return float4(scale, max(scale.x, max(scale.y, scale.z)));                 // NonUniformScale
    case 24: case 26: return float4(e.low, row == 26 ? extent.y : 0.0);                 // local bounds low, ObjectBoundsY
    case 25: case 27: return float4(e.high, row == 27 ? extent.z : 0.0);                // local bounds high, ObjectBoundsZ
    case 28: return float4(0.5 * (e.low + e.high), 0.0);                                // InstanceLocalBoundsCenter
    case 29: return float4(0.5 * (e.high - e.low), 0.0);                                // InstanceLocalBoundsExtent
    case 35: return e.cpd[0];                                                           // CustomPrimitiveData[0]
    case 36: return e.cpd[1];                                                           // CustomPrimitiveData[1]
    default: return float4(0.0);                                                        // flags, ids and remaining custom data: none
    }
}

// Which components of the four dynamic parameters the emitter of the particle gives: four bits each.
int dx_particle_mask(inout Dx_Env e) {
    int mask = 0;
    for (int i = 0; i < 4; i++) if ((e.particle_given >> uint(i) & 1u) != 0u) mask |= 15 << (4 * i);
    return mask;
}
// The i-th dynamic parameter of the particle: all ones where its emitter gives none.
float4 dx_particle_dynamic(inout Dx_Env e, int i) {
    return (e.particle_given >> uint(i) & 1u) != 0u ? e.particle_data[i] : float4(1.0);
}
// Its vertex streams, as the vertex function indexes them for vertex zero.
D4 dx_fetch_uv(inout Dx_Env e, int index) {
    D4 r = (D4)0;
    if (index <= 0) { r.x = e.uv[0]; r.y = e.uv[1]; } else { r.x = e.uv[2]; r.y = e.uv[3]; }
    return r;
}
D4 dx_fetch_position(inout Dx_Env e, int index) {
    D4 r = (D4)0;
    r.x = e.local[clamp(index, 0, 2)];
    return r;
}
D4 dx_fetch_tangent(inout Dx_Env e, int index) {
    if ((index & 1) == 0) return d4_c(float4(e.local_tangent, 0.0));
    return d4_c(float4(e.local_normal, e.side));
}
D4 dx_fetch_color(inout Dx_Env e, int index) { return d4_c(e.color.bgra); }

float4 dx_tex_sample(uint texture, D u, D v, float bias) {
    if (texture == 0xffffffffu) return float4(0.0);
    float s = exp2(bias);
    return mirai_sample_texture_grad(texture, float2(u.v, v.v), float2(u.d.x, v.d.x) * s, float2(u.d.y, v.d.y) * s);
}
float4 dx_tex_level(uint texture, D u, D v, float level) {
    if (texture == 0xffffffffu) return float4(0.0);
    return mirai_sample_texture_level(texture, float2(u.v, v.v), level);
}
float4 dx_tex_grad(uint texture, D u, D v, float2 dx, float2 dy) {
    if (texture == 0xffffffffu) return float4(0.0);
    return mirai_sample_texture_grad(texture, float2(u.v, v.v), dx, dy);
}
float4 dx_tex_load(uint texture, int x, int y) {
    if (texture == 0xffffffffu) return float4(0.0);
    return mirai_load_texture(texture, int2(x, y));
}
`

// The program of the material `ue5parse shader --program` wrote: description is its
// program.json, pixel and vertex the two functions beside it. The detail of an error lives
// in the temporary allocator.
cooked_shader_program :: proc(description,pixel,vertex:string,allocator:=context.allocator) -> (p:Cooked_Shader_Program,err:Maybe(Error)) {
    root,perr:=parse_json(description,context.temp_allocator)
    if e,bad:=perr.?;bad {return {},e}
    hash_v,_:=json_get(root,"CodeHash")
    hash:=json_str(hash_v)
    if len(hash)==0 {return {},Error{"program","the description has no CodeHash: is it the program.json of ue5parse shader --program?"}}
    for ch in hash {
        if !(ch>='0'&&ch<='9'||ch>='a'&&ch<='f') {return {},Error{"program","CodeHash is not a hash"}}
    }
    pixel_v,_:=json_get(root,"Pixel")
    vertex_v,_:=json_get(root,"Vertex")
    ps,ps_problem:=stage_parse(pixel_v)
    if ps_problem!="" {return {},Error{"program",ps_problem}}
    vs,vs_problem:=stage_parse(vertex_v)
    if vs_problem!="" {return {},Error{"program",vs_problem}}
    if ps.in_size==0||ps.out_size==0 {return {},Error{"program","the pixel shader has no inputs or no outputs"}}

    factory_v,_:=json_get(root,"VertexFactory")
    factory_name:=json_str(factory_v)
    for ch in factory_name {
        if !(ch>='0'&&ch<='9'||ch>='a'&&ch<='z'||ch>='A'&&ch<='Z') {return {},Error{"program","VertexFactory is not a name"}}
    }
    if factory_name=="" {return {},Error{"program","the description names no VertexFactory: is it written by ue5parse shader --program?"}}
    factories:=PARTICLE_FACTORIES
    factory:^Particle_Factory
    for &f in factories {
        if f.name==factory_name {factory=&f}
    }
    // The vertex function of a mesh runs at the pixel; that of particles is not run at all,
    // and what it reads asks for nothing.
    stages:=make([dynamic]^Stage,context.temp_allocator)
    append(&stages,&ps)
    if factory==nil {append(&stages,&vs)}

    // The parameters: the textures of the material's uniform buffer the shaders sample, then
    // the registers they read.
    params,_:=json_get(root,"Parameters")
    evaluated,_:=json_get(params,"Evaluated")
    ub_v,_:=json_get(evaluated,"UniformBuffer")
    ub,_:=json_arr(ub_v)
    tb_v,_:=json_get(evaluated,"TextureBindings")
    tb,_:=json_arr(tb_v)
    // A texture is the resource before its sampler: resource 2i is the i-th binding.
    textures:=make(map[int]int,allocator=context.temp_allocator) // resource -> binding
    slots:=make([dynamic]int,context.temp_allocator)
    for stage in stages {
        for b in stage.binds {
            if b.kind!="Texture"||b.buffer!="Material"||b.resource<0||b.resource%2!=0||b.resource/2>=len(tb) {continue}
            textures[b.resource]=b.resource/2
            if !slice.contains(slots[:],b.resource/2) {append(&slots,b.resource/2)}
        }
    }
    slice.sort(slots[:])
    registers:=make([dynamic]int,context.temp_allocator)
    for stage in stages {
        for r in stage.registers["Material"] {
            if r>=0&&!slice.contains(registers[:],r) {append(&registers,r)}
        }
    }
    slice.sort(registers[:])
    // Registers that do not fit the parameters of a program are written into it as the values
    // the material has: the program is then of that material alone, and its name says so.
    bytes:=(len(slots)*4+15)/16*16+len(registers)*16
    written:=len(slots)+len(registers)>PROGRAM_MAX_FIELDS||bytes>PROGRAM_MAX_BYTES
    if len(slots)>PROGRAM_MAX_FIELDS {
        return {},Error{"program",fmt.tprintf("its shaders sample %d textures of the material: more than a program's parameters hold (%d fields)",len(slots),PROGRAM_MAX_FIELDS)}
    }
    reads_primitive:=false
    for stage in stages {
        for b in stage.binds {
            if b.kind=="Raw_Buffer"&&b.buffer=="Scene"&&b.resource==SCENE_PRIMITIVE_DATA {reads_primitive=true}
        }
    }
    param_fields:=len(slots)+(written ? 0 : len(registers))
    param_bytes:=(len(slots)*4+15)/16*16+(written ? 0 : len(registers))*16
    has_cpd:=reads_primitive && param_fields+2<=PROGRAM_MAX_FIELDS && param_bytes+32<=PROGRAM_MAX_BYTES
    register_value :: proc(ub:json.Array,r:int) -> (value:[4]f32) {
        if r<len(ub) {
            row,_:=json_arr(ub[r])
            for c in 0..<min(len(row),4) {value[c],_=json_f32(row[c])}
        }
        return
    }

    notes:=make([dynamic]string,context.temp_allocator)
    limits:=make([dynamic]string,context.temp_allocator)
    rw:=Rewrite{textures=textures,notes=&notes,factory=factory,written=written}
    collections_v,_:=json_get(root,"Collections")
    collection_list,_:=json_arr(collections_v)
    rw.collections=make([]json.Array,len(collection_list),context.temp_allocator)
    for item,i in collection_list {
        buffer,_:=json_get(item,"UniformBuffer")
        rw.collections[i],_=json_arr(buffer)
    }
    blend_v,_:=json_get(params,"BlendMode")
    blend:=json_str(blend_v)
    name:=fmt.tprintf("Unreal_%s_%s",hash,factory_name)
    if written {
        values:=make([dynamic]f32,context.temp_allocator)
        for r in registers {
            value:=register_value(ub,r)
            append(&values,..value[:])
        }
        name=fmt.tprintf("%s_%08x",name,core_hash.fnv32a(slice.to_bytes(values[:])))
    }
    w:=strings.builder_make(allocator)
    fmt.sbprintfln(&w,"//! mirai surface %s",name)
    for k in slots {fmt.sbprintfln(&w,"//! parameter t%d {{\"kind\":\"texture\"}}",k)}
    if !written {
        for r in registers {fmt.sbprintfln(&w,"//! parameter m%d {{\"default\":[0.0,0.0,0.0,0.0],\"min\":-1000000.0,\"max\":1000000.0}}",r)}
    }
    if has_cpd {
        strings.write_string(&w,"//! parameter cpd0 {\"default\":[0.0,0.0,0.0,0.0],\"min\":-1000000.0,\"max\":1000000.0}\n")
        strings.write_string(&w,"//! parameter cpd1 {\"default\":[0.0,0.0,0.0,0.0],\"min\":-1000000.0,\"max\":1000000.0}\n")
    }
    strings.write_string(&w,"// The compiled shaders of an Unreal material as one surface program: generated, not written.\n")
    fmt.sbprintfln(&w,"namespace %s {{",name)
    strings.write_string(&w,"struct Parameters {\n")
    for k in slots {fmt.sbprintfln(&w,"    uint t%d;",k)}
    if !written {
        for r in registers {fmt.sbprintfln(&w,"    float4 m%d;",r)}
    }
    if has_cpd {
        strings.write_string(&w,"    float4 cpd0;\n    float4 cpd1;\n")
    }
    if param_fields==0&&!has_cpd {strings.write_string(&w,"    float unused;\n")}
    strings.write_string(&w,"};\n")
    if written {
        for r in registers {
            value:=register_value(ub,r)
            fmt.sbprintfln(&w,"static const float4 DX_M%d = float4(%s, %s, %s, %s);",r,slang_float(value[0]),slang_float(value[1]),slang_float(value[2]),slang_float(value[3]))
        }
    }
    fmt.sbprintfln(&w,"static const int DX_VERTEX_INPUTS = %d;",max(vs.in_size,1))
    fmt.sbprintfln(&w,"static const int DX_PIXEL_INPUTS = %d;",ps.in_size)
    fmt.sbprintfln(&w,"static const int DX_PIXEL_OUTPUTS = %d;",ps.out_size)
    strings.write_string(&w,PROGRAM_PRELUDE)
    for buffer in ([]string{"View","LocalVF","Primitive",TRANSLUCENT_PASS}) {members_function_write(&w,buffer,stages[:],factory,&notes)}
    if factory!=nil {members_function_write(&w,factory.name,stages[:],factory,&notes)}
    // The vertex function of a mesh runs at the pixel; that of particles is not run at all.
    if rw.factory==nil {
        if problem:=stage_rewrite(&w,vertex,&vs,&ps,true,&rw);problem!="" {
            strings.builder_destroy(&w)
            return {},Error{"program",problem}
        }
    }
    if problem:=stage_rewrite(&w,pixel,&ps,nil,false,&rw);problem!="" {
        strings.builder_destroy(&w)
        return {},Error{"program",problem}
    }

    // What the mesh gives each stage, by semantic.
    strings.write_string(&w,"Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {\n    Dx_Env e;\n    e.p = p;\n    dx_env_fill(e, ctx);\n")
    if has_cpd {
        strings.write_string(&w,"    e.cpd[0] = p.cpd0;\n    e.cpd[1] = p.cpd1;\n")
    }
    set :: proc(w:^strings.Builder,array:string,at:int,value:string) {
        fmt.sbprintfln(w,"    e.%s[%d] = %s;",array,at,value)
    }
    if rw.factory==nil {
        for in_ in vs.inputs {
            if !in_.used {continue}
            switch {
            case in_.semantic=="ATTRIBUTE"&&in_.index==0:
                for i in 0..<3 {set(&w,"vin",in_.base+i,fmt.tprintf("e.local[%d]",i))}
                set(&w,"vin",in_.base+3,"d_c(1.0)")
            case in_.semantic=="ATTRIBUTE"&&in_.index==1:
                for i in 0..<3 {set(&w,"vin",in_.base+i,fmt.tprintf("d_c(e.local_tangent[%d])",i))}
            case in_.semantic=="ATTRIBUTE"&&in_.index==2:
                for i in 0..<3 {set(&w,"vin",in_.base+i,fmt.tprintf("d_c(e.local_normal[%d])",i))}
                set(&w,"vin",in_.base+3,"d_c(e.side)")
            case in_.semantic=="ATTRIBUTE"&&in_.index==3:
                for i in 0..<4 {set(&w,"vin",in_.base+i,fmt.tprintf("d_c(e.color.bgra[%d])",i))}
            case strings.has_prefix(in_.semantic,"SV_"):
                // vertex and instance zero
            case:
                note_add(&notes,fmt.tprintf("the vertex input %s%d",in_.semantic,in_.index))
            }
        }
        strings.write_string(&w,"    dx_vertex(e);\n")
    }
    for in_ in ps.inputs {
        if !in_.used {continue}
        from_vertex:=false
        for o in vs.outputs {from_vertex||=rw.factory==nil&&o.used&&o.semantic==in_.semantic&&o.index==in_.index}
        if from_vertex {continue}
        if f:=rw.factory;f!=nil {
            // What the particle gives: its colour, the texture coordinates of what draws it and its dynamic parameters.
            is :: proc(e:Element,i:Interpolant,offset:=0) -> bool {return i.semantic!=""&&e.semantic==i.semantic&&e.index==i.index+offset}
            answered:=true
            switch {
            case is(in_,f.color):
                for i in 0..<4 {set(&w,"pin",in_.base+i,fmt.tprintf("d_c(e.particle_color[%d])",i))}
            case is(in_,f.texcoords):
                for row in 0..<in_.rows {
                    for i in 0..<4 {set(&w,"pin",in_.base+row*4+i,row==0 ? fmt.tprintf("e.uv[%d]",i) : "d_c(0.0)")}
                }
            case is(in_,f.vertex_color):
                for i in 0..<4 {set(&w,"pin",in_.base+i,fmt.tprintf("d_c(e.color[%d])",i))}
            case in_.semantic=="PARTICLE_RANDOM":
                set(&w,"pin",in_.base,"d_c(e.particle_random)")
            case in_.semantic=="PARTICLE_SUBUVS":
                for i in 0..<4 {set(&w,"pin",in_.base+i,fmt.tprintf("e.uv[%d]",i%2))}
            case in_.semantic=="PARTICLE_POSITION":
                for i in 0..<3 {set(&w,"pin",in_.base+i,fmt.tprintf("d_c(e.position[%d])",i))}
                set(&w,"pin",in_.base+3,"d_c(e.particle_radius)")
                note_add(&limits,"the centre of the particle: the point drawn")
            case in_.semantic=="PARTICLE_VELOCITY":
                set(&w,"pin",in_.base+2,"d_c(1.0)")
                note_add(&limits,"the velocity of the particle: none")
            case in_.semantic=="PARTICLE_TIME":
                set(&w,"pin",in_.base,"d_c(e.particle_life)")
            case in_.semantic=="PARTICLE_LIGHTING_OFFSET":
                // no offset
            case:
                answered=false
                for n in 0..<4 {
                    if is(in_,f.parameter,n) {
                        for i in 0..<4 {set(&w,"pin",in_.base+i,fmt.tprintf("d_c(dx_particle_dynamic(e, %d)[%d])",n,i))}
                        answered=true
                    }
                }
            }
            if answered {continue}
        }
        switch {
        case in_.semantic=="TEXCOORD10_centroid"||in_.semantic=="TEXCOORD10"||in_.semantic=="TEXCOORD"&&in_.index==10:
            for i in 0..<3 {set(&w,"pin",in_.base+i,fmt.tprintf("d_c(e.tangent[%d])",i))}
        case in_.semantic=="TEXCOORD11_centroid"||in_.semantic=="TEXCOORD11"||in_.semantic=="TEXCOORD"&&in_.index==11:
            for i in 0..<3 {set(&w,"pin",in_.base+i,fmt.tprintf("d_c(e.normal[%d])",i))}
            set(&w,"pin",in_.base+3,"d_c(e.side)")
        case in_.semantic=="TEXCOORD"&&in_.index==9:
            for i in 0..<3 {set(&w,"pin",in_.base+i,fmt.tprintf("d_make(e.position[%d] - e.camera[%d], e.position_dx[%d], e.position_dy[%d])",i,i,i,i))}
        case in_.semantic=="TEXCOORD"&&in_.index==7:
            // The fog of the vertex: none of its colour, all of what is behind.
            set(&w,"pin",in_.base+3,"d_c(1.0)")
        case in_.semantic=="SV_Position":
            // Its depth as the view's depth transform reads one: the depth itself.
            set(&w,"pin",in_.base,"d_make(e.pixel.x, 1.0, 0.0)")
            set(&w,"pin",in_.base+1,"d_make(e.pixel.y, 0.0, 1.0)")
            set(&w,"pin",in_.base+2,"d_c(e.depth)")
            set(&w,"pin",in_.base+3,"d_c(e.depth)")
        case in_.semantic=="SV_IsFrontFace":
            set(&w,"pin",in_.base,"d_c(1.0)")
        case in_.semantic=="INSTANCE_ID"||in_.semantic=="PRIMITIVE_ID":
            // instance zero
        case:
            note_add(&notes,fmt.tprintf("the interpolant %s%d",in_.semantic,in_.index))
        }
    }
    strings.write_string(&w,"    dx_pixel(e);\n")
    target:=[4]int{-1,-1,-1,-1}
    for o in ps.outputs {
        if o.semantic=="SV_Target"&&o.index>=0&&o.index<4&&o.used {target[o.index]=o.base}
    }
    masked:=strings.has_suffix(blend,"BLEND_Masked")
    strings.write_string(&w,"    Mirai_Surface s = mirai_surface_default(ctx);\n")
    if target[0]>=0 {fmt.sbprintfln(&w,"    float3 scene = float3(e.pout[%d].v, e.pout[%d].v, e.pout[%d].v);",target[0],target[0]+1,target[0]+2)}
    if target[1]>=0&&target[2]>=0&&target[3]>=0 {
        // Unreal's surface targets: the normal as half of it plus a half; metallic, specular
        // (a half is the default reflectance), roughness and the shading model; base colour
        // and occlusion.
        fmt.sbprintfln(&w,"    float3 n = float3(e.pout[%d].v, e.pout[%d].v, e.pout[%d].v) * 2.0 - 1.0;",target[1],target[1]+1,target[1]+2)
        strings.write_string(&w,"    if (dot(n, n) > 1e-6) s.normal = normalize(dx_to_mirai(n));\n")
        fmt.sbprintfln(&w,"    s.metallic = saturate(e.pout[%d].v);",target[2])
        fmt.sbprintfln(&w,"    s.specular_factor = saturate(e.pout[%d].v) * 2.0;",target[2]+1)
        fmt.sbprintfln(&w,"    s.roughness = saturate(e.pout[%d].v);",target[2]+2)
        fmt.sbprintfln(&w,"    s.base_color = saturate(float3(e.pout[%d].v, e.pout[%d].v, e.pout[%d].v));",target[3],target[3]+1,target[3]+2)
        fmt.sbprintfln(&w,"    s.occlusion = saturate(e.pout[%d].v);",target[3]+3)
        if target[0]>=0 {strings.write_string(&w,"    s.emission = max(scene, float3(0.0));\n")}
        // The shading model in the low four bits of the last channel: zero is unlit.
        fmt.sbprintfln(&w,"    if ((int(e.pout[%d].v * 255.0 + 0.5) & 15) == 0) {{ s.unlit = true; s.base_color = float3(0.0); }}",target[2]+3)
    } else if target[0]>=0 {
        if !masked {strings.write_string(&w,"    s.alpha = e.discarded ? 0.0 : 1.0;\n")}
        // One target: the colour it shows, and how much of it. What adds its light writes it
        // already scaled and no coverage. A surface that takes light shows it lit by the
        // even white sky its shaders read; its light adds to what it shows unlit, so the two
        // give the colour it reflects, which Mirai lights with the lights at the point.
        if strings.contains(strings.to_string(w),"dx_sky(e,") {
            fmt.sbprintfln(&w,"    for (int i = 0; i < DX_PIXEL_OUTPUTS; i++) e.pout[i] = d_c(0.0);\n    e.discarded = false;\n    e.sky = 0.0;\n    dx_pixel(e);")
            if !masked {strings.write_string(&w,"    s.alpha = e.discarded ? 0.0 : 1.0;\n")}
            fmt.sbprintfln(&w,"    float3 unlit = float3(e.pout[%d].v, e.pout[%d].v, e.pout[%d].v);",target[0],target[0]+1,target[0]+2)
            strings.write_string(&w,"    s.unlit = false;\n    s.base_color = max(scene - unlit, float3(0.0));\n    s.emission = max(unlit, float3(0.0));\n")
        } else {
            strings.write_string(&w,"    s.unlit = true;\n    s.base_color = float3(0.0);\n    s.emission = max(scene, float3(0.0));\n")
        }
        switch {
        case strings.has_suffix(blend,"BLEND_Additive")||masked:
        case strings.has_suffix(blend,"BLEND_Translucent")||strings.has_suffix(blend,"BLEND_Opaque")||blend=="":
            fmt.sbprintfln(&w,"    if (!e.discarded) s.alpha = saturate(e.pout[%d].v);",target[0]+3)
        case:
            note_add(&notes,fmt.tprintf("the blend %s",blend))
        }
    } else {
        strings.builder_destroy(&w)
        return {},Error{"program","the pixel shader writes no target this importer reads"}
    }
    strings.write_string(&w,"    return s;\n}\n}\n")

    p.name=strings.clone(name,allocator)
    p.source=strings.to_string(w)
    p.parameters=make([]Cooked_Program_Parameter,len(slots)+(written ? 0 : len(registers)),allocator)
    for k,i in slots {
        tex_v,_:=json_get(tb[k],"Texture")
        p.parameters[i]={name=fmt.aprintf("t%d",k,allocator=allocator),is_texture=true,texture=strings.clone(json_str(tex_v),allocator)}
    }
    if !written {
        for r,i in registers {
            p.parameters[len(slots)+i]={name=fmt.aprintf("m%d",r,allocator=allocator),value=register_value(ub,r)}
        }
    }
    // What the material lights by what a program is not told: the sun, and each light of the sky.
    for stage in stages {
        for _,names in stage.members["View"] {
            for n in names {
                base,_:=member_split(n)
                if base==VIEW_SUN_DIRECTION {note_add(&limits,"what the material lights by the direction of the sun: off")}
                if base==VIEW_SKY_COLOR {note_add(&limits,LIMIT_EVEN_SKY)}
            }
        }
    }
    p.notes=make([]string,len(notes),allocator)
    for n,i in notes {p.notes[i]=strings.clone(n,allocator)}
    p.limits=make([]string,len(limits),allocator)
    for n,i in limits {p.limits[i]=strings.clone(n,allocator)}
    return p,nil
}
