package material

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

// What an unlit material shows on the inside of a dome, seen from the centre
// of the dome, for an importer that turns a dome into the sky: the emission
// of its graph run on the CPU at the points where directions from that
// centre meet the dome, an image of the sky; or, where only a program
// computes it (noise, HLSL, derivatives, the sun), a Sky program that draws
// it per direction (sky_program). The view of each point is the direction it
// is seen along and time is 0; the CPU reads its textures as the caller reads
// them (white where it does not).

// A point of a dome as the sky reads it, in the world: Unreal's axes and
// centimetres, with its uv sets (v from the top) and its color.
Sky_Point :: struct {
    position:[3]f32,
    normal:[3]f32, // of the surface, unit
    uvs:[UNREAL_UV_SETS][2]f32,
    color:[4]f32,
}

// The dome as its graph sees it, in the world.
Sky_View :: struct {
    eye:[3]f32,       // where it is seen from: the centre of its bounds
    radius:f32,       // of its bounds
    pivot:[3]f32,
    axes:[3][3]f32,   // its local axes, as long as its scale along each
    bounds:[2][3]f32, // low and high corners of its box in its own space
}

// The emission of a material ready to run at the points of a dome.
Sky_Graph :: struct {
    g:Graph,
    root:u32,
    order:[]u32,       // the nodes the emission needs, in the order they run
    pixels:[]^Pixels,  // by row of g.textures
    widest:int,        // texels across the widest texture it samples; 0: none
    moving:bool,       // it changes with time: what it shows at 0
    instance:[]string, // the parameters it reads that an instance of the chain sets, each once
    program:bool,      // only a program computes it: sky_program, not sky_shade
    why:string,        // why neither the CPU nor a program shows it; "" when one does
}

// The emission of material as sky_shade runs it, with the textures it
// samples read through textures. Its slices and why live in allocator.
sky_graph :: proc(lib:^Library,material:Object,textures:=Offset_Textures{},allocator:=context.allocator) -> (s:Sky_Graph,error:Error) {
    if !object_valid(material) {return {},error_make(.Not_Found,"the material does not exist")}
    chain,chain_error:=chain_read(lib,material,allocator)
    if chain_error.code!=.None {return {},chain_error}
    base_material:=chain.material
    graph_init(&s.g,allocator)
    e:Evaluator
    evaluator_init(&e,lib,&s.g,allocator)
    e.overrides=chain.overrides
    e.stack=chain.stack
    e.ue5=base_material.pkg.p.summary.version_ue5>0
    e.seen_from_eye=true
    inputs:=base_material
    if data,found:=object_child(base_material,"MaterialEditorOnlyData");found {inputs=data}
    roots,_:=material_outputs(&e,base_material,inputs,{.Emissive},-1)
    s.root=roots[.Emissive]
    if s.root==NONE {
        s.why=strings.clone(len(e.notes)>0?e.notes[0]:"its emission could not be translated",allocator)
        return
    }
    if e.exposure_relative {
        s.why="its emission is relative to the exposure"
        return
    }
    s.order=slice.clone(nodes_under(&s.g,{s.root}),allocator)
    for n in s.order {
        #partial switch s.g.nodes[n].op {
        case .Noise,.Vector_Noise,.Custom,.Custom_Output,.Arguments,.Ddx,.Ddy,.Sample_Grad,.Texture_Size,.Sun_Direction:
            s.program=true
        case .Screen_Position,.Screen_Size,.Scene_Depth,.Layer_Weight,.Particle_Data,.Particle_Radius,.Texture_Read,.Ground_Color:
            s.why="it reads the image of the view, what only a terrain or a particle gives, or a texture the game writes as it runs"
            return
        }
    }
    s.moving=depends_on(&s.g,s.root,{.Time})
    s.pixels=make([]^Pixels,len(s.g.textures),allocator)
    for n in s.order {
        node:=&s.g.nodes[n]
        if node.op!=.Texture || int(node.index)>=len(s.pixels) {continue}
        if textures.read!=nil {s.pixels[node.index]=textures.read(textures.data,s.g.textures[node.index].path)}
        if p:=s.pixels[node.index];p!=nil {s.widest=max(s.widest,p.width)}
    }
    names:=make([dynamic]string,allocator)
    for n in s.order {
        node:=&s.g.nodes[n]
        if node.op!=.Parameter {continue}
        name:=s.g.parameters[node.index].name
        set:=false
        for o in chain.overrides {set||=strings.equal_fold(o.name,name)}
        if set && !slice.contains(names[:],name) {append(&names,strings.clone(name,allocator))}
    }
    slice.sort(names[:])
    s.instance=names[:]
    return
}

// The emission of s at each point of dome, into out (as long as points), at
// time 0, each seen from the eye of the dome.
sky_shade :: proc(s:^Sky_Graph,dome:Sky_View,points:[]Sky_Point,out:[][3]f32) {
    if s.why!="" || s.program || s.root==NONE {return}
    g:=&s.g
    values:=make([][4]f32,len(g.nodes),context.temp_allocator)
    texel:Texel_Context
    for point,i in points {
        if i>=len(out) {break}
        along:=point.position-dome.eye
        depth:=math.sqrt(along.x*along.x+along.y*along.y+along.z*along.z)
        view:[3]f32
        if depth>0 {view=-along/depth}
        for n in s.order {
            node:=&g.nodes[n]
            v:[4]f32
            #partial switch node.op {
            case .Time,.Origin:
            case .World_Position:v.xyz=point.position
            case .Actor_Position:v.xyz=dome.pivot
            case .Object_Position:v.xyz=dome.eye
            case .Object_Radius:v.x=dome.radius
            case .Object_Axis:v.xyz=dome.axes[min(node.index,2)]
            case .Object_Bounds:v.xyz=dome.bounds[node.index==0?0:1]
            case .Camera_Position:v.xyz=dome.eye
            case .Camera_Vector:v.xyz=view
            case .Pixel_Depth:v.x=depth
            case .Vertex_Color:v=point.color
            case .UV:v.xy=point.uvs[min(node.index,UNREAL_UV_SETS-1)]
            case .Vertex_Normal,.Pixel_Normal:v.xyz=point.normal
            case .Vertex_Tangent:v.x=1
            case .Vertex_Bitangent:v.y=1
            case .Two_Sided_Sign:v.x=1
            case .Per_Instance_Random,.Particle_Random:v.x=0.5
            case .Fresnel:
                base:=node.args[0]!=NONE?values[node.args[0]].x:node.value.x
                exp:=node.args[1]!=NONE?values[node.args[1]].x:5
                n_ws:=node.args[2]!=NONE?values[node.args[2]].xyz:point.normal
                nlen:=math.sqrt(n_ws.x*n_ws.x+n_ws.y*n_ws.y+n_ws.z*n_ws.z)
                if nlen>0 {n_ws/=nlen}
                ndv:=clamp(n_ws.x*view.x+n_ws.y*view.y+n_ws.z*view.z,0,1)
                v.x=base+(1-base)*math.pow(clamp(1-ndv,0,1),max(exp,0))
            case .Texture:
            case .Sample:
                index:=g.nodes[node.args[0]].index
                v=pixels_read(int(index)<len(s.pixels)?s.pixels[index]:nil,values[node.args[1]].xy)
            case:
                args:[3][4]f32
                for arg,j in node.args {if arg!=NONE {args[j]=values[arg]}}
                v=node_compute(g,node,args,&texel)
            }
            values[n]=v
        }
        emitted:=values[s.root]
        if g.nodes[s.root].width==1 {emitted.yz=emitted.x}
        for c in 0..<3 {out[i][c]=emitted[c]<1e30 && emitted[c]>0?emitted[c]:0}
    }
}

// How a dome lays each of its uv sets over the sky: by latitude and
// longitude as an image of the sky lies, turned about up by its turn, or not.
Sky_UVs :: struct {
    lat_long:Unreal_UV_Sets,
    turns:[UNREAL_UV_SETS]f32, // radians
}

// The Sky program (`//! mirai sky`) that draws what s shows in each
// direction from the centre of dome, for a graph only a program computes.
// What the dome gives is a function of the direction: the point along it at
// the radius of the dome, seen from its centre, which the normal faces; the
// uv laid by latitude and longitude as uvs says; white vertex colors; the
// sun of the sky; time 0. Under the horizon the sky goes toward below.rgb by
// below.a. Named after material. notes say what is approximated; why, when no
// program could be written. Its strings live in allocator.
sky_program :: proc(s:^Sky_Graph,dome:Sky_View,uvs:Sky_UVs,below:[4]f32,material:string,allocator:=context.allocator) -> (program:Program,notes:[]string,why:string) {
    if s.why!="" {return {},nil,s.why}
    if s.root==NONE {return {},nil,"its emission could not be translated"}
    g:=&s.g
    m:=Emitter{g=g,sky=true,dome=dome,uvs=uvs}
    outputs:=[1]u32{s.root}
    m.scopes=scopes_plan(g,outputs[:])
    m.emitted=make([]bool,len(g.nodes),context.temp_allocator)
    m.fields=make([]string,len(g.nodes),context.temp_allocator)
    m.parameters.allocator=allocator
    m.folded.allocator=context.temp_allocator
    reasons:=gradients_plan(&m)
    m.exact=len(reasons)==0
    strings.builder_init(&m.body,context.temp_allocator)
    seen:=make([]bool,len(g.nodes),context.temp_allocator)
    leaves:=make([dynamic]u32,context.temp_allocator)
    collect_leaves(g,s.root,seen,&leaves)
    if !fields_plan(&m,leaves[:]) {return {},nil,fmt.aprintf("its program needs more than %d bytes of textures",MAX_PROGRAM_BYTES,allocator=allocator)}
    emit(&m,s.root)
    if m.failed!="" {return {},nil,fmt.aprintf("no program could be written (%s)",m.failed,allocator=allocator)}
    fmt.sbprintf(&m.body,"    float3 color=%s;\n",operand(&m,s.root,3))
    if below.a>0 {fmt.sbprintf(&m.body,"    if (ctx.direction.y<0.0) color=lerp(color,%s,%s);\n",literal({below.r,below.g,below.b,0},3),float_text(below.a))}
    found:=make([dynamic]string,allocator)
    if !m.exact {append(&found,fmt.aprintf("its program samples its textures at their finest level: %s",strings.join(reasons,"; ",context.temp_allocator),allocator=allocator))}
    lost:Unreal_UV_Sets
    for emitted,n in m.emitted {
        if !emitted {continue}
        node:=g.nodes[n]
        #partial switch node.op {
        case .UV:if int(node.index) not_in uvs.lat_long {lost+={int(node.index)}}
        case .Vertex_Color:append(&found,strings.clone("its program sees the vertex colors of the dome as white",allocator))
        }
    }
    for set in lost {append(&found,fmt.aprintf("its mesh does not lay its uv set %d by latitude and longitude; the program lays it so",set,allocator=allocator))}
    prefix:=strings.concatenate({identifier(material,"Unreal_"),"_Sky"},context.temp_allocator)
    program=program_text(&m,"sky",prefix,material,"",SKY_HELPERS,"float3 evaluate(Mirai_Sky_Context ctx, Parameters p) {\n","    return color;\n",allocator)
    return program,found[:],""
}

// The text of what a dome gives the node of a Sky program (sky_program) as
// a value without derivatives; false: the dome does not give it.
@(private)
sky_context :: proc(m:^Emitter,node:Node) -> (code:string,ok:bool) {
    v:=&m.dome
    three :: proc(v:[3]f32) -> string {return literal({v.x,v.y,v.z,0},3)}
    #partial switch node.op {
    case .UV,.World_Position,.Camera_Vector,.Vertex_Normal,.Pixel_Normal:
        source,_:=sky_source(m,node)
        return fmt.tprintf("%s.value",source),true
    case .Sun_Direction:return "unreal_vector(ctx.sun_direction)",true
    case .Time,.Origin:return literal({},node.width),true
    case .Object_Position,.Camera_Position:return three(v.eye),true
    case .Actor_Position:return three(v.pivot),true
    case .Object_Radius,.Pixel_Depth:return float_text(v.radius),true
    case .Object_Axis:return three(v.axes[min(node.index,2)]),true
    case .Object_Bounds:return three(v.bounds[node.index==0?0:1]),true
    case .Vertex_Color:return literal({1,1,1,1},4),true
    case .Vertex_Tangent:return literal({1,0,0,0},3),true
    case .Vertex_Bitangent:return literal({0,1,0,0},3),true
    case .Two_Sided_Sign:return "1.0",true
    case .Per_Instance_Random,.Particle_Random:return "0.5",true
    }
    return "",false
}

// The text of what a dome gives the node of a Sky program with how it changes
// to the next texel drawn (a dual); false: it is the same everywhere.
@(private)
sky_source :: proc(m:^Emitter,node:Node) -> (code:string,ok:bool) {
    #partial switch node.op {
    case .UV:
        set:=min(int(node.index),UNREAL_UV_SETS-1)
        turn:=set in m.uvs.lat_long?m.uvs.turns[set]/(2*math.PI):0
        return fmt.tprintf("unreal_sky_uv(ctx,%s)",float_text(turn)),true
    case .World_Position:
        eye:=m.dome.eye
        return fmt.tprintf("unreal_sky_point(ctx,%s,%s)",literal({eye.x,eye.y,eye.z,0},3),float_text(m.dome.radius)),true
    case .Camera_Vector,.Vertex_Normal,.Pixel_Normal:return "unreal_sky_view(ctx)",true
    }
    return "",false
}

// What a Sky program translated from Unreal calls: Unreal's axes (x, y, z in
// centimetres are Mirai's -z, x, y in metres), the direction drawn with how
// it turns to the next texel along the turn and down, and what the dome
// gives (sky_source).
@(private)
SKY_HELPERS :: `float4 unreal_normal(float4 texel) {
    float2 xy=texel.xy*2.0-1.0;
    return float4(xy,sqrt(saturate(1.0-dot(xy,xy))),1.0);
}
float3 unreal_vector(float3 v) {return float3(-v.z,v.x,v.y);}
Mirai_Dual3 unreal_vector(Mirai_Dual3 v) {return mirai_dual(unreal_vector(v.value),unreal_vector(v.dx),unreal_vector(v.dy));}
Mirai_Dual3 unreal_sky_direction(Mirai_Sky_Context ctx) {
    float3 d=ctx.direction;
    float across=sqrt(d.x*d.x+d.z*d.z);
    float3 down=across>1e-6?float3(d.y*d.x/across,-across,d.y*d.z/across):float3(1.0,0.0,0.0);
    return mirai_dual(d,float3(-d.z,0.0,d.x)*ctx.texel,down*ctx.texel);
}
// The uv of an image laid by latitude and longitude, turned by turn turns.
Mirai_Dual2 unreal_sky_uv(Mirai_Sky_Context ctx, float turn) {
    float3 d=ctx.direction;
    float2 uv=float2(frac(atan2(d.z,d.x)*0.15915494+0.5+turn),acos(clamp(d.y,-1.0,1.0))*0.31830989);
    return mirai_dual(uv,float2(ctx.texel*0.15915494,0.0),float2(0.0,ctx.texel*0.31830989));
}
// The point of the dome along the direction, from its centre eye at radius.
Mirai_Dual3 unreal_sky_point(Mirai_Sky_Context ctx, float3 eye, float radius) {return unreal_vector(unreal_sky_direction(ctx))*radius+eye;}
// Seen from the centre: the view, which the dome faces.
Mirai_Dual3 unreal_sky_view(Mirai_Sky_Context ctx) {return -unreal_vector(unreal_sky_direction(ctx));}
float4 unreal_sample_sky(uint texture, Mirai_Dual2 uv) {return mirai_sample_texture_grad(texture,uv.value,uv.dx,uv.dy);}
float unreal_fresnel(Mirai_Sky_Context ctx, float base_reflect, float exponent, float3 normal_ws) {
    float ndv=saturate(dot(normalize(normal_ws),unreal_sky_view(ctx).value));
    return lerp(saturate(base_reflect),1.0,pow(saturate(1.0-ndv),max(exponent,0.0)));
}
`

// What the custom HLSL of Unreal names that Slang does not, in a Sky
// program: as CUSTOM_PRELUDE, with its samples at the finest level.
@(private)
SKY_CUSTOM_PRELUDE :: `#ifndef MIRAI_UNREAL_SKY_CUSTOM_HLSL
#define MIRAI_UNREAL_SKY_CUSTOM_HLSL
#define MaterialFloat float
#define MaterialFloat2 float2
#define MaterialFloat3 float3
#define MaterialFloat4 float4
#define MaterialFloat3x3 float3x3
#define MaterialFloat4x4 float4x4
#define Texture2DSample(t, s, uv) mirai_sample_texture_level(t, uv, 0.0)
#define Texture2DSampleLevel(t, s, uv, level) mirai_sample_texture_level(t, uv, level)
#define Texture2DSampleBias(t, s, uv, bias) mirai_sample_texture_level(t, uv, max(bias, 0.0))
#define Texture2DSampleGrad(t, s, uv, dx, dy) mirai_sample_texture_grad(t, uv, dx, dy)
#ifndef PI
#define PI 3.14159265358979
#endif
#endif
`
