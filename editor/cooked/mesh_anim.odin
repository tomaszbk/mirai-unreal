package cooked

import "core:encoding/json"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "mirai:asset"

// Converts `ue5parse` cooked mesh/rig sockets (from glTF `extras.socket` /
// node extras or socket JSON) and cooked animation events (`ue5parse events`
// JSON) into Mirai-ready
// right-handed (+Y up, -Z forward, metres) structures.

Cooked_Socket :: struct {
    name:string,
    bone:string,
    position:[3]f32, // Mirai metres, +Y up, -Z forward
    rotation:quaternion128,
    scale:[3]f32,
}

Cooked_Anim_Notify :: struct {
    name:string,
    class:string,
    state:bool,
    time:f32,         // authored clip seconds, before the trigger offset
    trigger_time,end_trigger_time:f32,
    start,end,duration:f32,
    track:int,
    properties:json.Object,
}

Cooked_Anim_Sync :: struct {
    name:string,
    time:f32, // seconds
}

Cooked_Anim_Section :: struct {
    name:string,
    start,end:f32, // seconds
    next:string,
}

Cooked_Anim_Events :: struct {
    name:string,
    length:f32,     // seconds
    rate_scale:f32,
    notifies:[]Cooked_Anim_Notify,
    sync_markers:[]Cooked_Anim_Sync,
    sections:[]Cooked_Anim_Section,
    source:json.Value, // owns the strings and property objects
}

// Parses sockets from either a glTF JSON document (reading `nodes[].extras.socket`
// or `nodes[].extras.unreal_socket`, already in glTF metres or UE cm) OR a
// standalone JSON array/object of Unreal sockets (`Name`, `BoneName`,
// `RelativeLocation`, `RelativeRotation`, `RelativeScale`).
cooked_sockets_parse :: proc(json_text:string,allocator:=context.allocator) -> (sockets:[]Cooked_Socket,err:Maybe(Error)) {
    root,perr:=parse_json(json_text,context.temp_allocator)
    if perr!=nil {return nil,perr}
    out:=make([dynamic]Cooked_Socket,allocator)

    // Form 1: glTF JSON with nodes[].
    if obj,ok:=json_obj(root);ok {
        if nodes,has_nodes:=json_arr(obj["nodes"]);has_nodes {
            // Map node index -> parent node name for bone resolution.
            parent_of:=make([]int,len(nodes),context.temp_allocator)
            for &p in parent_of {p=-1}
            for n,i in nodes {
                if nobj,nok:=json_obj(n);nok {
                    if children,has_c:=json_arr(nobj["children"]);has_c {
                        for ch in children {
                            if idx,iok:=json_f32(ch,-1);iok && int(idx)>=0 && int(idx)<len(nodes) {
                                parent_of[int(idx)]=i
                            }
                        }
                    }
                }
            }
            for n,i in nodes {
                nobj,nok:=json_obj(n)
                if !nok {continue}
                extras,has_ex:=json_obj(nobj["extras"])
                if !has_ex {continue}
                is_sock:=json_bool(extras["socket"],false) || json_bool(extras["unreal_socket"],false) || json_str(extras["SocketName"])!=""
                if !is_sock {continue}
                sock:=Cooked_Socket{
                    name=strings.clone(json_str(extras["SocketName"],json_str(nobj["name"])),allocator),
                    bone=strings.clone(json_str(extras["BoneName"],json_str(extras["bone"])),allocator),
                    rotation=quaternion128(1),
                    scale={1,1,1},
                }
                if sock.bone=="" && parent_of[i]>=0 {
                    if pobj,pok:=json_obj(nodes[parent_of[i]]);pok {
                        sock.bone=strings.clone(json_str(pobj["name"]),allocator)
                    }
                }
                // glTF node transforms are already right-handed +Y up metres.
                if t,has_t:=json_vec3(nobj["translation"]);has_t {sock.position=t}
                if r,has_r:=json_vec4(nobj["rotation"],{0,0,0,1});has_r {
                    sock.rotation=linalg.quaternion_normalize(quaternion(x=r.x,y=r.y,z=r.z,w=r.w))
                }
                if s,has_s:=json_vec3(nobj["scale"],{1,1,1});has_s {sock.scale=s}
                append(&out,sock)
            }
            return out[:],nil
        }
        if arr,has_socks:=json_arr(obj["Sockets"]);has_socks {
            parse_ue_socket_array(arr,&out,allocator)
            return out[:],nil
        }
    }
    // Form 2: direct JSON array of UE sockets.
    if arr,ok:=json_arr(root);ok {
        parse_ue_socket_array(arr,&out,allocator)
        return out[:],nil
    }
    return out[:],nil
}

@(private="file")
parse_ue_socket_array :: proc(arr:json.Array,out:^[dynamic]Cooked_Socket,allocator:mem.Allocator) {
    for item in arr {
        obj,ok:=json_obj(item)
        if !ok {continue}
        name:=json_str(obj["SocketName"],json_str(obj["Name"]))
        if name=="" {continue}
        bone:=json_str(obj["BoneName"],json_str(obj["Bone"]))
        loc,_:=json_vec3(obj["RelativeLocation"],{})
        scl,_:=json_vec3(obj["RelativeScale"],{1,1,1})
        rot:=quaternion128(1)
        if r_obj,has_r:=json_obj(obj["RelativeRotation"]);has_r {
            if _,has_w:=r_obj["W"];has_w {
                q,_:=json_vec4(obj["RelativeRotation"],{0,0,0,1})
                rot=unreal_quat_to_mirai(q)
            } else {
                pitch,_:=json_f32(r_obj["Pitch"],0)
                yaw,_:=json_f32(r_obj["Yaw"],0)
                roll,_:=json_f32(r_obj["Roll"],0)
                rot=unreal_rotator_to_mirai(pitch,yaw,roll)
            }
        }
        append(out,Cooked_Socket{
            name=strings.clone(name,allocator),
            bone=strings.clone(bone,allocator),
            position=unreal_position_to_mirai(loc),
            rotation=rot,
            scale=unreal_scale_to_mirai(scl),
        })
    }
}

// A montage and a sequence can omit different empty arrays.
cooked_anim_events_parse :: proc(
    json_text:string,allocator:=context.allocator,
) -> (ev:Cooked_Anim_Events,err:Maybe(Error)) {
    root,perr:=json.parse_string(json_text,parse_integers=true,allocator=allocator)
    if perr!=.None {return {},Error{"anim_events","malformed JSON"}}
    data:=Cooked_Anim_Events{source=root}
    defer if err!=nil {cooked_anim_events_destroy(&data,allocator)}
    obj,ok:=json_obj(root)
    if !ok {return {},Error{"anim_events","expected an object"}}
    data.name=json_str(obj["asset"])
    data.length,_=json_f32(obj["length"],-1)
    data.rate_scale=1
    if rate,has:=obj["rate_scale"];has {
        data.rate_scale,ok=json_f32(rate)
        if !ok {return {},Error{"anim_events","invalid rate_scale"}}
    }
    if data.name=="" || data.length<0 || math.is_inf(data.length) || math.is_inf(data.rate_scale) {
        return {},Error{"anim_events","invalid asset, length or rate_scale"}
    }
    for key in ([?]string{"notifies","sync_markers","sections"}) {
        if value,has:=obj[key];has {
            if _,array:=json_arr(value);!array {return {},Error{"anim_events","expected an array"}}
        }
    }
    notes,_:=json_arr(obj["notifies"])
    syncs,_:=json_arr(obj["sync_markers"])
    sections,_:=json_arr(obj["sections"])
    oom:mem.Allocator_Error
    data.notifies,oom=make([]Cooked_Anim_Notify,len(notes),allocator)
    if oom!=nil {return {},Error{"anim_events","out of memory"}}
    data.sync_markers,oom=make([]Cooked_Anim_Sync,len(syncs),allocator)
    if oom!=nil {return {},Error{"anim_events","out of memory"}}
    data.sections,oom=make([]Cooked_Anim_Section,len(sections),allocator)
    if oom!=nil {return {},Error{"anim_events","out of memory"}}
    for item,i in notes {
        row,_:=json_obj(item)
        n:=&data.notifies[i]
        n.name=json_str(row["name"])
        n.class=json_str(row["class"])
        n.time,_=json_f32(row["time"],-1)
        n.trigger_time=n.time
        if v,has:=row["trigger_time"];has {
            value,valid:=json_f32(v)
            if !valid {return {},Error{"anim_events","invalid notify trigger"}}
            n.trigger_time=value
        }
        n.properties,_=json_obj(row["properties"])
        track,integer:=row["track"].(json.Integer)
        n.track=int(track)
        state,flag:=row["state"].(json.Boolean)
        n.state=state
        if !flag || !integer || track<0 || n.time<0 || math.is_inf(n.time) ||
           math.is_inf(n.trigger_time) || n.name=="" {
            return {},Error{"anim_events","invalid notify"}
        }
        if n.state {
            n.start,_=json_f32(row["start"],-1)
            n.end,_=json_f32(row["end"],-1)
            n.duration=n.end-n.start
            if duration,has:=row["duration"];has {n.duration,_=json_f32(duration,-1)}
            if n.start<0 || n.end<n.start || n.duration<0 || math.is_inf(n.end) ||
               abs(n.start+n.duration-n.end)>1e-5*max(1,n.end) {
                return {},Error{"anim_events","invalid notify span"}
            }
        }
        n.end_trigger_time=n.trigger_time+n.duration
        if v,has:=row["end_trigger_time"];has {
            value,valid:=json_f32(v)
            if !valid {return {},Error{"anim_events","invalid notify end trigger"}}
            n.end_trigger_time=value
        }
        if math.is_inf(n.end_trigger_time) || n.end_trigger_time<n.trigger_time ||
           (!n.state && n.end_trigger_time!=n.trigger_time) {
            return {},Error{"anim_events","invalid notify trigger span"}
        }
    }
    for item,i in syncs {
        row,_:=json_obj(item)
        sm:=&data.sync_markers[i]
        sm.name=json_str(row["name"])
        sm.time,_=json_f32(row["time"],-1)
        if sm.name=="" || sm.time<0 || math.is_inf(sm.time) {
            return {},Error{"anim_events","invalid sync marker"}
        }
    }
    for item,i in sections {
        row,_:=json_obj(item)
        sec:=&data.sections[i]
        sec.name=json_str(row["name"])
        sec.next=json_str(row["next"])
        sec.start,_=json_f32(row["start"],-1)
        sec.end,_=json_f32(row["end"],-1)
        if sec.name=="" || sec.start<0 || sec.end<sec.start || math.is_inf(sec.end) {
            return {},Error{"anim_events","invalid section"}
        }
    }
    return data,nil
}

// Mirrors Mirai's anim.Animation_Event_Kind for clip markers and duration spans
// consumed by vfx_animation.Particle_Animation_Span and abilities.Ability_Window.span.
Cooked_Anim_Event_Kind :: enum u8 {
    Marker,
    Span_Begin,
    Span_End,
}

Cooked_Clip_Event :: struct {
    kind:Cooked_Anim_Event_Kind,
    name:string,
    time:f32, // seconds
    class:string,
    track:int,
}

// Paired start/end point markers (e.g. FortMeleeAnimTrails_On / _Off) mapped
// directly onto vfx_animation.Particle_Animation_Span (span + end_marker).
Cooked_Paired_Span :: struct {
    base_name:string,
    start_marker:string,
    end_marker:string,
    start_time:f32,
    end_time:f32,
}

// Emits native Mirai asset.Animation_Marker_Desc entries compatible with
// vfx_animation.Particle_Animation_Span and abilities.Ability_Window.span:
//   - point notifies & sync markers -> duration == 0 (.Marker)
//   - notify states & montage sections -> duration > 0 (.Span_Begin / .Span_End)
cooked_anim_markers :: proc(ev:^Cooked_Anim_Events,allocator:=context.allocator) -> []asset.Animation_Marker_Desc {
    out:=make([dynamic]asset.Animation_Marker_Desc,allocator)
    for n in ev.notifies {
        if n.name=="" {continue}
        append(&out,asset.Animation_Marker_Desc{
            time=n.start if n.state else n.time,
            name=strings.clone(n.name,allocator),
            duration=n.duration,
        })
    }
    for sm in ev.sync_markers {
        if sm.name=="" {continue}
        append(&out,asset.Animation_Marker_Desc{
            time=sm.time,
            name=strings.clone(sm.name,allocator),
            duration=0,
        })
    }
    for sec in ev.sections {
        if sec.name=="" {continue}
        append(&out,asset.Animation_Marker_Desc{
            time=sec.start,
            name=strings.clone(sec.name,allocator),
            duration=sec.end-sec.start,
        })
    }
    slice.sort_by(out[:],proc(a,b:asset.Animation_Marker_Desc) -> bool {
        if a.time!=b.time {return a.time<b.time}
        return a.name<b.name
    })
    return out[:]
}

// Expands cooked animation events into chronological .Marker / .Span_Begin / .Span_End
// events matching Mirai's Animation_Events stream.
cooked_anim_timeline_events :: proc(ev:^Cooked_Anim_Events,allocator:=context.allocator) -> []Cooked_Clip_Event {
    out:=make([dynamic]Cooked_Clip_Event,allocator)
    for n in ev.notifies {
        if n.name=="" {continue}
        if n.state && n.duration>0 {
            append(&out,Cooked_Clip_Event{
                kind=.Span_Begin,
                name=strings.clone(n.name,allocator),
                time=n.start,
                class=strings.clone(n.class,allocator),
                track=n.track,
            })
            append(&out,Cooked_Clip_Event{
                kind=.Span_End,
                name=strings.clone(n.name,allocator),
                time=n.end,
                class=strings.clone(n.class,allocator),
                track=n.track,
            })
        } else {
            append(&out,Cooked_Clip_Event{
                kind=.Marker,
                name=strings.clone(n.name,allocator),
                time=n.time,
                class=strings.clone(n.class,allocator),
                track=n.track,
            })
        }
    }
    for sm in ev.sync_markers {
        if sm.name=="" {continue}
        append(&out,Cooked_Clip_Event{
            kind=.Marker,
            name=strings.clone(sm.name,allocator),
            time=sm.time,
            class=strings.clone("SyncMarker",allocator),
        })
    }
    slice.sort_by(out[:],proc(a,b:Cooked_Clip_Event) -> bool {
        if a.time!=b.time {return a.time<b.time}
        if a.kind!=b.kind {return a.kind<b.kind}
        return a.name<b.name
    })
    return out[:]
}

// Frees all allocations owned by a Cooked_Socket slice produced with `allocator`.
cooked_sockets_destroy :: proc(sockets:[]Cooked_Socket,allocator:=context.allocator) {
    for s in sockets {
        delete(s.name,allocator)
        delete(s.bone,allocator)
    }
    delete(sockets,allocator)
}

// Frees all allocations owned by a Cooked_Anim_Events produced with `allocator`.
cooked_anim_events_destroy :: proc(ev:^Cooked_Anim_Events,allocator:=context.allocator) {
    json.destroy_value(ev.source,allocator)
    delete(ev.notifies,allocator)
    delete(ev.sync_markers,allocator)
    delete(ev.sections,allocator)
    ev^={}
}

// Frees all allocations owned by a Animation_Marker_Desc slice produced by cooked_anim_markers.
cooked_anim_markers_destroy :: proc(markers:[]asset.Animation_Marker_Desc,allocator:=context.allocator) {
    for m in markers {delete(m.name,allocator)}
    delete(markers,allocator)
}

// Frees all allocations owned by a Cooked_Clip_Event slice produced by cooked_anim_timeline_events.
cooked_anim_timeline_events_destroy :: proc(events:[]Cooked_Clip_Event,allocator:=context.allocator) {
    for e in events {
        delete(e.name,allocator)
        delete(e.class,allocator)
    }
    delete(events,allocator)
}

// Frees all allocations owned by a Cooked_Paired_Span slice produced by cooked_anim_paired_spans.
cooked_anim_paired_spans_destroy :: proc(spans:[]Cooked_Paired_Span,allocator:=context.allocator) {
    for s in spans {
        delete(s.base_name,allocator)
        delete(s.start_marker,allocator)
        delete(s.end_marker,allocator)
    }
    delete(spans,allocator)
}

// Detects paired start/end point markers (e.g. *_On / *_Off, *_Begin / *_End,
// *_Start / *_Stop) so callers can bind vfx_animation.Particle_Animation_Span
// (span = start_marker, end_marker = end_marker). Pairs each start marker with
// the nearest later unpaired matching end marker regardless of input order.
cooked_anim_paired_spans :: proc(ev:^Cooked_Anim_Events,allocator:=context.allocator) -> []Cooked_Paired_Span {
    PAIRS :: [3][2]string{{"_On","_Off"},{"_Begin","_End"},{"_Start","_Stop"}}
    // Sort candidate indices chronologically so earlier starts claim the nearest later end first.
    Entry :: struct {idx:int,time:f32}
    entries:=make([]Entry,len(ev.notifies),context.temp_allocator)
    for n,i in ev.notifies {entries[i]={i,n.time}}
    slice.sort_by(entries,proc(a,b:Entry) -> bool {
        if a.time!=b.time {return a.time<b.time}
        return a.idx<b.idx
    })
    used_end:=make([]bool,len(ev.notifies),context.temp_allocator)
    out:=make([dynamic]Cooked_Paired_Span,allocator)
    for ea in entries {
        i:=ea.idx
        a:=ev.notifies[i]
        if a.state || a.name=="" {continue}
        for pair in PAIRS {
            if !strings.has_suffix(a.name,pair[0]) {continue}
            base:=a.name[:len(a.name)-len(pair[0])]
            want_end:=strings.concatenate({base,pair[1]},context.temp_allocator)
            best_j:=-1
            best_time:f32=0
            for eb in entries {
                j:=eb.idx
                if j==i || used_end[j] {continue}
                b:=ev.notifies[j]
                if b.state || b.time<a.time || b.name!=want_end {continue}
                if best_j<0 || b.time<best_time {
                    best_j=j
                    best_time=b.time
                }
            }
            if best_j>=0 {
                used_end[best_j]=true
                b:=ev.notifies[best_j]
                append(&out,Cooked_Paired_Span{
                    base_name=strings.clone(base,allocator),
                    start_marker=strings.clone(a.name,allocator),
                    end_marker=strings.clone(b.name,allocator),
                    start_time=a.time,
                    end_time=b.time,
                })
            }
        }
    }
    return out[:]
}
